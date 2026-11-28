import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_content_widget.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/playlist/song_cover_store.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/theme/theme_provider.dart';

class _Playback extends ChangeNotifier implements PlaylistContentNotifier {
  _Playback({required this.multiSelect, String name = '测试歌单'})
    : playlists = [Playlist(id: 'manual', name: name)];

  bool multiSelect;
  @override
  final List<Playlist> playlists;
  @override
  final SongCoverStore coverStore = SongCoverStore();
  @override
  final List<Song> currentPlaylistSongs = [
    Song(title: 'Test song', artist: 'Artist', filePath: '/song.mp3'),
  ];
  @override
  int get selectedIndex => 0;
  @override
  bool get isMultiSelectMode => multiSelect;
  @override
  bool get isSearching => false;
  @override
  bool get isWritingReplayGain => false;
  @override
  bool get isLoadingSongs => false;
  @override
  Song? get currentSong => null;
  @override
  Playlist? get playingPlaylist => null;
  @override
  List<Song> get selectedSongs => currentPlaylistSongs;
  @override
  Set<String> get selectedSongPaths => {'/song.mp3'};
  @override
  String coverCacheKey(String path) => path;
  @override
  Uint8List? coverOfCacheKey(String key) => null;
  @override
  void requestSongCover(String path) {}
  @override
  void releaseSongCover(String path) {}
  @override
  void exitMultiSelectMode() {
    multiSelect = false;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _pumpToolbar(
  WidgetTester tester,
  _Playback playback,
  double width,
) async {
  tester.view.physicalSize = const Size(1280, 720);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({});
  final settings = SettingsProvider();
  await settings.initializationFuture;
  addTearDown(settings.dispose);
  addTearDown(playback.dispose);
  addTearDown(playback.coverStore.dispose);
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<PlaylistContentNotifier>.value(value: playback),
        ChangeNotifierProvider<SettingsProvider>.value(value: settings),
      ],
      child: MaterialApp(
        theme: ThemeProvider().lightThemeData.copyWith(
          platform: TargetPlatform.android,
          textTheme: ThemeProvider().lightThemeData.textTheme.apply(
            fontFamily: 'misans',
          ),
        ),
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(size: Size(640, 360)),
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                // At 640dp / 100% scale, the real rail, playlist list and
                // divider use 80 + 150 + 1dp. HeadSongListWidget adds 32dp.
                width: width,
                height: 360,
                child: const HeadSongListWidget(),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final font = FontLoader('misans')
      ..addFont(rootBundle.load('assets/fonts/MiSansVF.ttf'));
    await font.load();
  });

  testWidgets('narrow playlist multi-select keeps every action reachable', (
    tester,
  ) async {
    final playback = _Playback(multiSelect: true);
    await _pumpToolbar(tester, playback, 409);
    expect(tester.takeException(), isNull);
    for (final label in [
      '取消全选',
      '添加到歌单',
      '添加到播放队列',
      '扫描并写入 ReplayGain 标签',
      '从列表中移除歌曲',
      '取消多选',
    ]) {
      final action = find.byTooltip(label);
      expect(action.hitTestable(), findsOneWidget);
      final bounds = tester.getRect(action);
      expect(bounds.left, greaterThanOrEqualTo(16));
      expect(bounds.right, lessThanOrEqualTo(393));
    }
    await tester.tap(find.byTooltip('取消多选'));
    await tester.pumpAndSettle();
    expect(playback.multiSelect, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow playlist long name leaves normal actions reachable', (
    tester,
  ) async {
    await _pumpToolbar(
      tester,
      _Playback(multiSelect: false, name: '这是一个非常长的测试歌单名称用于检查操作按钮'),
      409,
    );
    expect(tester.takeException(), isNull);
    for (final label in ['排序歌曲', '多选歌曲', '搜索歌曲']) {
      expect(find.byTooltip(label).hitTestable(), findsOneWidget);
    }
  });

  testWidgets('wide playlist multi-select retains a single action row', (
    tester,
  ) async {
    await _pumpToolbar(tester, _Playback(multiSelect: true), 1000);
    expect(tester.takeException(), isNull);
    final first = tester.getCenter(find.byTooltip('取消全选'));
    final last = tester.getCenter(find.byTooltip('取消多选'));
    expect(first.dy, last.dy);
    expect(find.byTooltip('取消多选').hitTestable(), findsOneWidget);
  });

  testWidgets('wide playlist long name leaves normal actions reachable', (
    tester,
  ) async {
    await _pumpToolbar(
      tester,
      _Playback(multiSelect: false, name: List.filled(12, '很长的歌单名称').join()),
      1000,
    );
    expect(tester.takeException(), isNull);
    for (final label in ['排序歌曲', '多选歌曲', '搜索歌曲']) {
      expect(find.byTooltip(label).hitTestable(), findsOneWidget);
    }
  });
}
