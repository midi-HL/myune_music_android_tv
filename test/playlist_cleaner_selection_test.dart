import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/playlist_cleaner.dart';

class _CleanerNotifier extends ChangeNotifier
    implements PlaylistContentNotifier {
  _CleanerNotifier(this.invalidFiles);

  final Map<String, MapEntry<String, List<String>>> invalidFiles;
  Map<String, Set<String>>? removedFiles;

  @override
  List<Playlist> get playlists => [
    for (final entry in invalidFiles.entries)
      Playlist(
        id: entry.key,
        name: entry.value.key,
        songFilePaths: entry.value.value,
      ),
  ];

  @override
  Future<Map<String, MapEntry<String, List<String>>>> findInvalidFiles({
    List<String>? playlistIds,
  }) async => {
    for (final entry in invalidFiles.entries)
      if (playlistIds == null || playlistIds.contains(entry.key))
        entry.key: entry.value,
  };

  @override
  Future<int> cleanInvalidFiles({
    Map<String, Set<String>>? filesToRemove,
  }) async {
    removedFiles = filesToRemove;
    return filesToRemove?.values.fold<int>(
          0,
          (total, paths) => total + paths.length,
        ) ??
        0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _openResults(
  WidgetTester tester,
  _CleanerNotifier notifier,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: PlaylistCleaner(notifier: notifier)),
    ),
  );
  await tester.tap(find.text('开始扫描'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('开始扫描').last);
  await _pumpDialog(tester);
}

// The underlying scan button keeps an indeterminate progress indicator until
// the result dialog closes, so the whole widget tree never settles here.
Future<void> _pumpDialog(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

List<CheckboxListTile> _resultCheckboxes(WidgetTester tester) => tester
    .widgetList<CheckboxListTile>(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(CheckboxListTile),
      ),
    )
    .toList();

void main() {
  testWidgets('shared invalid path supports select all and clear all', (
    tester,
  ) async {
    final notifier = _CleanerNotifier({
      'first': const MapEntry('First', ['/missing/shared.mp3']),
      'second': const MapEntry('Second', ['/missing/shared.mp3']),
    });
    addTearDown(notifier.dispose);
    await _openResults(tester, notifier);

    expect(find.text('扫描结果 (无效: 2)'), findsOneWidget);
    expect(find.text('清理 (1)'), findsOneWidget);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      true,
      true,
      true,
    ]);
    expect(find.text('取消全选无效文件'), findsOneWidget);

    await tester.tap(find.text('取消全选无效文件'));
    await _pumpDialog(tester);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      false,
      false,
      false,
    ]);
    expect(
      tester
          .widget<ElevatedButton>(find.widgetWithText(ElevatedButton, '清理 (0)'))
          .onPressed,
      isNull,
    );

    await tester.tap(find.text('全选无效文件 (2)'));
    await _pumpDialog(tester);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      true,
      true,
      true,
    ]);
    await tester.tap(find.text('清理 (1)'));
    await _pumpDialog(tester);
    expect(notifier.removedFiles, {
      'first': {'/missing/shared.mp3'},
      'second': {'/missing/shared.mp3'},
    });
    expect(find.text('已清理 2 个无效文件'), findsOneWidget);
  });

  testWidgets('partially selected shared paths can be selected and cleared', (
    tester,
  ) async {
    final notifier = _CleanerNotifier({
      'first': const MapEntry('First', [
        '/missing/shared.mp3',
        '/missing/unique.mp3',
      ]),
      'second': const MapEntry('Second', ['/missing/shared.mp3']),
    });
    addTearDown(notifier.dispose);
    await _openResults(tester, notifier);

    await tester.tap(find.text('shared.mp3').first);
    await _pumpDialog(tester);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      false,
      false,
      true,
      false,
    ]);
    await tester.tap(find.text('全选无效文件 (3)'));
    await _pumpDialog(tester);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      true,
      true,
      true,
      true,
    ]);
    await tester.tap(find.text('取消全选无效文件'));
    await _pumpDialog(tester);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      false,
      false,
      false,
      false,
    ]);
  });

  testWidgets('distinct invalid paths keep existing total toggle behavior', (
    tester,
  ) async {
    final notifier = _CleanerNotifier({
      'first': const MapEntry('First', ['/missing/first.mp3']),
      'second': const MapEntry('Second', ['/missing/second.mp3']),
    });
    addTearDown(notifier.dispose);
    await _openResults(tester, notifier);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      true,
      true,
      true,
    ]);
    await tester.tap(find.text('取消全选无效文件'));
    await _pumpDialog(tester);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      false,
      false,
      false,
    ]);
    await tester.tap(find.text('全选无效文件 (2)'));
    await _pumpDialog(tester);
    expect(_resultCheckboxes(tester).map((tile) => tile.value), [
      true,
      true,
      true,
    ]);
  });
}
