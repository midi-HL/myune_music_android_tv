import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/services/audio/audio_service.dart';
import 'package:myune_music/services/network/remote_media_registry.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:myune_music/theme/theme_provider.dart';

class _Player implements mpv.Player {
  @override
  mpv.PlayerState state = const mpv.PlayerState();
  int pauses = 0;
  int plays = 0;
  Completer<void>? sessionStarted;
  Completer<void>? sessionReleased;
  @override
  Future<void> pause() async {
    pauses++;
    state = state.copyWith(playing: false, playWhenReady: false);
  }

  @override
  Future<void> play() async {
    plays++;
    state = state.copyWith(playing: true, playWhenReady: true);
  }

  @override
  Future<void> add(mpv.Media media) async {
    state = state.copyWith(
      playlist: mpv.Playlist([
        ...state.playlist.items,
        media,
      ], index: state.playlist.index),
    );
  }

  @override
  Future<void> setMediaSession(mpv.MediaSession? session) async {
    if (sessionStarted?.isCompleted == false) sessionStarted!.complete();
    if (sessionReleased != null) await sessionReleased!.future;
  }

  @override
  Future<void> stop() async {
    state = state.copyWith(
      playing: false,
      playWhenReady: false,
      playlist: mpv.Playlist.empty,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected player operation: $invocation');
}

class _FakeAudio implements AudioService {
  @override
  final _Player player = _Player();
  final replacements = <String?>[];
  Completer<void>? opening;
  Completer<void>? opened;
  Completer<void>? replacementStarted;
  Completer<void>? replacementReleased;

  @override
  Future<void> enableGapless() async {}
  @override
  Future<void> disableGapless() async {}
  @override
  Future<void> replaceNext(
    String? path, {
    bool Function()? shouldContinue,
  }) async {
    replacements.add(path);
    if (replacementStarted?.isCompleted == false) {
      replacementStarted!.complete();
    }
    if (replacementReleased != null) await replacementReleased!.future;
    if (shouldContinue?.call() == false) return;
    final previous = player.state.playlist;
    final items = previous.items.take(1).toList();
    if (path != null) items.add(mpv.Media(path));
    player.state = player.state.copyWith(playlist: mpv.Playlist(items));
  }

  @override
  Future<void> removeFirst() async {
    final items = player.state.playlist.items.skip(1).toList();
    player.state = player.state.copyWith(playlist: mpv.Playlist(items));
  }

  @override
  Future<void> playSongGapless(
    String currentPath, {
    String? nextPath,
    required double pitch,
    required double rate,
    required List<double> eqGains,
    required List<int> eqFrequencies,
    bool exclusiveMode = false,
    bool Function()? shouldContinue,
    bool Function()? shouldPlay,
  }) async {
    opened?.complete();
    if (opening != null) await opening!.future;
    if (shouldContinue?.call() == false) return;
    player.state = player.state.copyWith(
      playlist: mpv.Playlist([
        mpv.Media(currentPath),
        if (nextPath != null) mpv.Media(nextPath),
      ]),
      playing: shouldPlay?.call() ?? true,
      playWhenReady: shouldPlay?.call() ?? true,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected audio operation: $invocation');
}

class _Notifier extends PlaylistContentNotifier {
  _Notifier(
    SettingsProvider settings,
    ThemeProvider theme,
    _FakeAudio audio,
    Playlist playlist,
    int index,
  ) : super.forThemeTesting(
        settings,
        theme,
        NotificationService(),
        audioService: audio,
        extractArtworkColor: (_) async => null,
        playingPlaylist: playlist,
        playingSongIndex: index,
      );

  @override
  Future<void> savePlaybackState() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SettingsProvider settings;
  late ThemeProvider theme;
  late _FakeAudio audio;
  late Playlist playlist;
  late _Notifier notifier;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'enableOnlineLyrics': false,
      'lyricSourceOrder': ['online'],
    });
    settings = SettingsProvider();
    await settings.initializationFuture;
    theme = ThemeProvider();
    await theme.initialize();
    final songs = ['nas:test:one', 'nas:test:two']
        .map(
          (path) => Song(
            title: path,
            artist: 'artist',
            filePath: path,
            albumArt: Uint8List.fromList([1]),
          ),
        )
        .toList();
    for (final song in songs) {
      RemoteMediaRegistry.register(song.filePath, song);
    }
    playlist = Playlist(
      name: 'queue',
      songs: songs,
      songFilePaths: songs.map((song) => song.filePath).toList(),
    );
    audio = _FakeAudio();
    notifier = _Notifier(settings, theme, audio, playlist, 1);
    audio.player.state = audio.player.state.copyWith(
      playlist: mpv.Playlist([mpv.Media(playlist.songFilePaths[1])]),
      playing: true,
      playWhenReady: true,
    );
  });

  tearDown(() {
    notifier.dispose();
    settings.dispose();
    theme.dispose();
    RemoteMediaRegistry.clear();
  });

  Future<void> enable() async {
    notifier.updateGaplessMode(true);
    await notifier.waitForPlaybackOperationsForTesting();
  }

  test(
    'enabling stop at the queue end removes a preload; disabling restores it',
    () async {
      await enable();
      expect(audio.replacements.last, playlist.songFilePaths.first);
      notifier.setStopAfterQueue(true);
      await notifier.waitForPlaybackOperationsForTesting();
      expect(audio.replacements.last, isNull);
      expect(audio.player.state.playlist.items.length, 1);
      notifier.setStopAfterQueue(false);
      await notifier.waitForPlaybackOperationsForTesting();
      expect(audio.replacements.last, playlist.songFilePaths.first);
    },
  );

  test(
    'pause during preload refresh does not issue a stale native play',
    () async {
      await enable();
      audio.player.state = audio.player.state.copyWith(
        playlist: mpv.Playlist([mpv.Media(playlist.songFilePaths.last)]),
      );
      audio.replacementStarted = Completer<void>();
      audio.replacementReleased = Completer<void>();

      final play = notifier.play();
      await audio.replacementStarted!.future;
      final pause = notifier.pause();
      audio.replacementReleased!.complete();
      await Future.wait([play, pause]);

      expect(audio.player.plays, 0);
      expect(audio.player.pauses, 1);
      expect(audio.player.state.playWhenReady, isFalse);
      expect(notifier.isPlaying, isFalse);
    },
  );

  test('enabling stop before the last item retains the next item', () async {
    notifier.dispose();
    notifier = _Notifier(settings, theme, audio, playlist, 0);
    audio.player.state = audio.player.state.copyWith(
      playlist: mpv.Playlist([mpv.Media(playlist.songFilePaths.first)]),
    );
    await enable();
    notifier.setStopAfterQueue(true);
    await notifier.waitForPlaybackOperationsForTesting();
    expect(audio.replacements.last, playlist.songFilePaths.last);
  });

  test(
    'a stop toggle during slow native open removes its stale preload afterwards',
    () async {
      await enable();
      audio.opening = Completer<void>();
      audio.opened = Completer<void>();
      final selecting = notifier.playSongFromQueue(1);
      await audio.opened!.future;
      notifier.setStopAfterQueue(true);
      audio.opening!.complete();
      await selecting;
      await notifier.waitForPlaybackOperationsForTesting();
      expect(audio.player.state.playlist.items.length, 1);
      expect(audio.replacements.last, isNull);
    },
  );

  test(
    'a boundary transition racing the toggle pauses and aligns logical identity',
    () async {
      await enable();
      audio.player.state = audio.player.state.copyWith(
        playlist: mpv.Playlist(audio.player.state.playlist.items, index: 1),
      );
      notifier.setStopAfterQueue(true);
      await notifier.handleGaplessTransitionForTesting();
      await notifier.waitForPlaybackOperationsForTesting();
      expect(audio.player.pauses, 1);
      expect(audio.player.state.playWhenReady, isFalse);
      expect(notifier.currentSong?.filePath, playlist.songFilePaths.first);
      expect(notifier.currentPlayingQueueIndex, 0);
      expect(audio.player.state.playlist.items.length, 1);
      expect(notifier.isPlaying, isFalse);
      await notifier.play();
      expect(audio.player.state.playWhenReady, isTrue);
    },
  );

  test('a non-boundary transition is not paused by stop-after-queue', () async {
    notifier.dispose();
    notifier = _Notifier(settings, theme, audio, playlist, 0);
    audio.player.state = audio.player.state.copyWith(
      playlist: mpv.Playlist([mpv.Media(playlist.songFilePaths.first)]),
    );
    await enable();
    notifier.setStopAfterQueue(true);
    await notifier.waitForPlaybackOperationsForTesting();
    // Set explicit play intent before the simulated native transition.
    await notifier.play();
    audio.player.state = audio.player.state.copyWith(
      playlist: mpv.Playlist(audio.player.state.playlist.items, index: 1),
    );
    await notifier.handleGaplessTransitionForTesting();
    expect(audio.player.pauses, 0);
    expect(notifier.currentSong?.filePath, playlist.songFilePaths.last);
    expect(audio.player.state.playlist.items.length, 1);
  });

  test(
    'an ordinary gapless transition appends the following preload',
    () async {
      notifier.dispose();
      notifier = _Notifier(settings, theme, audio, playlist, 0);
      audio.player.state = audio.player.state.copyWith(
        playlist: mpv.Playlist([mpv.Media(playlist.songFilePaths.first)]),
      );
      await enable();
      await notifier.play();
      audio.player.state = audio.player.state.copyWith(
        playlist: mpv.Playlist(audio.player.state.playlist.items, index: 1),
      );
      await notifier.handleGaplessTransitionForTesting();
      expect(audio.player.pauses, 0);
      expect(notifier.currentSong?.filePath, playlist.songFilePaths.last);
      expect(audio.player.state.playlist.items.length, 2);
      expect(audio.player.state.playWhenReady, isTrue);
    },
  );

  for (final stop in [false, true]) {
    test(
      'a ${stop ? 'stop' : 'pause'} command during transition preserves newer intent',
      () async {
        await enable();
        audio.player.sessionStarted = Completer<void>();
        audio.player.sessionReleased = Completer<void>();
        audio.player.state = audio.player.state.copyWith(
          playlist: mpv.Playlist(audio.player.state.playlist.items, index: 1),
        );
        notifier.setStopAfterQueue(true);
        final transition = notifier.handleGaplessTransitionForTesting();
        await audio.player.sessionStarted!.future;
        final command = stop ? notifier.stop() : notifier.pause();
        audio.player.sessionReleased!.complete();
        await Future.wait([transition, command]);
        expect(audio.player.state.playWhenReady, isFalse);
        expect(notifier.isPlaying, isFalse);
        expect(
          notifier.currentSong?.filePath,
          stop ? null : playlist.songFilePaths.first,
        );
      },
    );
  }

  test(
    'manual NEXT while a boundary transition is pending wins the old commit',
    () async {
      await enable();
      audio.player.sessionStarted = Completer<void>();
      audio.player.sessionReleased = Completer<void>();
      audio.player.state = audio.player.state.copyWith(
        playlist: mpv.Playlist(audio.player.state.playlist.items, index: 1),
      );
      notifier.setStopAfterQueue(true);
      final transition = notifier.handleGaplessTransitionForTesting();
      await audio.player.sessionStarted!.future;
      final next = notifier.playNext();
      audio.player.sessionReleased!.complete();
      await Future.wait([transition, next]);
      expect(notifier.currentSong?.filePath, playlist.songFilePaths.last);
      expect(notifier.currentPlayingQueueIndex, 1);
      expect(audio.player.state.playWhenReady, isTrue);
      expect(audio.player.state.playlist.items.length, 1);
    },
  );
}
