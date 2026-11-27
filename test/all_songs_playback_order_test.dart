import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_manager.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/services/audio/audio_service.dart';
import 'package:myune_music/services/network/remote_media_registry.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:myune_music/theme/theme_provider.dart';

class _TrackedPlaylistManager extends PlaylistManager {
  _TrackedPlaylistManager({
    required Future<Directory> Function() documentsDirectory,
  }) : super(documentsDirectory: documentsDirectory);

  final List<Future<void>> _pendingWrites = [];

  Future<void> _track(Future<void> write) {
    _pendingWrites.add(write);
    return write;
  }

  Future<void> waitForPendingWrites() async {
    while (_pendingWrites.isNotEmpty) {
      final batch = List<Future<void>>.from(_pendingWrites);
      _pendingWrites.clear();
      await Future.wait(batch);
    }
  }

  @override
  Future<void> savePlaylists(List<Playlist> playlists) =>
      _track(super.savePlaylists(playlists));

  @override
  Future<void> saveAllSongsOrder(List<String> songFilePaths) =>
      _track(super.saveAllSongsOrder(songFilePaths));

  @override
  Future<void> saveAlbumSortOrders(Map<String, List<String>> orders) =>
      _track(super.saveAlbumSortOrders(orders));

  @override
  Future<void> saveArtistSortOrders(Map<String, List<String>> orders) =>
      _track(super.saveArtistSortOrders(orders));
}

class _Player implements mpv.Player {
  @override
  mpv.PlayerState state = const mpv.PlayerState();
  Completer<void>? sessionStarted;
  Completer<void>? sessionReleased;

  @override
  Future<void> setMediaSession(mpv.MediaSession? session) async {
    if (sessionStarted?.isCompleted == false) sessionStarted!.complete();
    if (sessionReleased != null) await sessionReleased!.future;
  }

  @override
  Future<void> add(mpv.Media media) async {
    state = state.copyWith(
      playlist: mpv.Playlist([...state.playlist.items, media]),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected player operation: $invocation');
}

class _Audio implements AudioService {
  @override
  final _Player player = _Player();
  final openedPaths = <String>[];
  final replacements = <String?>[];
  Completer<void>? opening;
  Completer<void>? opened;

  @override
  Future<void> enableGapless() async {}

  @override
  Future<void> replaceNext(String? path) async {
    replacements.add(path);
    player.state = player.state.copyWith(
      playlist: mpv.Playlist([
        ...player.state.playlist.items.take(1),
        if (path != null) mpv.Media(path),
      ]),
    );
  }

  @override
  Future<void> removeFirst() async {
    player.state = player.state.copyWith(
      playlist: mpv.Playlist(player.state.playlist.items.skip(1).toList()),
    );
  }

  @override
  Future<void> playSong(
    String filePath, {
    required double pitch,
    required double rate,
    required List<double> eqGains,
    required List<int> eqFrequencies,
    bool exclusiveMode = false,
    bool Function()? shouldContinue,
    bool Function()? shouldPlay,
  }) => playSongGapless(
    filePath,
    pitch: pitch,
    rate: rate,
    eqGains: eqGains,
    eqFrequencies: eqFrequencies,
    exclusiveMode: exclusiveMode,
    shouldContinue: shouldContinue,
    shouldPlay: shouldPlay,
  );

  @override
  Future<void> playSongGapless(
    String filePath, {
    String? nextPath,
    required double pitch,
    required double rate,
    required List<double> eqGains,
    required List<int> eqFrequencies,
    bool exclusiveMode = false,
    bool Function()? shouldContinue,
    bool Function()? shouldPlay,
  }) async {
    if (opened?.isCompleted == false) opened!.complete();
    if (opening != null) await opening!.future;
    if (shouldContinue?.call() == false) return;
    openedPaths.add(filePath);
    player.state = player.state.copyWith(
      playlist: mpv.Playlist([
        mpv.Media(filePath),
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
    _Audio audio,
    PlaylistManager manager, {
    Playlist? playingPlaylist,
  }) : super.forThemeTesting(
         settings,
         theme,
         NotificationService(),
         audioService: audio,
         extractArtworkColor: (_) async => null,
         playlistManager: manager,
         playingPlaylist: playingPlaylist,
       );

  @override
  Future<void> savePlaybackState() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory documents;
  late _TrackedPlaylistManager manager;
  late SettingsProvider settings;
  late ThemeProvider theme;
  late _Audio audio;
  late _Notifier notifier;
  late List<Song> songs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'enableOnlineLyrics': false,
      'lyricSourceOrder': ['online'],
      'data_migrated_to_app_support': true,
    });
    documents = await Directory.systemTemp.createTemp('starnote-all-order-');
    manager = _TrackedPlaylistManager(
      documentsDirectory: () async => documents,
    );
    settings = SettingsProvider();
    await settings.initializationFuture;
    theme = ThemeProvider();
    await theme.initialize();
    audio = _Audio();
    songs = ['a', 'b', 'c']
        .map(
          (name) => Song(
            title: name,
            artist: 'artist',
            filePath: 'nas:sort:$name',
            albumArt: Uint8List.fromList([1]),
          ),
        )
        .toList();
    for (final song in songs) {
      RemoteMediaRegistry.register(song.filePath, song);
    }
    notifier = _Notifier(settings, theme, audio, manager);
    notifier.allSongs.addAll(songs);
    notifier.allSongsVirtualPlaylist.songFilePaths = paths(songs);
    notifier.allSongsVirtualPlaylist.songs = List<Song>.from(songs);
  });

  tearDown(() async {
    await notifier.waitForPlaybackOperationsForTesting();
    notifier.dispose();
    await manager.waitForPendingWrites();
    settings.dispose();
    theme.dispose();
    RemoteMediaRegistry.clear();
    await documents.delete(recursive: true);
  });

  Future<void> gapless() async {
    notifier.updateGaplessMode(true);
    await notifier.waitForPlaybackOperationsForTesting();
  }

  Future<void> descending() =>
      notifier.sortAllSongs(criterion: SortCriterion.file, descending: true);

  void expectOrder(List<Song> expected) {
    expect(paths(notifier.allSongs), paths(expected));
    expect(notifier.allSongsVirtualPlaylist.songFilePaths, paths(expected));
    expect(paths(notifier.allSongsVirtualPlaylist.songs!), paths(expected));
  }

  test(
    'sort preserves the current song and NEXT follows its new index',
    () async {
      await notifier.playSongFromAllSongs(0);
      await descending();
      expectOrder([songs[2], songs[1], songs[0]]);
      expect(notifier.currentSong?.filePath, songs[0].filePath);
      expect(notifier.currentPlayingQueueIndex, 2);
      expect(await manager.loadAllSongsOrder(), paths(notifier.allSongs));
      await notifier.playNext();
      expect(audio.openedPaths.last, songs[2].filePath);
    },
  );

  test(
    'sort refreshes the preload even when the current index is unchanged',
    () async {
      await notifier.playSongFromAllSongs(1);
      await gapless();
      expect(audio.replacements.last, songs[2].filePath);
      final opens = audio.openedPaths.length;
      await descending();
      await notifier.waitForPlaybackOperationsForTesting();
      expect(notifier.currentSong?.filePath, songs[1].filePath);
      expect(notifier.currentPlayingQueueIndex, 1);
      expect(audio.replacements.last, songs[0].filePath);
      expect(audio.openedPaths.length, opens);
    },
  );

  test(
    'reorder synchronizes queue rows and their actual click targets',
    () async {
      await notifier.playSongFromAllSongs(0);
      await gapless();
      await notifier.reorderAllSongs(2, 1);
      await notifier.waitForPlaybackOperationsForTesting();
      expectOrder([songs[0], songs[2], songs[1]]);
      expect(paths(notifier.playingQueueSongs), paths(notifier.allSongs));
      expect(audio.replacements.last, songs[2].filePath);
      final clickedPath = notifier.playingQueueSongs[1].filePath;
      await notifier.playSongFromQueue(1);
      expect(audio.openedPaths.last, clickedPath);
      expect(notifier.currentSong?.filePath, clickedPath);
    },
  );

  test(
    'reorder preserves a current item that shifts with another row',
    () async {
      await notifier.playSongFromAllSongs(1);
      await notifier.reorderAllSongs(0, 2);
      expectOrder([songs[1], songs[2], songs[0]]);
      expect(notifier.currentPlayingQueueIndex, 0);
      await notifier.playNext();
      expect(audio.openedPaths.last, songs[2].filePath);
    },
  );

  test(
    'moving to the top updates the queue and the wraparound preload',
    () async {
      await notifier.playSongFromAllSongs(2);
      await gapless();
      await notifier.moveSongToTopInAllSongs(1);
      await notifier.waitForPlaybackOperationsForTesting();
      expectOrder([songs[1], songs[0], songs[2]]);
      expect(notifier.currentPlayingQueueIndex, 2);
      expect(audio.replacements.last, songs[1].filePath);
    },
  );

  test(
    'viewing all songs does not alter an ordinary playing playlist',
    () async {
      notifier.dispose();
      final ordinary = Playlist(
        name: 'ordinary',
        songs: List<Song>.from(songs),
        songFilePaths: paths(songs),
      );
      notifier = _Notifier(
        settings,
        theme,
        audio,
        manager,
        playingPlaylist: ordinary,
      );
      notifier.allSongs.addAll(songs);
      notifier.allSongsVirtualPlaylist.songFilePaths = paths(songs);
      notifier.allSongsVirtualPlaylist.songs = List<Song>.from(songs);
      await notifier.playSongFromQueue(1);
      await gapless();
      notifier.setActiveAllSongsView();
      final replacements = audio.replacements.length;
      await descending();
      await notifier.reorderAllSongs(0, 2);
      await notifier.moveSongToTopInAllSongs(1);
      await notifier.waitForPlaybackOperationsForTesting();
      expect(notifier.playingPlaylist, same(ordinary));
      expect(paths(notifier.playingQueueSongs), paths(songs));
      expect(notifier.currentSong?.filePath, songs[1].filePath);
      expect(notifier.currentPlayingQueueIndex, 1);
      expect(audio.replacements.length, replacements);
    },
  );

  test('sorting the library preserves an independent dynamic queue', () async {
    await notifier.playFromDynamicList(List<Song>.from(songs), 1);
    // Dynamic playback starts in a temporary playlist context. Add through the
    // queue API to enter the independent-queue mode that this case exercises.
    await notifier.addSongsToPlayingQueue(List<Song>.from(songs));
    expect(notifier.isUsingQueue, isTrue);
    await gapless();
    final replacements = audio.replacements.length;
    await descending();
    await notifier.waitForPlaybackOperationsForTesting();
    expect(notifier.isUsingQueue, isTrue);
    expect(paths(notifier.playingQueueSongs), paths(songs));
    expect(notifier.currentSong?.filePath, songs[1].filePath);
    expect(notifier.currentQueueIndex, 1);
    expect(audio.replacements.length, replacements);
  });

  test(
    'sort during a slow open retains the requested item and latest preload',
    () async {
      await gapless();
      audio.opening = Completer<void>();
      audio.opened = Completer<void>();
      final selecting = notifier.playSongFromAllSongs(0);
      await audio.opened!.future;
      await descending();
      audio.opening!.complete();
      await selecting;
      await notifier.waitForPlaybackOperationsForTesting();
      expect(notifier.currentSong?.filePath, songs[0].filePath);
      expect(notifier.currentPlayingQueueIndex, 2);
      expect(audio.replacements.last, songs[2].filePath);
    },
  );

  test(
    'sort racing an entered preload commits the actual native song',
    () async {
      await notifier.playSongFromAllSongs(0);
      await gapless();
      audio.player.state = audio.player.state.copyWith(
        playlist: mpv.Playlist(audio.player.state.playlist.items, index: 1),
      );
      await descending();
      await notifier.waitForPlaybackOperationsForTesting();
      final opens = audio.openedPaths.length;
      await notifier.handleGaplessTransitionForTesting();
      expect(notifier.currentSong?.filePath, songs[1].filePath);
      expect(notifier.currentPlayingQueueIndex, 1);
      expect(audio.player.state.playlist.items.first.uri, songs[1].filePath);
      expect(audio.player.state.playlist.items.last.uri, songs[0].filePath);
      expect(audio.openedPaths.length, opens);
    },
  );

  test(
    'sort during a native metadata commit preserves the entered cursor',
    () async {
      await notifier.playSongFromAllSongs(0);
      await gapless();
      audio.player.state = audio.player.state.copyWith(
        playlist: mpv.Playlist(audio.player.state.playlist.items, index: 1),
      );
      audio.player.sessionStarted = Completer<void>();
      audio.player.sessionReleased = Completer<void>();
      final transition = notifier.handleGaplessTransitionForTesting();
      await audio.player.sessionStarted!.future;
      await descending();
      audio.player.sessionReleased!.complete();
      await transition;
      await notifier.waitForPlaybackOperationsForTesting();
      expect(notifier.currentSong?.filePath, songs[1].filePath);
      expect(audio.player.state.playlist.items.first.uri, songs[1].filePath);
      expect(audio.player.state.playlist.items.last.uri, songs[0].filePath);
      await notifier.playNext();
      expect(audio.openedPaths.last, songs[0].filePath);
    },
  );

  test(
    'a library refresh during a native commit retains the entered cursor',
    () async {
      final library = Playlist(
        id: 'library',
        name: 'library',
        songs: List<Song>.from(songs),
        songFilePaths: paths(songs),
      );
      notifier.playlists.add(library);
      await notifier.playSongFromAllSongs(0);
      await gapless();
      audio.player.state = audio.player.state.copyWith(
        playlist: mpv.Playlist(audio.player.state.playlist.items, index: 1),
      );
      audio.player.sessionStarted = Completer<void>();
      audio.player.sessionReleased = Completer<void>();
      final transition = notifier.handleGaplessTransitionForTesting();
      await audio.player.sessionStarted!.future;
      final added = Song(
        title: 'd',
        artist: 'artist',
        filePath: 'nas:sort:d',
        albumArt: Uint8List.fromList([1]),
      );
      RemoteMediaRegistry.register(added.filePath, added);
      expect(
        await notifier.addSongsToPlaylistById(library.id, [added.filePath]),
        1,
      );
      audio.player.sessionReleased!.complete();
      await transition;
      await notifier.waitForPlaybackOperationsForTesting();
      expectOrder([...songs, added]);
      expect(notifier.currentSong?.filePath, songs[1].filePath);
      expect(audio.player.state.playlist.items.last.uri, songs[2].filePath);
      await notifier.playNext();
      expect(audio.openedPaths.last, songs[2].filePath);
    },
  );
}

List<String> paths(List<Song> songs) =>
    songs.map((song) => song.filePath).toList();
