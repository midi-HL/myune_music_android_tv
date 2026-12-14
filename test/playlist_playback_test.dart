import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;
import 'package:myune_music/lyrics/lyrics_handler.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/page/statistics_page/playback_tracker.dart';
import 'package:myune_music/services/audio/audio_service.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:myune_music/theme/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Song _song(String path) => Song(title: path, artist: 'test', filePath: path);

class _Settings extends Fake implements SettingsProvider {
  @override
  bool get useDynamicColor => false;
}

class _Theme extends Fake implements ThemeProvider {}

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

  void advance(String first, String second) {
    lists.add(mpv.Playlist([mpv.Media(first), mpv.Media(second)], index: 1));
  }
}

class _Player extends Fake implements mpv.Player {
  @override
  final stream = _Events();
  @override
  mpv.PlayerState get state => const mpv.PlayerState();

  final opened = <String>[];
  final removed = <int>[];
  final appended = <String>[];
  final sessions = <String?>[];
  Completer<void>? pitch;
  Completer<void>? resume;
  Completer<void>? session;
  Completer<void>? stopping;

  @override
  Future<void> setMediaSession(mpv.MediaSession? value) async {
    sessions.add(value?.title);
    await session?.future;
  }

  @override
  Future<void> setPitch(double value) async => await pitch?.future;
  @override
  Future<void> setRate(double value) async {}
  @override
  Future<void> setAudioExclusive(bool exclusive) async {}
  @override
  Future<void> updateAudioEffects(mpv.AudioEffects Function(mpv.AudioEffects) mapper) async {}
  @override
  Future<void> open(mpv.Media media, {bool? play}) async {
    if (play == true) opened.add(media.uri);
  }

  @override
  Future<void> openAll(List<mpv.Media> medias, {bool? play, int index = 0}) async {
    if (play == true) opened.add(medias[index].uri);
  }

  @override
  Future<void> remove(int index) async => removed.add(index);
  @override
  Future<void> add(mpv.Media media) async => appended.add(media.uri);
  @override
  Future<void> stop() async => await stopping?.future;
  @override
  Future<void> play() async => await resume?.future;
  @override
  Future<void> pause() async {}
  @override
  Future<void> dispose() async {
    await stream.plays.close();
    await stream.ends.close();
    await stream.lists.close();
  }
}

class _Notifier extends PlaylistContentNotifier {
  _Notifier(_Player player, _Lyrics lyrics, Future<Song> Function(String) prepare)
      : super.forPlaybackTest(
          _Settings(),
          _Theme(),
          NotificationService(),
          audio: AudioService.withPlayer(player),
          lyrics: lyrics,
          prepare: prepare,
        );

  @override
  Future<void> savePlaybackState() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Player player;
  late _Lyrics lyrics;
  late _Notifier notifier;
  late Map<String, Completer<Song>> pending;
  late List<String> prepared;
  final songs = ['a', 'b', 'c'].map(_song).toList();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    player = _Player();
    lyrics = _Lyrics();
    pending = {};
    prepared = [];
    notifier = _Notifier(player, lyrics, (path) {
      prepared.add(path);
      return pending[path]?.future ?? Future.value(_song(path));
    });
  });

  tearDown(() {
    PlaybackTracker().stopTracking();
    notifier.dispose();
  });

  test('停止立即作废正在准备的歌曲，迟到的播放器事件不能重启播放', () async {
    final metadata = pending['a'] = Completer<Song>();
    final request = notifier.playFromDynamicList(songs, 0);
    await pumpEventQueue();
    expect(prepared, ['a']);
    final stopping = player.stopping = Completer<void>();
    final stop = notifier.stop();
    metadata.complete(songs.first);
    await request;
    expect(player.sessions, isEmpty);
    expect(player.opened, isEmpty);
    stopping.complete();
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
      final pitch = player.pitch = Completer<void>();
      final request = notifier.playFromDynamicList(songs, 0);
      await pumpEventQueue();
      expect(player.sessions, ['a']);
      await notifier.stop();
      pitch.complete();
      await request;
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
    final resume = player.resume = Completer<void>();
    final request = notifier.play();
    await notifier.stop();
    resume.complete();
    await request;
    expect(notifier.isPlaying, isFalse);
    expect(notifier.currentSong, isNull);
  });

  test('无缝切歌等待元数据时切换歌单，旧回调不改新歌、索引或队首', () async {
    notifier.updateGaplessMode(true);
    await notifier.playFromDynamicList(songs, 0);
    final metadata = pending['b'] = Completer<Song>();
    player.stream.advance('a', 'b');
    expect(prepared, ['a', 'b']);
    await notifier.playFromDynamicList([_song('x'), _song('y')], 1);
    final playlist = notifier.playingPlaylist;
    metadata.complete(songs[1]);
    await pumpEventQueue();
    expect(notifier.playingPlaylist, same(playlist));
    expect(notifier.currentSong?.title, 'y');
    expect(notifier.currentPlayingQueueIndex, 1);
    expect(player.sessions, ['a', 'y']);
    expect(lyrics.loaded, ['a', 'y']);
    expect(player.removed, isEmpty);
    expect(player.appended, isEmpty);
  });

  test('等待媒体会话时手动选歌，旧回调不清理新歌的队首', () async {
    notifier.updateGaplessMode(true);
    await notifier.playFromDynamicList(songs, 0);
    final session = player.session = Completer<void>();
    player.stream.advance('a', 'b');
    await pumpEventQueue();
    expect(player.sessions.last, 'b');
    player.session = null;
    await notifier.playSongFromQueue(2);
    session.complete();
    await pumpEventQueue();
    expect(notifier.currentSong?.title, 'c');
    expect(notifier.currentPlayingQueueIndex, 2);
    expect(lyrics.loaded, ['a', 'c']);
    expect(player.removed, isEmpty);
    expect(player.appended, isEmpty);
  });

  test('无缝切歌正常完成，只移除一次旧队首并预加载下一首', () async {
    notifier.updateGaplessMode(true);
    await notifier.playFromDynamicList(songs, 0);
    player.stream.advance('a', 'b');
    player.stream.advance('a', 'b');
    await pumpEventQueue();
    expect(prepared, ['a', 'b']);
    expect(notifier.currentSong?.title, 'b');
    expect(notifier.currentPlayingQueueIndex, 1);
    expect(player.sessions, ['a', 'b']);
    expect(lyrics.loaded, ['a', 'b']);
    expect(player.removed, [0]);
    expect(player.appended, ['c']);
  });
}
