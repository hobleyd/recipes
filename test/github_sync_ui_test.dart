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
  Future<String?> update(String epubPath) async {
    calls.add('update');
    final kept = status == SyncStatus.diverged ? '/x/kept.epub' : null;
    status = SyncStatus.upToDate;
    return kept;
  }
}

void main() {
  late Directory tmp;
  late String path;

  // The screen does real file IO, which needs real time to complete.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 15; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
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
    await settle(tester);
  }

  testWidgets('saving offers an upload', (tester) async {
    final sync = _FakeSync(SyncStatus.localChanges);
    await open(tester, sync);
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.text('Upload to GitHub?'), findsOneWidget);
    await tester.tap(find.text('Upload'));
    await settle(tester);
    expect(sync.calls, ['upload']);
    expect(find.text('Uploaded to GitHub.'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('opening an outdated book asks to update', (tester) async {
    final sync = _FakeSync(SyncStatus.updateAvailable);
    await open(tester, sync);
    expect(find.text('Update from GitHub?'), findsOneWidget);
    expect(sync.calls, isEmpty);
    await tester.tap(find.text('Update'));
    await settle(tester);
    expect(sync.calls, ['update']);
    expect(find.text('Updated from GitHub.'), findsOneWidget);
  });

  testWidgets('a conflict on save offers only to keep both', (tester) async {
    final sync = _FakeSync(SyncStatus.diverged);
    await open(tester, sync);
    await tester.tap(find.text('Not now'));
    await settle(tester);
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.textContaining('• Cake'), findsOneWidget);
    expect(find.text('Upload'), findsNothing);
    await tester.tap(find.text('Update and keep both'));
    await settle(tester);
    expect(sync.calls, ['update']);
    expect(find.textContaining('kept as "kept.epub"'), findsOneWidget);
  });

  testWidgets('without a repo, saving points to the settings', (tester) async {
    await open(tester, null);
    await tester.tap(find.text('Save'));
    await settle(tester);
    await tester.tap(find.text('Set up'));
    await settle(tester);
    expect(find.text('GitHub Sharing'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), 'nonsense');
    await tester.tap(find.widgetWithText(FilledButton, 'Save').last);
    await settle(tester);
    expect(find.textContaining('Enter a GitHub repo'), findsOneWidget);
  });
}
