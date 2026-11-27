import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/services/audio/audio_service.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:myune_music/theme/theme_provider.dart';

class _UnusedAudioService implements AudioService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('group ordering must not start native audio');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SettingsProvider settings;
  late ThemeProvider theme;
  final notifiers = <PlaylistContentNotifier>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = SettingsProvider();
    await settings.initializationFuture;
    theme = ThemeProvider();
    await theme.initialize();
  });

  tearDown(() {
    for (final notifier in notifiers) {
      notifier.dispose();
    }
    notifiers.clear();
    theme.dispose();
    settings.dispose();
  });

  Song song(String path, {bool otherGroup = false}) => Song(
    title: path,
    artist: otherGroup ? 'Another artist' : 'Grouped artist',
    album: otherGroup ? 'Another album' : 'Grouped album',
    filePath: path,
  );

  for (final artistView in [true, false]) {
    final label = artistView ? 'artist' : 'album';
    final groupName = artistView ? 'Grouped artist' : 'Grouped album';

    PlaylistContentNotifier library(List<Song> songs, {List<String>? saved}) {
      final orders = <String, List<String>>{
        if (saved != null) groupName: saved,
      };
      final notifier = PlaylistContentNotifier.forThemeTesting(
        settings,
        theme,
        NotificationService(),
        audioService: _UnusedAudioService(),
        extractArtworkColor: (_) async => Colors.blue,
        artistSortOrders: artistView ? orders : const {},
        albumSortOrders: artistView ? const {} : orders,
      );
      notifier.allSongs.addAll(songs);
      notifiers.add(notifier);
      return notifier;
    }

    void open(PlaylistContentNotifier notifier) {
      if (artistView) {
        notifier.setActiveArtistView(groupName);
      } else {
        notifier.setActiveAlbumView(groupName);
      }
      expect(
        notifier.currentDetailViewContext,
        artistView ? DetailViewContext.artist : DetailViewContext.album,
      );
      expect(notifier.activeDetailTitle, groupName);
    }

    List<String> paths(PlaylistContentNotifier notifier) =>
        notifier.activeSongList.map((song) => song.filePath).toList();

    test(
      '$label saved order keeps old songs and appends new library songs',
      () {
        final a = song('/a.mp3');
        final b = song('/b.mp3');
        final c = song('/new-c.mp3');
        final d = song('/new-d.mp3');
        final notifier = library(
          [a, b, c, d, song('/other.mp3', otherGroup: true)],
          saved: [b.filePath, a.filePath],
        );
        open(notifier);
        expect(paths(notifier), [
          b.filePath,
          a.filePath,
          c.filePath,
          d.filePath,
        ]);
        expect(notifier.activeSongList, [same(b), same(a), same(c), same(d)]);
        // Reopening must apply the same stored preference without dropping the
        // newly discovered items or turning the result into a growing list.
        open(notifier);
        expect(paths(notifier), [
          b.filePath,
          a.filePath,
          c.filePath,
          d.filePath,
        ]);
      },
    );

    test(
      '$label saved order removes duplicates, stale and other-group paths',
      () {
        final notifier = library(
          [
            song('/a.mp3'),
            song('/b.mp3'),
            song('/new.mp3'),
            song('/other.mp3', otherGroup: true),
          ],
          saved: ['/gone.mp3', '/b.mp3', '/b.mp3', '/other.mp3', '/a.mp3'],
        );
        open(notifier);
        expect(paths(notifier), ['/b.mp3', '/a.mp3', '/new.mp3']);
      },
    );

    test('$label expired or empty saved order still shows current group', () {
      for (final saved in <List<String>>[
        [],
        ['/gone.mp3'],
      ]) {
        final notifier = library([
          song('/b.mp3'),
          song('/a.mp3'),
        ], saved: saved);
        open(notifier);
        expect(paths(notifier), ['/b.mp3', '/a.mp3']);
      }
    });

    test('$label without a saved order retains the library order', () {
      final notifier = library([
        song('/c.mp3'),
        song('/other.mp3', otherGroup: true),
        song('/a.mp3'),
        song('/b.mp3'),
      ]);
      open(notifier);
      expect(paths(notifier), ['/c.mp3', '/a.mp3', '/b.mp3']);
    });
  }
}
