import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

import 'epub_service.dart';

/// How the local book relates to the copy on GitHub.
enum SyncStatus {
  /// GitHub has no book with this name.
  notOnGitHub,

  /// Both copies have the same recipes, even if the files aren't identical.
  upToDate,

  /// Only the local copy has changed: safe to upload.
  localChanges,

  /// The local copy is an older GitHub version: safe to update.
  updateAvailable,

  /// Both copies have changed (or we can't tell): neither may be replaced
  /// without keeping the other.
  diverged,
}

class GitHubSyncException implements Exception {
  final String message;
  const GitHubSyncException(this.message);

  @override
  String toString() => message;
}

class SyncCheck {
  final SyncStatus status;

  /// Who last changed the book on GitHub, if it's there.
  final String? remoteAuthor;

  /// Recipes the user changed that GitHub doesn't have. Only filled in when
  /// [status] is [SyncStatus.diverged].
  final List<String> localRecipeChanges;

  /// Recipes on GitHub that the local copy doesn't have. Only filled in when
  /// [status] is [SyncStatus.diverged].
  final List<String> missingRecipes;

  /// False if this book has never been synced here, in which case we know the
  /// copies differ but not which of them changed.
  final bool syncedBefore;

  const SyncCheck(this.status,
      {this.remoteAuthor,
      this.localRecipeChanges = const [],
      this.missingRecipes = const [],
      this.syncedBefore = true});
}

/// Everything one fetch tells us about a book.
class _Snapshot {
  final SyncStatus status;
  final String branch;
  final String? commit;
  final String repoPath;
  final String localBlob;
  final String? remoteBlob;
  final String? baseBlob;

  const _Snapshot({
    required this.status,
    required this.branch,
    required this.commit,
    required this.repoPath,
    required this.localBlob,
    required this.remoteBlob,
    required this.baseBlob,
  });
}

/// Shares an epub through a GitHub repo using the system `git` and the user's
/// ssh key.
///
/// Works on a private bare clone in [cacheDir], so there is no working tree to
/// get out of step. For each book we remember the version it was last synced
/// from; an upload only goes ahead while GitHub still has that same version,
/// and is never forced, so somebody else's changes can't be overwritten.
class GitHubSyncService {
  final String repoUrl;
  final Directory cacheDir;

  GitHubSyncService({required this.repoUrl, required this.cacheDir});

  /// Turns `owner/repo`, a github.com web address, or an ssh address into an
  /// ssh address. Returns null if it isn't a GitHub repo.
  static String? normaliseRepo(String input) {
    final m = RegExp(
      r'^(?:git@github\.com:|ssh://git@github\.com/|https?://(?:www\.)?github\.com/)?'
      r'([A-Za-z0-9][A-Za-z0-9-]*)/([A-Za-z0-9._-]+?)(?:\.git)?/?$',
    ).firstMatch(input.trim());
    if (m == null) return null;
    return 'git@github.com:${m.group(1)}/${m.group(2)}.git';
  }

  Future<SyncCheck> check(String epubPath) async {
    final snap = await _snapshot(epubPath);
    String? author;
    if (snap.remoteBlob != null) {
      author = (await _git(
              ['log', '-1', '--format=%an', snap.commit!, '--', snap.repoPath]))
          .trim();
    }
    final (changed, missing) = snap.status == SyncStatus.diverged
        ? await _recipeDifferences(snap)
        : (const <String>[], const <String>[]);
    return SyncCheck(
      snap.status,
      remoteAuthor: author,
      localRecipeChanges: changed,
      missingRecipes: missing,
      syncedBefore: snap.baseBlob != null,
    );
  }

  /// Uploads the book. Returns [SyncStatus.upToDate] on success; any other
  /// status means nothing was uploaded because GitHub has moved on.
  Future<SyncStatus> upload(String epubPath) async {
    for (var attempt = 0; ; attempt++) {
      final snap = await _snapshot(epubPath);
      if (snap.status != SyncStatus.localChanges &&
          snap.status != SyncStatus.notOnGitHub) {
        return snap.status;
      }

      final commit = await _commit(snap);
      final push = await _run(
          ['push', '--quiet', repoUrl, '$commit:refs/heads/${snap.branch}']);
      if (push.exitCode == 0) {
        await _recordBase(epubPath, snap.localBlob);
        return SyncStatus.upToDate;
      }

      // Someone may have uploaded between our fetch and push. If so, look
      // again at what they changed; otherwise it's a genuine failure.
      final (_, latest) = await _fetch();
      if (latest == snap.commit || attempt >= 2) throw _failure(push);
    }
  }

  /// Replaces the local book with GitHub's. If the local copy has anything
  /// GitHub has never seen, it's kept alongside and its path returned, unless
  /// [keepLocal] is false.
  Future<String?> update(String epubPath, {bool keepLocal = true}) async {
    final snap = await _snapshot(epubPath);
    if (snap.remoteBlob == null) {
      throw const GitHubSyncException('This book is no longer on GitHub.');
    }
    if (snap.status == SyncStatus.upToDate) return null;

    final bytes = await _readBlob(snap.remoteBlob!);
    try {
      EpubService.pagesFromBytes(bytes);
    } catch (_) {
      throw const GitHubSyncException(
          "The copy on GitHub can't be read, so yours was left alone.");
    }

    final target = await File(epubPath).resolveSymbolicLinks();
    String? backup;
    if (keepLocal && snap.status != SyncStatus.updateAvailable) {
      backup = await _backupPath(epubPath);
      // The exact bytes we compared, even if the file has changed since.
      await File(backup)
          .writeAsBytes(await _readBlob(snap.localBlob), flush: true);
    }

    final temp = File('$target.download');
    await temp.writeAsBytes(bytes, flush: true);
    if (await _hash(target) != snap.localBlob) {
      await temp.delete();
      throw const GitHubSyncException(
          'The book changed while updating. Please try again.');
    }
    await temp.rename(target);
    await _recordBase(epubPath, snap.remoteBlob!);
    return backup;
  }

  // ── Comparing ──────────────────────────────────────────────────────────────

  Future<_Snapshot> _snapshot(String epubPath) async {
    final (branch, commit) = await _fetch();
    final localBlob = await _hash(epubPath);
    final name = File(epubPath).uri.pathSegments.last;

    var repoPath = name;
    String? remoteBlob;
    if (commit != null) {
      final match = await _findByName(commit, name);
      if (match != null) (repoPath, remoteBlob) = match;
    }

    final baseBlob = (await _readBases())[epubPath];
    final SyncStatus status;
    if (remoteBlob == null) {
      status = SyncStatus.notOnGitHub;
    } else if (await _sameBook(remoteBlob, localBlob)) {
      status = SyncStatus.upToDate;
      if (baseBlob != remoteBlob) await _recordBase(epubPath, remoteBlob);
    } else if (await _wasOnGitHub(commit!, repoPath, localBlob)) {
      status = SyncStatus.updateAvailable;
    } else if (remoteBlob == baseBlob) {
      status = SyncStatus.localChanges;
    } else {
      status = SyncStatus.diverged;
    }

    return _Snapshot(
      status: status,
      branch: branch,
      commit: commit,
      repoPath: repoPath,
      localBlob: localBlob,
      remoteBlob: remoteBlob,
      baseBlob: baseBlob,
    );
  }

  /// Finds a file called [name] anywhere in the repo, preferring an exact
  /// match and then the one nearest the top. Ignores case, as macOS and
  /// Windows can't hold two names differing only by case.
  Future<(String, String)?> _findByName(String commit, String name) async {
    final listing = await _git(['ls-tree', '-r', '-z', commit]);
    (String, String)? best;
    var bestScore = 1 << 30;
    for (final entry in listing.split('\x00')) {
      final tab = entry.indexOf('\t');
      if (tab < 0) continue;
      final path = entry.substring(tab + 1);
      final parts = path.split('/');
      if (parts.last.toLowerCase() != name.toLowerCase()) continue;
      final score = parts.length + (parts.last == name ? 0 : 1000);
      if (score < bestScore) {
        bestScore = score;
        best = (path, entry.substring(0, tab).split(' ')[2]);
      }
    }
    return best;
  }

  Future<bool> _wasOnGitHub(String commit, String path, String blob) async {
    final log = await _git([
      'log', '-m', '--full-history', '--no-renames', '--format=', '--raw', //
      '--no-abbrev', commit, '--', path,
    ]);
    final versions = RegExp(r'^:+[0-7 ]+ ([0-9a-f ]+) [A-Z]+\t', multiLine: true)
        .allMatches(log)
        .expand((m) => m.group(1)!.split(' '))
        .where((b) => b.contains(RegExp('[^0]')))
        .toSet();
    if (versions.contains(blob)) return true;
    for (final version in versions) {
      if (await _sameBook(version, blob)) return true;
    }
    return false;
  }

  Future<bool> _sameBook(String a, String b) async =>
      a == b || await _fingerprint(a) == await _fingerprint(b);

  File get _fingerprintsFile =>
      File('${cacheDir.path}/recipe-manager-fingerprints-v1.json');

  /// Identifies a book by its contents. Cached, since every past version of
  /// the book may need checking and a version never changes.
  Future<String> _fingerprint(String blob) async {
    final cache = await _readJson(_fingerprintsFile);
    final known = cache[blob];
    if (known != null) return known;
    final bytes = await _readBlob(blob);
    final print = await Isolate.run(() => contentFingerprint(bytes));
    cache[blob] = print;
    await _fingerprintsFile.writeAsString(jsonEncode(cache), flush: true);
    return print;
  }

  /// A hash of everything in the book a reader would notice. Saving always
  /// produces different bytes, because the zip holds timestamps and the table
  /// of contents gets renumbered, and Calibre adds notes of its own; none of
  /// that means somebody changed a recipe.
  static String contentFingerprint(List<int> epub) {
    try {
      final parts = <String>[];
      for (final f in ZipDecoder().decodeBytes(epub).files) {
        if (!f.isFile || f.name == 'META-INF/calibre_bookmarks.txt') continue;
        var content = f.content as List<int>;
        if (f.name == 'OEBPS/toc.ncx') {
          content = utf8.encode(utf8
              .decode(content)
              .replaceAll(RegExp(r'\s*playOrder="\d+"'), '')
              .replaceAll(RegExp(r'\s+'), ' ')
              .replaceAll('> <', '><'));
        } else if (f.name == 'OEBPS/Text/index_split_001.xhtml') {
          // The generated contents page, where saving can move blank lines.
          content = utf8.encode(utf8
              .decode(content)
              .replaceAll(RegExp(r'<p\b[^>]*>(?:&#160;|&nbsp;|\s)*</p>'), '')
              .replaceAll(RegExp(r'\s+'), ' ')
              .replaceAll('> <', '><'));
        } else if (f.name == 'OEBPS/content.opf') {
          content = utf8.encode(utf8
              .decode(content)
              .replaceAll(
                  RegExp(r'<meta\b[^>]*\bname="calibre:[^>]*>'), '')
              .replaceAll(
                  RegExp(r'<dc:contributor\b[^>]*>[^<]*calibre[^<]*'
                      r'</dc:contributor>'),
                  '')
              .replaceAll(
                  RegExp(r'<dc:date\b[^>]*event="modification"[^>]*>[^<]*'
                      r'</dc:date>'),
                  '')
              .replaceAll(RegExp(r'\s+'), ' ')
              .replaceAll('> <', '><'));
        }
        parts.add('${f.name}\x00${sha256.convert(content)}');
      }
      if (parts.isNotEmpty) {
        parts.sort();
        return sha256.convert(utf8.encode(parts.join('\n'))).toString();
      }
    } catch (_) {
      // Not a readable book: fall through and compare it byte for byte.
    }
    return 'raw:${sha256.convert(epub)}';
  }

  /// Recipes changed locally, and recipes only GitHub has.
  Future<(List<String>, List<String>)> _recipeDifferences(
      _Snapshot snap) async {
    try {
      final localBytes = await _readBlob(snap.localBlob);
      final otherBytes = await _readBlob(snap.baseBlob ?? snap.remoteBlob!);
      final local = _textFiles(localBytes);
      final other = _textFiles(otherBytes);
      const generated = {
        'Text/index_split_001.xhtml',
        'Text/attributions.xhtml',
      };
      final remoteBytes = await _readBlob(snap.remoteBlob!);
      final base = snap.baseBlob == null ? null : other;
      final changed = [
        for (final p in EpubService.pagesFromBytes(localBytes))
          if (!generated.contains(p.href) &&
              local['OEBPS/${p.href}'] != other['OEBPS/${p.href}'])
            p.title,
        if (snap.baseBlob != null)
          for (final p in EpubService.pagesFromBytes(otherBytes))
            if (!local.containsKey('OEBPS/${p.href}')) '${p.title} (deleted)',
      ];
      final missing = [
        for (final p in EpubService.pagesFromBytes(remoteBytes))
          if (!local.containsKey('OEBPS/${p.href}') &&
              !(base?.containsKey('OEBPS/${p.href}') ?? false))
            p.title,
      ];
      return (changed, missing);
    } catch (_) {
      return (const <String>[], const <String>[]); // Only a hint; the dialog copes without it.
    }
  }

  Map<String, String> _textFiles(List<int> epub) => {
        for (final f in ZipDecoder().decodeBytes(epub).files)
          if (f.isFile && f.name.endsWith('.xhtml'))
            f.name: utf8.decode(f.content as List<int>, allowMalformed: true),
      };

  Future<String> _backupPath(String epubPath) async {
    final now = DateTime.now().toIso8601String();
    final stamp =
        '${now.substring(0, 10)} ${now.substring(11, 19).replaceAll(':', '')}';
    final stem = epubPath.replaceFirst(
        RegExp(r'\.epub$', caseSensitive: false), '');
    var path = '$stem (my version $stamp).epub';
    for (var n = 2; await File(path).exists(); n++) {
      path = '$stem (my version $stamp $n).epub';
    }
    return path;
  }

  // ── Last-synced versions ───────────────────────────────────────────────────

  File get _basesFile => File('${cacheDir.path}/recipe-manager-sync.json');

  Future<Map<String, String>> _readBases() => _readJson(_basesFile);

  Future<Map<String, String>> _readJson(File file) async {
    try {
      return Map<String, String>.from(
          jsonDecode(await file.readAsString()) as Map);
    } catch (_) {
      // Missing or damaged. Without a sync record, a book that differs counts
      // as diverged, which is safe; fingerprints are just worked out again.
      return {};
    }
  }

  Future<void> _recordBase(String epubPath, String blob) async {
    final bases = await _readBases();
    bases[epubPath] = blob;
    await _basesFile.writeAsString(jsonEncode(bases), flush: true);
  }

  // ── Git ────────────────────────────────────────────────────────────────────

  /// Fetches the default branch; returns its name and latest commit (null if
  /// the repo is empty).
  Future<(String, String?)> _fetch() async {
    if (!await File('${cacheDir.path}/HEAD').exists()) {
      await cacheDir.create(recursive: true);
      await _git(['init', '--quiet', '--bare', cacheDir.path]);
    }
    final head = await _git(['ls-remote', '--symref', repoUrl, 'HEAD']);
    final branch = RegExp(r'^ref: refs/heads/(\S+)\s+HEAD', multiLine: true)
        .firstMatch(head)
        ?.group(1);
    if (branch == null) return ('main', null);

    final ref = 'refs/remotes/origin/$branch';
    await _git(['fetch', '--quiet', '--no-tags', repoUrl,
      '+refs/heads/$branch:$ref']);
    return (branch, (await _git(['rev-parse', ref])).trim());
  }

  /// Stores the file in the clone and returns its git hash.
  Future<String> _hash(String path) async => (await _git(
          ['hash-object', '-w', '--no-filters', File(path).absolute.path]))
      .trim();

  Future<Uint8List> _readBlob(String blob) async {
    final result = await _run(['cat-file', 'blob', blob], binary: true);
    if (result.exitCode != 0) throw _failure(result);
    return Uint8List.fromList(result.stdout as List<int>);
  }

  Future<String> _commit(_Snapshot snap) async {
    final tmp = await Directory.systemTemp.createTemp('recipe_manager_index');
    try {
      final env = {'GIT_INDEX_FILE': '${tmp.path}/index'};
      if (snap.commit != null) {
        await _git(['read-tree', snap.commit!], env: env);
      }
      await _git([
        'update-index', '--add', '--cacheinfo', //
        '100644,${snap.localBlob},${snap.repoPath}',
      ], env: env);
      final tree = (await _git(['write-tree'], env: env)).trim();

      return (await _git([
        'commit-tree', tree, //
        if (snap.commit != null) ...['-p', snap.commit!],
        '-m', 'Update ${snap.repoPath}',
      ], env: await _identity()))
          .trim();
    } finally {
      await tmp.delete(recursive: true);
    }
  }

  /// Family members may never have configured git, which would otherwise
  /// refuse to commit.
  Future<Map<String, String>> _identity() async {
    Future<String?> config(String key) async {
      final r = await _run(['config', key]);
      final value = (r.stdout as String).trim();
      return r.exitCode == 0 && value.isNotEmpty ? value : null;
    }

    final user = Platform.environment['USER'] ??
        Platform.environment['USERNAME'] ??
        'family';
    final name = await config('user.name') ?? user;
    final email = await config('user.email') ?? 'recipes@localhost';
    return {
      'GIT_AUTHOR_NAME': name,
      'GIT_AUTHOR_EMAIL': email,
      'GIT_COMMITTER_NAME': name,
      'GIT_COMMITTER_EMAIL': email,
    };
  }

  Future<String> _git(List<String> args, {Map<String, String>? env}) async {
    final result = await _run(args, env: env);
    if (result.exitCode != 0) throw _failure(result);
    return result.stdout as String;
  }

  Future<ProcessResult> _run(List<String> args,
      {Map<String, String>? env, bool binary = false}) async {
    try {
      return await Process.run(
        'git',
        ['--git-dir=${cacheDir.path}', ...args],
        environment: {
          'LC_ALL': 'C',
          // File names are names, not patterns.
          'GIT_LITERAL_PATHSPECS': '1',
          // There's no terminal to answer questions on, so fail instead.
          'GIT_TERMINAL_PROMPT': '0',
          'GIT_SSH_COMMAND': 'ssh -o BatchMode=yes -o ConnectTimeout=10 '
              '-o ServerAliveInterval=10 -o StrictHostKeyChecking=accept-new',
          ...?env,
        },
        stdoutEncoding: binary ? null : utf8,
        stderrEncoding: const Utf8Codec(allowMalformed: true),
      );
    } on ProcessException {
      throw const GitHubSyncException(
          'Git is not installed. Install it from https://git-scm.com and try again.');
    }
  }

  GitHubSyncException _failure(ProcessResult result) {
    final err = (result.stderr as String).trim();
    if (err.contains('xcode-select') || err.contains('xcrun: error')) {
      return const GitHubSyncException(
          'Git is not installed. Run "xcode-select --install" in Terminal and try again.');
    }
    if (err.contains('Permission denied (publickey') ||
        err.contains('Repository not found')) {
      return const GitHubSyncException(
          "GitHub didn't accept this computer's SSH key for the repo. Copy the "
          'key from GitHub Sharing and ask the repo owner to add it.');
    }
    if (err.contains('marked as read only') ||
        err.contains('Write access to repository not granted') ||
        RegExp(r'Permission to .* denied').hasMatch(err)) {
      return const GitHubSyncException(
          "This computer's SSH key can read the repo but not upload to it. Ask "
          'the repo owner to allow write access.');
    }
    if (err.contains('Could not resolve host') ||
        err.contains('Operation timed out') ||
        err.contains('Connection timed out') ||
        err.contains('Network is unreachable')) {
      return const GitHubSyncException("Couldn't reach GitHub.");
    }
    return GitHubSyncException(err.isEmpty ? 'Git failed.' : err);
  }
}
