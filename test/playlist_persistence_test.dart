import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:myune_music/page/playlist/playlist_manager.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory documents;
  late Directory data;

  PlaylistManager manager() =>
      PlaylistManager(documentsDirectory: () async => documents);
  File metadata() => File(p.join(data.path, 'playlists_metadata.json'));
  File songs(String id) =>
      File(p.join(data.path, 'playlist_songs', '$id.json'));

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'data_migrated_to_app_support': true,
    });
    documents = await Directory.systemTemp.createTemp('starnote-playlists-');
    data = Directory(p.join(documents.path, 'myune_music', 'list_data'));
    await Directory(
      p.join(data.path, 'playlist_songs'),
    ).create(recursive: true);
  });

  tearDown(() async {
    await documents.delete(recursive: true);
  });

  test(
    'damaged metadata does not replace or delete the original song lists',
    () async {
      const damaged = '[{"id":"kept",';
      await metadata().writeAsString(damaged);
      await songs('kept').writeAsString(jsonEncode(['/music/kept.flac']));

      final store = manager();
      final loaded = await store.loadPlaylists();

      expect(loaded.single.isDefault, isTrue);
      expect(await metadata().readAsString(), damaged);
      expect(jsonDecode(await songs('kept').readAsString()), [
        '/music/kept.flac',
      ]);

      // A later user save can succeed while retaining the recovery evidence.
      await store.savePlaylists(loaded);
      expect(await File('${metadata().path}.corrupt').readAsString(), damaged);
      expect(jsonDecode(await songs('kept').readAsString()), [
        '/music/kept.flac',
      ]);
      final restarted = manager();
      await restarted.savePlaylists(await restarted.loadPlaylists());
      expect(jsonDecode(await songs('kept').readAsString()), [
        '/music/kept.flac',
      ]);
      expect(
        await File(p.join(data.path, 'playlists_recovery_required')).exists(),
        isTrue,
      );
    },
  );

  test(
    'missing metadata with saved songs is not treated as a new installation',
    () async {
      await songs('orphan').writeAsString(jsonEncode(['/music/orphan.mp3']));

      final store = manager();
      final loaded = await store.loadPlaylists();

      expect(loaded.single.isDefault, isTrue);
      expect(await metadata().exists(), isFalse);
      expect(await songs('orphan').exists(), isTrue);
      await store.savePlaylists(loaded);
      final restarted = manager();
      await restarted.savePlaylists(await restarted.loadPlaylists());
      expect(jsonDecode(await songs('orphan').readAsString()), [
        '/music/orphan.mp3',
      ]);
    },
  );

  test(
    'metadata backup retains the songs of a recently removed playlist',
    () async {
      final store = manager();
      await store.savePlaylists([
        Playlist(id: 'old', name: 'Old', songFilePaths: ['/music/old.mp3']),
      ]);
      await store.savePlaylists([
        Playlist(id: 'new', name: 'New', songFilePaths: ['/music/new.mp3']),
      ]);
      await metadata().writeAsString('[');

      final recoveredStore = manager();
      final loaded = await recoveredStore.loadPlaylists();

      expect(loaded.single.id, 'old');
      expect(loaded.single.songFilePaths, ['/music/old.mp3']);
      expect(await metadata().readAsString(), '[');
      await recoveredStore.savePlaylists(loaded);
      expect(await songs('new').exists(), isTrue);
    },
  );

  test(
    'a damaged song file uses its last completed backup without rewriting it',
    () async {
      final store = manager();
      final playlist = Playlist(
        id: 'kept',
        name: 'Kept',
        songFilePaths: ['/music/first.mp3'],
      );
      await store.savePlaylists([playlist]);
      playlist.songFilePaths.add('/music/second.mp3');
      await store.savePlaylists([playlist]);
      await songs('kept').writeAsString('[broken');

      final loaded = await manager().loadPlaylists();

      expect(loaded.single.songFilePaths, ['/music/first.mp3']);
      expect(await songs('kept').readAsString(), '[broken');
    },
  );

  test(
    'queued saves capture their own complete data before callers mutate it',
    () async {
      final store = manager();
      final playlist = Playlist(
        id: 'one',
        name: 'First',
        songFilePaths: ['/music/first.mp3'],
      );
      final first = store.savePlaylists([playlist]);
      playlist.name = 'Second';
      playlist.songFilePaths.add('/music/second.mp3');
      final second = store.savePlaylists([playlist]);
      await Future.wait([first, second]);

      final current = await manager().loadPlaylists();
      expect(current.single.name, 'Second');
      expect(current.single.songFilePaths, [
        '/music/first.mp3',
        '/music/second.mp3',
      ]);
      final oldMetadata =
          jsonDecode(await File('${metadata().path}.bak').readAsString())
              as List<dynamic>;
      expect((oldMetadata.single as Map<String, dynamic>)['name'], 'First');
      expect(
        jsonDecode(await File('${songs('one').path}.bak').readAsString()),
        ['/music/first.mp3'],
      );
      expect(await File('${metadata().path}.tmp').exists(), isFalse);
    },
  );

  test(
    'a clean installation still creates and reloads its default playlist',
    () async {
      final created = await manager().loadPlaylists();
      final loaded = await manager().loadPlaylists();

      expect(created.single.isDefault, isTrue);
      expect(loaded.single.id, created.single.id);
      expect(loaded.single.songFilePaths, isEmpty);
      expect(await metadata().exists(), isTrue);
    },
  );
}
