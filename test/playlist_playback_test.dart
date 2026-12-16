import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;
import 'package:myune_music/lyrics/lyrics_handler.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/services/audio/audio_service.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:myune_music/theme/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Song _song(String path) => Song(title: path, artist: 'test', filePath: path);

class _Lyrics extends Fake implements LyricsHandler {
  final loaded = <String>[];

  @override
  void clearLyrics() {}

  @override
  Future<void> loadLyricsForSong(String songFilePath) async {
    loaded.add(songFilePath);
  }

  @override
  void dispose() {}
}

class _Events extends Fake implements mpv.PlayerStream {
  final plays = StreamController<bool>.broadcast(sync: true);
  final ends = StreamController<bool>.broadcast(sync: true);
  final lists = StreamController<mpv.Playlist>.broadcast(sync: true);

  @override
  Stream<bool> get playing => plays.stream;
  @override
  Stream<bool> get completed => ends.stream;
  @override
  Stream<mpv.Playlist> get playlist => lists.stream;
}

// Hold an in-flight native call until the newer command has been submitted.
// LatestOperation serializes effects, so we must release before awaiting it.
class _Gate {
  final entered = Completer<void>();
  final release = Completer<void>();

  Future<void> wait() {
    entered.complete();
    return release.future;
  }
}

class _Player extends Fake implements mpv.Player {
  @override
  final _Events stream = _Events();
  @override
  mpv.PlayerState state = const mpv.PlayerState();

  final opened = <String>[];
  final removed = <int>[];
  final appended = <String>[];
  final sessions = <String?>[];
  int playCalls = 0;
  _Gate? pitch;
  _Gate? resume;
  _Gate? session;
  _Gate? stopping;
  _Gate? removal;
  _Gate? pausing;

  List<String> get paths => state.playlist.items.map((m) => m.uri).toList();

  // Real events update the snapshot first. Replaying a delayed stream event
  // alone leaves the new track and its native playlist untouched.
  void advance({bool notify = true}) {
    state = state.copyWith(
      playlist: state.playlist.copyWith(index: 1),
      completed: false,
    );
    if (notify) stream.lists.add(state.playlist);
  }

  void completeTrack() {
    state = state.copyWith(
      playing: false,
      playWhenReady: false,
      completed: true,
    );
    stream.plays.add(false);
    stream.ends.add(true);
  }

  void _setPlaying(bool playing) {
    state = state.copyWith(playing: playing, playWhenReady: playing);
    stream.plays.add(playing);
  }

  @override
  Future<void> setMediaSession(mpv.MediaSession? value) async {
    sessions.add(value?.title);
    await session?.wait();
  }

  @override
  Future<void> setPitch(double value) async => await pitch?.wait();
  @override
  Future<void> setRate(double value) async {}
  @override
  Future<void> setGapless(mpv.Gapless gapless) async {}
  @override
  Future<void> setPrefetchPlaylist(bool enabled) async {}
  @override
  Future<void> setAudioExclusive(bool exclusive) async {}
  @override
  Future<void> updateAudioEffects(
    mpv.AudioEffects Function(mpv.AudioEffects) mapper,
  ) async {}
  @override
  Future<void> open(mpv.Media media, {bool? play}) =>
      openAll([media], play: play);

  @override
  Future<void> openAll(
    List<mpv.Media> medias, {
    bool? play,
    int index = 0,
  }) async {
    opened.add(medias[index].uri);
    state = state.copyWith(
      playlist: mpv.Playlist(medias, index: index),
      completed: false,
    );
    _setPlaying(play ?? false);
  }

  @override
  Future<void> remove(int index) async {
    removed.add(index);
    await removal?.wait();
    final items = state.playlist.items.toList()..removeAt(index);
    state = state.copyWith(playlist: mpv.Playlist(items));
  }

  @override
  Future<void> add(mpv.Media media) async {
    appended.add(media.uri);
    state = state.copyWith(
      playlist: mpv.Playlist([...state.playlist.items, media]),
    );
  }

  @override
  Future<void> stop() async {
    await stopping?.wait();
    state = const mpv.PlayerState();
    stream.plays.add(false);
  }

  @override
  Future<void> play() async {
    playCalls++;
    await resume?.wait();
    _setPlaying(true);
  }

  @override
  Future<void> pause() async {
    await pausing?.wait();
    _setPlaying(false);
  }

  @override
  Future<void> dispose() async {
    await stream.plays.close();
    await stream.ends.close();
    await stream.lists.close();
  }
}

class _Notifier extends PlaylistContentNotifier {
  _Notifier(
    SettingsProvider settings,
    ThemeProvider theme,
    _Player player,
    _Lyrics lyrics,
    Future<Song> Function(String) prepare,
  ) : super.forThemeTesting(
        settings,
        theme,
        NotificationService(),
        audioService: AudioService.withPlayer(player),
        extractArtworkColor: (_) async => null,
        listenToPlayer: true,
        lyrics: lyrics,
        prepare: prepare,
      );

  @override
  Future<void> savePlaybackState() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SettingsProvider settings;
  late ThemeProvider theme;
  late _Player player;
  late _Lyrics lyrics;
  late _Notifier notifier;
  late Map<String, Completer<Song>> pending;
  late List<String> prepared;
  final songs = ['a', 'b', 'c'].map(_song).toList();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = SettingsProvider();
    await settings.initializationFuture;
    theme = ThemeProvider();
    await theme.initialize();
    player = _Player();
    lyrics = _Lyrics();
    pending = {};
    prepared = [];
    notifier = _Notifier(settings, theme, player, lyrics, (path) {
      prepared.add(path);
      return pending[path]?.future ?? Future.value(_song(path));
    });
  });

  tearDown(() async {
    notifier.dispose();
    await player.dispose();
    settings.dispose();
    theme.dispose();
  });

  Future<void> playGapless() async {
    notifier.updateGaplessMode(true);
    await notifier.playFromDynamicList(songs, 0);
    await notifier.waitForPlaybackOperationsForTesting();
    expect(player.paths, ['a', 'b']);
  }

  test('停止立即作废正在准备的歌曲，迟到的播放器事件不能重启播放', () async {
    final metadata = pending['a'] = Completer<Song>();
    final request = notifier.playFromDynamicList(songs, 0);
    await pumpEventQueue();
    expect(prepared, ['a']);
    final stopping = player.stopping = _Gate();
    final stop = notifier.stop();
    await stopping.entered.future;
    metadata.complete(songs.first);
    await request;
    expect(player.sessions, isEmpty);
    expect(player.opened, isEmpty);
    stopping.release.complete();
    await stop;
    player.stream.plays.add(true);
    player.stream.ends.add(true);
    await pumpEventQueue();
    expect(notifier.isPlaying, isFalse);
    expect(notifier.currentSong, isNull);
    expect(prepared, ['a']);
  });

  for (final gapless in [false, true]) {
    test('音频配置期间停止，不再打开媒体 (gapless=$gapless)', () async {
      if (gapless) notifier.updateGaplessMode(true);
      final pitch = player.pitch = _Gate();
      final request = notifier.playFromDynamicList(songs, 0);
      await pitch.entered.future;
      expect(player.sessions, ['a']);
      final stop = notifier.stop();
      pitch.release.complete();
      await Future.wait([request, stop]);
      expect(player.opened, isEmpty);
      expect(notifier.currentSong, isNull);
      expect(lyrics.loaded, isEmpty);
    });
  }

  test('正常暂停和恢复，停止后迟到的恢复不能翻转播放状态', () async {
    await notifier.playFromDynamicList(songs, 0);
    await notifier.play();
    expect(notifier.isPlaying, isTrue);
    await notifier.pause();
    expect(notifier.isPlaying, isFalse);
    final resume = player.resume = _Gate();
    final request = notifier.play();
    await resume.entered.future;
    final stop = notifier.stop();
    resume.release.complete();
    await Future.wait([request, stop]);
    expect(notifier.isPlaying, isFalse);
    expect(notifier.currentSong, isNull);
  });

  test('无缝切歌等待元数据时切换歌单，旧回调不改新歌、索引或队首', () async {
    await playGapless();
    final metadata = pending['b'] = Completer<Song>();
    player.advance();
    await pumpEventQueue();
    expect(prepared, ['a', 'b']);
    final selected = notifier.playFromDynamicList([_song('x'), _song('y')], 1);
    final playlist = notifier.playingPlaylist;
    metadata.complete(songs[1]);
    await selected;
    await notifier.waitForPlaybackOperationsForTesting();
    expect(player.paths, ['y', 'x']);
    expect(notifier.playingPlaylist, same(playlist));
    expect(notifier.currentSong?.title, 'y');
    expect(notifier.currentPlayingQueueIndex, 1);
    expect(player.sessions, ['a', 'y']);
    expect(lyrics.loaded, ['a', 'y']);
    expect(player.removed, isEmpty);
    expect(player.appended, isEmpty);
  });

  test('等待媒体会话时手动选歌，旧回调不清理新歌的队首', () async {
    await playGapless();
    final session = player.session = _Gate();
    player.advance();
    await session.entered.future;
    expect(player.sessions.last, 'b');
    player.session = null;
    final selected = notifier.playSongFromQueue(2);
    session.release.complete();
    await selected;
    await notifier.waitForPlaybackOperationsForTesting();
    expect(player.paths, ['c', 'a']);
    expect(notifier.currentSong?.title, 'c');
    expect(notifier.currentPlayingQueueIndex, 2);
    expect(lyrics.loaded, ['a', 'c']);
    expect(player.removed, isEmpty);
    expect(player.appended, isEmpty);
  });

  test('新歌单开始播放后才到达的旧无缝事件不能跳歌或删除队首', () async {
    await playGapless();
    final oldTransition = player.state.playlist.copyWith(index: 1);
    await notifier.playFromDynamicList([_song('x'), _song('y')], 0);
    await notifier.waitForPlaybackOperationsForTesting();
    player.stream.lists.add(oldTransition);
    await notifier.waitForPlaybackOperationsForTesting();
    expect(player.paths, ['x', 'y']);
    expect(notifier.currentSong?.title, 'x');
    expect(notifier.currentPlayingQueueIndex, 0);
    expect(prepared, ['a', 'x']);
    expect(player.removed, isEmpty);
    expect(player.appended, isEmpty);
  });

  test('新歌单准备中迟到的完成事件不能抢先播放下一首', () async {
    await notifier.playFromDynamicList(songs, 0);
    final metadata = pending['x'] = Completer<Song>();
    final request = notifier.playFromDynamicList([_song('x'), _song('y')], 0);
    await pumpEventQueue();
    expect(prepared, ['a', 'x']);
    player.completeTrack();
    await pumpEventQueue();
    metadata.complete(_song('x'));
    await request;
    expect(notifier.currentSong?.title, 'x');
    expect(player.opened, ['a', 'x']);
    expect(prepared, ['a', 'x']);
  });

  test('停止后无媒体可恢复，不能仅凭 play 回调显示播放中', () async {
    await notifier.playFromDynamicList(songs, 0);
    await notifier.stop();
    await notifier.play();
    expect(player.playCalls, 0);
    expect(player.paths, isEmpty);
    expect(notifier.currentSong, isNull);
    expect(notifier.isPlaying, isFalse);
  });

  test('等待旧歌停止时点播新歌，迟到的 stop 保留新歌', () async {
    await notifier.playFromDynamicList(songs, 0);
    final stopping = player.stopping = _Gate();
    final stop = notifier.stop();
    await stopping.entered.future;
    final selected = notifier.playSongFromQueue(2);
    stopping.release.complete();
    await Future.wait([stop, selected]);
    expect(notifier.currentSong?.title, 'c');
    expect(notifier.currentPlayingQueueIndex, 2);
    expect(lyrics.loaded, ['a', 'c']);
    expect(player.opened, ['a', 'c']);
  });

  test('无缝切歌等待元数据时停止，旧请求不得删除或追加歌曲', () async {
    await playGapless();
    final metadata = pending['b'] = Completer<Song>();
    player.advance();
    await pumpEventQueue();
    expect(prepared, ['a', 'b']);
    final stop = notifier.stop();
    metadata.complete(songs[1]);
    await stop;
    await notifier.waitForPlaybackOperationsForTesting();
    expect(notifier.currentSong, isNull);
    expect(notifier.isPlaying, isFalse);
    expect(player.removed, isEmpty);
    expect(player.appended, isEmpty);
    expect(player.sessions, ['a']);
  });

  test('停播后再次手动选歌，正常完成事件只前进一首', () async {
    await notifier.playFromDynamicList(songs, 0);
    await notifier.stop();
    expect(notifier.playingPlaylist, isNull);
    await notifier.playFromDynamicList(songs, 1);
    player.completeTrack();
    await pumpEventQueue();
    expect(player.opened, ['a', 'b', 'c']);
    expect(notifier.currentPlayingQueueIndex, 2);
    expect(notifier.currentSong?.title, 'c');
  });

  test('旧暂停请求返回时不能覆盖新歌的播放状态', () async {
    await notifier.playFromDynamicList(songs, 0);
    expect(notifier.isPlaying, isTrue);
    final pause = player.pausing = _Gate();
    final request = notifier.pause();
    await pause.entered.future;
    final selected = notifier.playSongFromQueue(1);
    pause.release.complete();
    await Future.wait([request, selected]);
    player.stream.plays.add(false);
    expect(notifier.isPlaying, isTrue);
    expect(notifier.currentSong?.title, 'b');
  });

  test('替换预加载曲目等待旧项移除期间停止，不能再次追加歌曲', () async {
    await notifier.playFromDynamicList(songs, 0);
    player.state = player.state.copyWith(
      playlist: const mpv.Playlist([mpv.Media('a'), mpv.Media('c')]),
    );
    final removal = player.removal = _Gate();
    notifier.updateGaplessMode(true);
    await removal.entered.future;
    expect(player.removed, [1]);
    final stop = notifier.stop();
    removal.release.complete();
    await stop;
    expect(player.appended, isEmpty);
    expect(notifier.currentSong, isNull);
  });

  test('无缝切歌正常完成，只移除一次旧队首并预加载下一首', () async {
    await playGapless();
    player.advance();
    await pumpEventQueue();
    await notifier.waitForPlaybackOperationsForTesting();
    expect(player.paths, ['b', 'c']);
    expect(prepared, ['a', 'b']);
    expect(notifier.currentSong?.title, 'b');
    expect(notifier.currentPlayingQueueIndex, 1);
    expect(player.sessions, ['a', 'b']);
    expect(lyrics.loaded, ['a', 'b']);
    expect(player.removed, [0]);
    expect(player.appended, ['c']);
  });

  test('native 已进入预载曲目后关闭无缝仍提交当前曲目且不再预载', () async {
    await playGapless();
    player.advance(notify: false);
    notifier.updateGaplessMode(false);
    // Reproduce a stream callback delayed until after the user toggled gapless.
    player.stream.lists.add(player.state.playlist);
    await pumpEventQueue();
    await notifier.waitForPlaybackOperationsForTesting();

    expect(notifier.currentSong?.title, 'b');
    expect(notifier.currentPlayingQueueIndex, 1);
    expect(player.paths, ['b']);
    expect(player.appended, isEmpty);
    expect(player.sessions, ['a', 'b']);
    expect(lyrics.loaded, ['a', 'b']);
  });
}
