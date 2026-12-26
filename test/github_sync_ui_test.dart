import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recipe_manager/epub_service.dart';
import 'package:recipe_manager/github_sync_service.dart';
import 'package:recipe_manager/main.dart';
import 'package:recipe_manager/providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSync implements GitHubSyncService {
  SyncStatus status;
  final calls = <String>[];
  _FakeSync(this.status);

  @override
  String get repoUrl => '';
  @override
  Directory get cacheDir => Directory.systemTemp;
  @override
  Future<SyncCheck> check(String epubPath) async => SyncCheck(status,
      remoteAuthor: 'Alice', localRecipeChanges: const ['Cake']);
  @override
  Future<SyncStatus> upload(String epubPath) async {
    calls.add('upload');
    return status = SyncStatus.upToDate;
  }

  @override
  Future<String?> update(String epubPath, {bool keepLocal = true}) async {
    calls.add(keepLocal ? 'update' : 'replace');
    final kept = keepLocal && status == SyncStatus.diverged ? '/x/kept.epub' : null;
    status = SyncStatus.upToDate;
    return kept;
  }
}

void main() {
  late Directory tmp;
  late String path;

  // The screen does real file IO, so wait for what should appear rather than
  // for a fixed time, which slow CI machines overrun.
  Future<void> waitFor(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 500 && finder.evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(finder, findsOneWidget);
    // Let dialogs and snack bars finish animating so they can be tapped.
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester tester, _FakeSync? sync) async {
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('github_ui_test');
      path = '${tmp.path}/book.epub';
      await EpubService.createCookbook(path: path, title: 'Family');
    });
    addTearDown(() => tmp.deleteSync(recursive: true));
    SharedPreferences.setMockInitialValues({'epub_path': path});
    await tester.pumpWidget(ProviderScope(
      overrides: [githubSyncProvider.overrideWith((ref) async => sync)],
      child: const RecipesApp(),
    ));
    await waitFor(tester, find.text('Save'));
  }

  testWidgets('saving offers an upload', (tester) async {
    final sync = _FakeSync(SyncStatus.localChanges);
    await open(tester, sync);
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.text('Save'));
    await waitFor(tester, find.text('Upload to GitHub?'));
    await tester.tap(find.text('Upload'));
    await waitFor(tester, find.text('Uploaded to GitHub.'));
    expect(sync.calls, ['upload']);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('opening an outdated book asks to update', (tester) async {
    final sync = _FakeSync(SyncStatus.updateAvailable);
    await open(tester, sync);
    await waitFor(tester, find.text('Update from GitHub?'));
    expect(sync.calls, isEmpty);
    await tester.tap(find.text('Update'));
    await waitFor(tester, find.text('Updated from GitHub.'));
    expect(sync.calls, ['update']);
  });

  testWidgets('a conflict on save offers to keep both, not to upload', (tester) async {
    final sync = _FakeSync(SyncStatus.diverged);
    await open(tester, sync);
    await waitFor(tester, find.text('Not now'));
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await waitFor(tester, find.textContaining('• Cake'));
    expect(find.text('Upload'), findsNothing);
    await tester.tap(find.text('Keep both'));
    await waitFor(tester, find.textContaining('kept as "kept.epub"'));
    expect(sync.calls, ['update']);
  });

  testWidgets('a conflict can replace the local copy', (tester) async {
    final sync = _FakeSync(SyncStatus.diverged);
    await open(tester, sync);
    await waitFor(tester, find.text('Replace mine'));
    await tester.tap(find.text('Replace mine'));
    await waitFor(tester, find.text('Updated from GitHub.'));
    expect(sync.calls, ['replace']);
  });

  testWidgets('without a repo, saving points to the settings', (tester) async {
    await open(tester, null);
    await tester.tap(find.text('Save'));
    await waitFor(tester, find.text('Set up'));
    await tester.tap(find.text('Set up'));
    await waitFor(tester, find.text('GitHub Sharing'));
    await tester.enterText(find.byType(TextFormField), 'nonsense');
    await tester.tap(find.widgetWithText(FilledButton, 'Save').last);
    await waitFor(tester, find.textContaining('Enter a GitHub repo'));
  });
}
