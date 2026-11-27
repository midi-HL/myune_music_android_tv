import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'playlist_models.dart';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PlaylistManager {
  PlaylistManager({Future<Directory> Function()? documentsDirectory})
    : _documentsDirectory =
          documentsDirectory ?? getApplicationDocumentsDirectory;

  final Future<Directory> Function() _documentsDirectory;
  Future<void> _playlistWrites = Future<void>.value();
  bool _preserveOrphanSongFiles = false;
  Future<void> _playbackWrites = Future<void>.value();

  Future<void> _queuePlaybackWrite(Future<void> Function() operation) {
    final result = _playbackWrites.then((_) => operation());
    _playbackWrites = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  Future<void> savePlaybackSnapshot(PlaybackState state, List<String> queue) {
    final contents = jsonEncode({
      ...state.toJson(),
      'queue': List<String>.from(queue),
    });
    return _queuePlaybackWrite(() async {
      final file = await _getPlaybackStateFile();
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(contents, flush: true);
      await temporary.rename(file.path);
    });
  }

  static const String _playlistMetadataFileName = 'playlists_metadata.json';
  static const String _playlistRecoveryMarkerFileName =
      'playlists_recovery_required';
  static const String _songsSubdirectory = 'playlist_songs';
  static const String _allSongsOrderFileName = 'all_songs_order.json';
  static const String _artistSortOrderFileName = 'artist_sort_order.json';
  static const String _albumSortOrderFileName = 'album_sort_order.json';
  static const String _songMetadataCacheFileName = 'song_metadata_cache.json';
  static const String _migrationFlagKey = 'data_migrated_to_app_support';

  Future<String> _getLocalPath() async {
    // 文档目录
    final appDocDir = await _documentsDirectory();
    final appDir = Directory(
      p.join(appDocDir.path, 'myune_music', 'list_data'),
    );

    // 检查是否需要迁移旧数据
    await _migrateOldDataIfNeeded(appDir.path);

    // 确保目录存在
    if (!await appDir.exists()) {
      await appDir.create(recursive: true);
    }

    return appDir.path;
  }

  // 检查并迁移旧数据
  Future<void> _migrateOldDataIfNeeded(String newPath) async {
    final prefs = await SharedPreferences.getInstance();
    final isMigrated = prefs.getBool(_migrationFlagKey) ?? false;

    // 如果已经迁移过，则直接返回
    if (isMigrated) {
      return;
    }

    // 检查旧目录是否存在
    final oldDir = Directory('list_data');
    final newDir = Directory(newPath);

    // 如果旧目录不存在，则无需迁移
    if (!await oldDir.exists()) {
      // 标记为已迁移并返回
      await prefs.setBool(_migrationFlagKey, true);
      return;
    }

    // 检查新目录是否已存在且包含文件
    bool newDirHasFiles = false;
    if (await newDir.exists()) {
      final entities = await newDir.list().toList();
      newDirHasFiles = entities.isNotEmpty;
    }

    // 只有当新目录为空或不存在且旧目录存在时才进行迁移
    if (!newDirHasFiles) {
      // 确保新目录存在
      if (!await newDir.exists()) {
        await newDir.create(recursive: true);
      }
      await _performMigration(oldDir, newDir);
    }

    // 标记为已迁移
    await prefs.setBool(_migrationFlagKey, true);
  }

  // 执行实际的数据迁移操作
  Future<void> _performMigration(Directory oldDir, Directory newDir) async {
    // 迁移元数据文件
    final oldMetadataFile = File(
      p.join(oldDir.path, _playlistMetadataFileName),
    );
    if (await oldMetadataFile.exists()) {
      final newMetadataFile = File(
        p.join(newDir.path, _playlistMetadataFileName),
      );
      await oldMetadataFile.copy(newMetadataFile.path);
    }

    // 迁移所有歌曲排序文件
    final oldAllSongsOrderFile = File(
      p.join(oldDir.path, _allSongsOrderFileName),
    );
    if (await oldAllSongsOrderFile.exists()) {
      final newAllSongsOrderFile = File(
        p.join(newDir.path, _allSongsOrderFileName),
      );
      await oldAllSongsOrderFile.copy(newAllSongsOrderFile.path);
    }

    // 迁移艺术家排序文件
    final oldArtistSortOrderFile = File(
      p.join(oldDir.path, _artistSortOrderFileName),
    );
    if (await oldArtistSortOrderFile.exists()) {
      final newArtistSortOrderFile = File(
        p.join(newDir.path, _artistSortOrderFileName),
      );
      await oldArtistSortOrderFile.copy(newArtistSortOrderFile.path);
    }

    // 迁移专辑排序文件
    final oldAlbumSortOrderFile = File(
      p.join(oldDir.path, _albumSortOrderFileName),
    );
    if (await oldAlbumSortOrderFile.exists()) {
      final newAlbumSortOrderFile = File(
        p.join(newDir.path, _albumSortOrderFileName),
      );
      await oldAlbumSortOrderFile.copy(newAlbumSortOrderFile.path);
    }

    // 迁移歌单歌曲目录及其中的所有文件
    final oldSongsDir = Directory(p.join(oldDir.path, _songsSubdirectory));
    if (await oldSongsDir.exists()) {
      final newSongsDir = Directory(p.join(newDir.path, _songsSubdirectory));
      if (!await newSongsDir.exists()) {
        await newSongsDir.create(recursive: true);
      }

      // 复制所有歌单文件
      await for (final entity in oldSongsDir.list()) {
        if (entity is File) {
          final fileName = p.basename(entity.path);
          final newFile = File(p.join(newSongsDir.path, fileName));
          await entity.copy(newFile.path);
        }
      }
    }
  }

  // 获取歌单元数据文件的路径
  Future<File> _getMetadataFile() async {
    final path = await _getLocalPath();
    return File('$path/$_playlistMetadataFileName');
  }

  // 获取单个歌单歌曲路径文件的路径
  Future<File> _getSongFile(String playlistId) async {
    final path = await _getLocalPath();
    final songsDir = Directory('$path/$_songsSubdirectory');
    // 确保歌曲目录存在
    if (!await songsDir.exists()) {
      await songsDir.create(recursive: true);
    }
    return File('${songsDir.path}/$playlistId.json');
  }

  Future<List<Playlist>> loadPlaylists() async {
    try {
      final metadataFile = await _getMetadataFile();
      if (await File(
        p.join(metadataFile.parent.path, _playlistRecoveryMarkerFileName),
      ).exists()) {
        _preserveOrphanSongFiles = true;
      }
      final loadedPlaylists = await _readWithBackup(
        metadataFile,
        _decodePlaylistMetadata,
        onRecovery: () => _preserveOrphanSongFiles = true,
      );
      if (loadedPlaylists == null) {
        final songsDir = Directory(
          p.join(metadataFile.parent.path, _songsSubdirectory),
        );
        final hasSavedSongs =
            await songsDir.exists() &&
            await songsDir.list().any(
              (entity) => entity is File && entity.path.endsWith('.json'),
            );
        final hasMetadata =
            await metadataFile.exists() ||
            await File('${metadataFile.path}.bak').exists();
        if (hasMetadata || hasSavedSongs) {
          // Keep damaged files and orphaned song lists available for recovery.
          // Saving a default list here used to delete every old song file.
          _preserveOrphanSongFiles = true;
          return [Playlist(name: '收藏', isDefault: true)];
        }
        // 如果元数据文件不存在，则创建默认歌单并保存
        final List<Playlist> defaultPlaylists = [
          Playlist(name: '收藏', isDefault: true),
        ];
        // 调用 savePlaylists 会同时保存元数据和歌曲文件
        await savePlaylists(defaultPlaylists);
        return defaultPlaylists;
      }

      for (final playlist in loadedPlaylists) {
        try {
          final songFile = await _getSongFile(playlist.id);
          playlist.songFilePaths =
              await _readWithBackup(songFile, _decodeSongPaths) ?? [];
        } catch (e) {
          playlist.songFilePaths = [];
        }
      }
      return loadedPlaylists;
    } catch (e) {
      _preserveOrphanSongFiles = true;
      return [Playlist(name: '收藏', isDefault: true)];
    }
  }

  static List<Playlist> _decodePlaylistMetadata(String contents) =>
      (jsonDecode(contents) as List<dynamic>)
          .map((json) => Playlist.fromJson(json as Map<String, dynamic>))
          .toList();

  static List<String> _decodeSongPaths(String contents) =>
      (jsonDecode(contents) as List<dynamic>)
          .map((value) => value.toString())
          .toList();

  Future<T?> _readWithBackup<T>(
    File file,
    T Function(String) decode, {
    void Function()? onRecovery,
  }) async {
    final candidates = [file, File('${file.path}.bak')];
    for (var index = 0; index < candidates.length; index++) {
      final candidate = candidates[index];
      try {
        if (await candidate.exists()) {
          if (index > 0) onRecovery?.call();
          return decode(await candidate.readAsString());
        }
      } catch (_) {
        onRecovery?.call();
        // Try the last completed version without modifying the damaged copy.
      }
    }
    return null;
  }

  Future<void> _replaceFile(File file, String contents) async {
    final temporary = File('${file.path}.tmp');
    try {
      await temporary.writeAsString(contents, flush: true);
      await temporary.rename(file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<void> _writeWithBackup<T>(
    File file,
    String contents,
    T Function(String) decode,
  ) async {
    if (await file.exists()) {
      final previous = await file.readAsString();
      var valid = false;
      try {
        decode(previous);
        valid = true;
      } catch (_) {}
      final File preserved;
      if (valid) {
        preserved = File('${file.path}.bak');
      } else {
        var suffix = 0;
        var target = File('${file.path}.corrupt');
        while (await target.exists()) {
          target = File('${file.path}.corrupt.${++suffix}');
        }
        preserved = target;
      }
      await _replaceFile(preserved, previous);
    }
    await _replaceFile(file, contents);
  }

  Future<void> savePlaylists(List<Playlist> playlists) {
    // Capture before the first await; callers keep mutating these same objects.
    final metadata = jsonEncode(
      playlists.map((item) => item.toJson()).toList(),
    );
    final songs = {
      for (final playlist in playlists)
        playlist.id: jsonEncode(List<String>.from(playlist.songFilePaths)),
    };
    final result = _playlistWrites.then<void>((_) async {
      try {
        final metadataFile = await _getMetadataFile();
        final recoveryMarker = File(
          p.join(metadataFile.parent.path, _playlistRecoveryMarkerFileName),
        );
        if (await recoveryMarker.exists()) _preserveOrphanSongFiles = true;
        final previous = await _readWithBackup(
          metadataFile,
          _decodePlaylistMetadata,
          onRecovery: () => _preserveOrphanSongFiles = true,
        );
        if (previous == null &&
            (await metadataFile.exists() ||
                await File('${metadataFile.path}.bak').exists())) {
          _preserveOrphanSongFiles = true;
        }
        if (_preserveOrphanSongFiles && !await recoveryMarker.exists()) {
          // Persist protection before publishing replacement metadata. A later
          // process must not mistake the fallback list for a complete library.
          await _replaceFile(
            recoveryMarker,
            'Retain song files for recovery.\n',
          );
        }
        for (final entry in songs.entries) {
          await _writeWithBackup(
            await _getSongFile(entry.key),
            entry.value,
            _decodeSongPaths,
          );
        }
        // Publish metadata only after every referenced song file is complete.
        await _writeWithBackup(metadataFile, metadata, _decodePlaylistMetadata);

        if (_preserveOrphanSongFiles) return;
        // The metadata backup can still reference a recently removed playlist.
        final retainedIds = {
          ...songs.keys,
          ...?previous?.map((playlist) => playlist.id),
        };
        final songsDir = Directory(
          p.join(metadataFile.parent.path, _songsSubdirectory),
        );
        if (await songsDir.exists()) {
          await for (final entity in songsDir.list()) {
            if (entity is File && entity.path.endsWith('.json')) {
              final id = p.basenameWithoutExtension(entity.path);
              if (!retainedIds.contains(id)) await entity.delete();
            }
          }
        }
      } catch (e) {
        // Preserve the previous completed files if this save is interrupted.
      }
    });
    _playlistWrites = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  // 获取全部歌曲顺序文件的路径
  Future<File> _getAllSongsOrderFile() async {
    final path = await _getLocalPath();
    return File('$path/$_allSongsOrderFileName');
  }

  // 获取歌曲元数据缓存文件
  Future<File> getSongMetadataCacheFile() async {
    final path = await _getLocalPath();
    return File('$path/$_songMetadataCacheFileName');
  }

  // 加载全部歌曲的顺序（一个文件路径列表）
  Future<List<String>> loadAllSongsOrder() async {
    try {
      final file = await _getAllSongsOrderFile();
      if (await file.exists()) {
        final contents = await file.readAsString();
        // 将 JSON 数组转换为 List<String>
        return (jsonDecode(contents) as List<dynamic>).cast<String>();
      }
    } catch (e) {
      //
    }
    return []; // 如果文件不存在或出错，返回空列表
  }

  // 保存“全部歌曲”的顺序
  Future<void> saveAllSongsOrder(List<String> songFilePaths) async {
    try {
      final file = await _getAllSongsOrderFile();
      await file.writeAsString(jsonEncode(songFilePaths));
    } catch (e) {
      //
    }
  }

  Future<File> _getArtistSortOrderFile() async {
    final path = await _getLocalPath();
    return File(p.join(path, _artistSortOrderFileName));
  }

  // 获取专辑排序文件的路径
  Future<File> _getAlbumSortOrderFile() async {
    final path = await _getLocalPath();
    return File(p.join(path, _albumSortOrderFileName));
  }

  // 加载歌手的排序配置
  Future<Map<String, List<String>>> loadArtistSortOrders() async {
    try {
      final file = await _getArtistSortOrderFile();
      if (await file.exists()) {
        final contents = await file.readAsString();
        final json = jsonDecode(contents) as Map<String, dynamic>;
        return json.map(
          (key, value) => MapEntry(key, List<String>.from(value)),
        );
      }
    } catch (e) {
      // print('加载歌手排序失败: $e');
    }
    return {};
  }

  // 保存歌手的排序配置
  Future<void> saveArtistSortOrders(Map<String, List<String>> orders) async {
    try {
      final file = await _getArtistSortOrderFile();
      await file.writeAsString(jsonEncode(orders));
    } catch (e) {
      // print('保存歌手排序失败: $e');
    }
  }

  // 加载专辑的排序配置
  Future<Map<String, List<String>>> loadAlbumSortOrders() async {
    try {
      final file = await _getAlbumSortOrderFile();
      if (await file.exists()) {
        final contents = await file.readAsString();
        final json = jsonDecode(contents) as Map<String, dynamic>;
        return json.map(
          (key, value) => MapEntry(key, List<String>.from(value)),
        );
      }
    } catch (e) {
      // print('加载专辑排序失败: $e');
    }
    return {};
  }

  // 保存专辑的排序配置
  Future<void> saveAlbumSortOrders(Map<String, List<String>> orders) async {
    try {
      final file = await _getAlbumSortOrderFile();
      await file.writeAsString(jsonEncode(orders));
    } catch (e) {
      // print('保存专辑排序失败: $e');
    }
  }

  // 获取播放状态文件路径
  Future<File> _getPlaybackStateFile() async {
    final path = await _getLocalPath();
    return File('$path/playback_state.json');
  }

  // 获取播放队列文件路径
  Future<File> _getPlaybackQueueFile() async {
    final path = await _getLocalPath();
    return File('$path/playback_queue.json');
  }

  // 保存播放状态
  Future<void> savePlaybackState(PlaybackState state) async {
    try {
      final file = await _getPlaybackStateFile();
      await file.writeAsString(jsonEncode(state.toJson()));
    } catch (e) {
      //
    }
  }

  // 加载播放状态
  Future<PlaybackState?> loadPlaybackState() async {
    await _playbackWrites;
    try {
      final file = await _getPlaybackStateFile();
      if (await file.exists()) {
        final contents = await file.readAsString();
        final json = jsonDecode(contents) as Map<String, dynamic>;
        return PlaybackState.fromJson(json);
      }
    } catch (e) {
      //
    }
    return null;
  }

  // 清除播放状态
  Future<void> clearPlaybackState() => _queuePlaybackWrite(() async {
    try {
      final file = await _getPlaybackStateFile();
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      //
    }
  });

  // 保存播放队列
  Future<void> savePlaybackQueue(List<String> queue) async {
    try {
      final file = await _getPlaybackQueueFile();
      await file.writeAsString(jsonEncode(queue));
    } catch (e) {
      //
    }
  }

  // 加载播放队列
  Future<List<String>?> loadPlaybackQueue() async {
    await _playbackWrites;
    try {
      final snapshot = await _getPlaybackStateFile();
      if (await snapshot.exists()) {
        final data = jsonDecode(await snapshot.readAsString());
        if (data is Map && data['queue'] is List) {
          return List<String>.from(data['queue'] as List);
        }
      }
    } catch (_) {}
    try {
      final file = await _getPlaybackQueueFile();
      if (await file.exists()) {
        final contents = await file.readAsString();
        return (jsonDecode(contents) as List<dynamic>).cast<String>();
      }
    } catch (e) {
      //
    }
    return null;
  }

  // 清除播放队列
  Future<void> clearPlaybackQueue() => _queuePlaybackWrite(() async {
    try {
      final file = await _getPlaybackQueueFile();
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      //
    }
  });
}
