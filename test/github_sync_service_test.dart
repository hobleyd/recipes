import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:recipe_manager/epub_service.dart';
import 'package:recipe_manager/github_sync_service.dart';
import 'package:recipe_manager/models.dart';

/// One family member's computer: their own clone and their own book.
class _Person {
  final GitHubSyncService service;
  final String path;
  _Person(this.service, this.path);

  Future<SyncStatus> status() async => (await service.check(path)).status;

  Future<void> addRecipe(String title) async {
    final pages = await EpubService(path).loadPages();
    await EpubService(path).saveRecipe(
      title: title,
      description: '<p>desc</p>',
      ingredientSections: [
        IngredientSection(ingredients: [Ingredient(name: 'x')])
      ],
      method: '<p>method</p>',
      footnote: '',
      insertAfterPage: pages.firstWhere((p) => p.title == 'Contents'),
    );
  }

  // What pressing Save does when nothing has been changed.
  Future<void> saveUnchanged() async {
    final chapters = <EpubChapter>[];
    for (final p in await EpubService(path).loadPages()) {
      if (chapters.isEmpty || chapters.last.title != p.chapter) {
        chapters.add(EpubChapter(title: p.chapter, pages: []));
      }
      chapters.last.pages.add(p);
    }
    final before = await File(path).readAsBytes();
    // Zip timestamps have a two second resolution.
    await Future<void>.delayed(const Duration(milliseconds: 2100));
    await EpubService(path).reorderPages(chapters);
    expect(await File(path).readAsBytes(), isNot(before));
  }

  Future<List<String>> titles([String? other]) async =>
      (await EpubService(other ?? path).loadPages())
          .map((p) => p.title)
          .toList();
}

void main() {
  late Directory tmp;
  late String remote;
  late _Person alice;
  late _Person bob;

  Future<String> git(List<String> args) async {
    final r = await Process.run('git', args);
    expect(r.exitCode, 0, reason: r.stderr.toString());
    return r.stdout as String;
  }

  Future<_Person> person(String name) async {
    final dir = await Directory('${tmp.path}/$name home').create();
    return _Person(
      GitHubSyncService(
          repoUrl: remote, cacheDir: Directory('${dir.path}/clone')),
      '${dir.path}/Family [1] book.epub',
    );
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('github_sync_test');
    remote = '${tmp.path}/remote.git';
    await git(['init', '-q', '--bare', '-b', 'main', remote]);
    alice = await person('alice');
    bob = await person('bob');
    await EpubService.createCookbook(path: alice.path, title: 'Family');
  });

  tearDown(() => tmp.delete(recursive: true));

  // Alice has uploaded; Bob has the same copy.
  Future<void> share() async {
    expect(await alice.service.upload(alice.path), SyncStatus.upToDate);
    await File(alice.path).copy(bob.path);
    expect(await bob.status(), SyncStatus.upToDate);
  }

  test('first upload to an empty repo', () async {
    expect(await alice.status(), SyncStatus.notOnGitHub);
    await share();
    expect(await alice.status(), SyncStatus.upToDate);
  });

  test('changes travel from one person to the other', () async {
    await share();
    await alice.addRecipe('Soup');
    expect(await alice.status(), SyncStatus.localChanges);
    expect(await alice.service.upload(alice.path), SyncStatus.upToDate);

    expect(await bob.status(), SyncStatus.updateAvailable);
    expect(await bob.service.update(bob.path), isNull);
    expect(await bob.titles(), contains('Soup'));
    expect(await bob.status(), SyncStatus.upToDate);
  });

  test('an old copy is recognised without any sync record', () async {
    await alice.service.upload(alice.path);
    await File(alice.path).copy(bob.path);
    await alice.addRecipe('Soup');
    await alice.service.upload(alice.path);

    expect(await bob.status(), SyncStatus.updateAvailable);
    expect(await bob.service.upload(bob.path), SyncStatus.updateAvailable);
  });

  test("conflicting changes never overwrite either person's copy", () async {
    await share();
    await alice.addRecipe('Soup');
    await alice.service.upload(alice.path);
    await bob.addRecipe('Cake');
    final before = await git(['-C', remote, 'rev-parse', 'main']);

    final check = await bob.service.check(bob.path);
    expect(check.status, SyncStatus.diverged);
    expect(check.localRecipeChanges, ['Cake']);
    expect(await bob.service.upload(bob.path), SyncStatus.diverged);
    expect(await git(['-C', remote, 'rev-parse', 'main']), before);

    final backup = await bob.service.update(bob.path);
    expect(await bob.titles(), contains('Soup'));
    expect(await bob.titles(backup), contains('Cake'));

    // Having updated, Bob can add his recipe again and upload.
    await bob.addRecipe('Cake');
    expect(await bob.service.upload(bob.path), SyncStatus.upToDate);
    await alice.service.update(alice.path);
    expect(await alice.titles(), containsAll(['Soup', 'Cake']));
  });

  test('a conflict can replace the local copy without keeping it', () async {
    await share();
    await alice.addRecipe('Soup');
    await alice.service.upload(alice.path);
    await bob.addRecipe('Cake');

    expect(await bob.service.update(bob.path, keepLocal: false), isNull);
    expect(await bob.titles(), await alice.titles());
    expect(
        File(bob.path).parent.listSync().where((f) => f.path.contains('my version')),
        isEmpty);
  });

  test('saving without changes is not a difference', () async {
    await alice.addRecipe('Soup');
    await alice.service.upload(alice.path);
    await File(alice.path).copy(bob.path);
    await bob.saveUnchanged();
    // Bob has never synced, so nothing but the contents can show it matches.
    expect(await bob.status(), SyncStatus.upToDate);

    // Real changes on either side are still noticed.
    await bob.saveUnchanged();
    await alice.addRecipe('Cake');
    await alice.service.upload(alice.path);
    expect(await bob.status(), SyncStatus.updateAvailable);
    await bob.service.update(bob.path);
    await bob.addRecipe('Pie');
    expect(await bob.status(), SyncStatus.localChanges);
  });

  test('a first sync reports what differs on each side', () async {
    await File(alice.path).copy(bob.path);
    await alice.addRecipe('Soup');
    await alice.service.upload(alice.path);
    await bob.addRecipe('Cake');
    final check = await bob.service.check(bob.path);
    expect(check.syncedBefore, isFalse);
    expect(check.localRecipeChanges, ['Cake']);
    expect(check.missingRecipes, ['Soup']);
  });

  test('an unrelated book of the same name is kept', () async {
    await alice.service.upload(alice.path);
    await EpubService.createCookbook(path: bob.path, title: 'Other');
    expect(await bob.status(), SyncStatus.diverged);
    expect(await bob.service.upload(bob.path), SyncStatus.diverged);
  });

  test('finds the book in a folder and leaves other files alone', () async {
    final work = '${tmp.path}/work';
    await git(['clone', '-q', remote, work]);
    await Directory('$work/books').create();
    await File('$work/README.md').writeAsString('hi');
    await File(alice.path).copy('$work/books/Family [1] book.epub');
    await git(['-C', work, 'add', '.']);
    await git(['-C', work, '-c', 'user.name=t', '-c', 'user.email=t@t',
      '-c', 'commit.gpgsign=false', 'commit', '-qm', 'x']);
    await git(['-C', work, 'push', '-q', 'origin', 'HEAD:main']);

    expect(await alice.status(), SyncStatus.upToDate);
    await alice.addRecipe('Soup');
    expect(await alice.service.upload(alice.path), SyncStatus.upToDate);
    expect(await git(['-C', remote, 'ls-tree', '-r', '--name-only', 'main']),
        'README.md\nbooks/Family [1] book.epub\n');
  });

  test('an upload racing with someone else is refused', () async {
    await share();
    await alice.addRecipe('Soup');
    await bob.addRecipe('Cake');
    final results = await Future.wait([
      alice.service.upload(alice.path),
      bob.service.upload(bob.path),
    ]);
    expect(results, unorderedEquals([SyncStatus.upToDate, SyncStatus.diverged]));
  });

  test('a damaged copy on GitHub does not replace the local one', () async {
    await share();
    await File(alice.path).writeAsString('not an epub');
    await alice.service.upload(alice.path);
    await expectLater(
        bob.service.update(bob.path), throwsA(isA<GitHubSyncException>()));
    expect(await bob.titles(), contains('Contents'));
  });

  test('normaliseRepo', () {
    const ssh = 'git@github.com:me/my-recipes.git';
    for (final input in [
      'me/my-recipes',
      'https://github.com/me/my-recipes',
      'https://github.com/me/my-recipes.git',
      'ssh://git@github.com/me/my-recipes.git',
      ' $ssh ',
    ]) {
      expect(GitHubSyncService.normaliseRepo(input), ssh, reason: input);
    }
    for (final input in ['', 'recipes', '--upload-pack=x/y', 'https://evil.com/a/b']) {
      expect(GitHubSyncService.normaliseRepo(input), isNull, reason: input);
    }
  });
}
