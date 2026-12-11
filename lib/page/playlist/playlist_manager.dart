import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'playlist_models.dart';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PlaylistManager {
  static const String _playlistMetadataFileName = 'playlists_metadata.json';
  static const String _songsSubdirectory = 'playlist_songs';
  static const String _allSongsOrderFileName = 'all_songs_order.json';
  static const String _artistSortOrderFileName = 'artist_sort_order.json';
  static const String _albumSortOrderFileName = 'album_sort_order.json';
  static const String _songMetadataCacheFileName = 'song_metadata_cache.json';
  static const String _migrationFlagKey = 'data_migrated_to_app_support';

  /// 歌单元数据加载失败（损坏/不可读）后置为 true：只读降级，
  /// 本次运行内禁止 savePlaylists 回写，避免用默认/残缺列表
  /// 覆盖元数据并删掉 playlist_songs 下的全部歌曲文件。
  bool _playlistsLoadFailed = false;

  /// 歌曲文件损坏已被隔离的歌单 id：其列表在内存中为空，
  /// 保存时不把空列表写回（原文件已改名保留，见 _quarantineCorruptFile）；
  /// 用户重新往该歌单加歌（列表非空）后恢复正常写入。
  final Set<String> _corruptSongPlaylistIds = {};

  static int _tmpFileCounter = 0;

  /// 原子写：先写同目录临时文件再 rename 覆盖目标，
  /// 进程被杀/断电时目标文件要么是旧内容要么是新内容，不会留半截 JSON。
  Future<void> _writeAtomically(File file, String contents) async {
    final tmpFile = File(
      '${file.path}.tmp-${DateTime.now().microsecondsSinceEpoch}-${_tmpFileCounter++}',
    );
    try {
      await tmpFile.writeAsString(contents, flush: true);
      await tmpFile.rename(file.path);
    } catch (e) {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {
        // 清理临时文件失败不掩盖原始错误
      }
      rethrow;
    }
  }

  /// 把损坏文件改名隔离为 `<原名>.corrupt-<时间戳>` 保留，不删除、不覆盖，
  /// 以便人工恢复。隔离失败只打日志，绝不因此回写任何数据。
  Future<void> _quarantineCorruptFile(File file, Object error) async {
    try {
      if (!await file.exists()) return;
      final quarantinedPath =
          '${file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}';
      await file.rename(quarantinedPath);
      debugPrint('PlaylistManager: 损坏文件已隔离保留: $quarantinedPath (原错误: $error)');
    } catch (e) {
      debugPrint('PlaylistManager: 隔离损坏文件失败 ${file.path}: $e (原错误: $error)');
    }
  }

  Future<String> _getLocalPath() async {
    // 文档目录
    final appDocDir = await getApplicationDocumentsDirectory();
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

  /// 元数据文件不存在时，判断是否真的首次运行：
  /// 若 playlist_songs 下还有歌曲文件、或目录里留有隔离的损坏文件，
  /// 说明元数据是丢失/被隔离而非从未创建，此时绝不能当首次运行
  /// 创建默认歌单并保存（save 的清理逻辑会删掉全部歌曲文件）。
  Future<bool> _hasOrphanedPlaylistData() async {
    try {
      final path = await _getLocalPath();
      final baseDir = Directory(path);
      if (await baseDir.exists()) {
        await for (final entity in baseDir.list()) {
          if (entity is File && entity.path.contains('.corrupt-')) {
            return true;
          }
        }
      }
      final songsDir = Directory('$path/$_songsSubdirectory');
      if (await songsDir.exists()) {
        await for (final entity in songsDir.list()) {
          if (entity is File &&
              (entity.path.endsWith('.json') ||
                  entity.path.contains('.corrupt-'))) {
            return true;
          }
        }
      }
    } catch (e) {
      // 查不清就按「有遗留数据」处理，宁可只读降级也不能误删
      debugPrint('PlaylistManager: 检查遗留歌单数据失败: $e');
      return true;
    }
    return false;
  }

  Future<List<Playlist>> loadPlaylists() async {
    final List<Playlist> loadedPlaylists = [];
    File? metadataFile;
    try {
      metadataFile = await _getMetadataFile();
      if (!await metadataFile.exists()) {
        if (await _hasOrphanedPlaylistData()) {
          // 元数据丢失但歌曲文件还在：只读降级，绝不回写删除
          _playlistsLoadFailed = true;
          debugPrint(
            'PlaylistManager: 元数据文件缺失但存在遗留歌单数据，'
            '只读降级，不创建默认歌单、不回写',
          );
          return [];
        }
        // 真正首次运行：创建默认歌单并保存
        _playlistsLoadFailed = false;
        final List<Playlist> defaultPlaylists = [
          Playlist(name: '收藏', isDefault: true),
        ];
        // 调用 savePlaylists 会同时保存元数据和歌曲文件
        await savePlaylists(defaultPlaylists);
        return defaultPlaylists;
      }

      final contents = await metadataFile.readAsString();
      final decoded = jsonDecode(contents);
      if (decoded is! List) {
        throw const FormatException('playlists_metadata.json 不是 JSON 数组');
      }

      var skippedEntries = 0;
      for (final json in decoded) {
        final Playlist playlist;
        try {
          playlist = Playlist.fromJson(json as Map<String, dynamic>);
        } catch (e) {
          // 单条元数据损坏：跳过该条、保留其余歌单；
          // 同时禁止回写，否则 save 的清理会删掉被跳过歌单的歌曲文件
          skippedEntries++;
          debugPrint('PlaylistManager: 跳过损坏的歌单元数据条目: $e');
          continue;
        }
        File? songFile;
        try {
          songFile = await _getSongFile(playlist.id);
          if (await songFile.exists()) {
            final songContents = await songFile.readAsString();
            final decodedSongs = jsonDecode(songContents);
            if (decodedSongs is! List) {
              throw FormatException('${playlist.id}.json 不是 JSON 数组');
            }
            // 将 JSON 数组反序列化为 List<String>
            playlist.songFilePaths = decodedSongs
                .map((e) => e.toString())
                .toList();
            _corruptSongPlaylistIds.remove(playlist.id);
          } else {
            // 如果歌曲文件不存在，则将歌曲列表初始化为空
            playlist.songFilePaths = [];
          }
        } catch (e) {
          // 单个歌单歌曲文件损坏：隔离保留原文件，内存中置空，
          // 并标记该歌单，保存时不把空列表写回覆盖
          playlist.songFilePaths = [];
          _corruptSongPlaylistIds.add(playlist.id);
          debugPrint('PlaylistManager: 歌单 ${playlist.id} 歌曲文件损坏: $e');
          if (songFile != null) {
            await _quarantineCorruptFile(songFile, e);
          }
        }
        loadedPlaylists.add(playlist);
      }
      _playlistsLoadFailed = skippedEntries > 0;
      return loadedPlaylists;
    } catch (e) {
      // 加载失败：只读降级，绝不构造默认歌单回写
      // （旧逻辑在此 save 默认歌单，会删掉全部歌单的歌曲文件）。
      // 损坏的元数据文件改名隔离保留，等待人工恢复。
      _playlistsLoadFailed = true;
      debugPrint('PlaylistManager: 加载歌单失败，只读降级不回写: $e');
      if (metadataFile != null) {
        await _quarantineCorruptFile(metadataFile, e);
      }
      return [];
    }
  }

  Future<void> savePlaylists(List<Playlist> playlists) async {
    if (_playlistsLoadFailed) {
      // 加载失败后的只读降级：拒绝回写，防止残缺/默认列表
      // 覆盖元数据并触发下方清理删掉全部歌曲文件
      debugPrint('PlaylistManager: 歌单处于只读降级状态，拒绝保存以保护现有数据');
      return;
    }
    try {
      // 先保存每个歌单的歌曲路径文件，全部成功后再写元数据：
      // 中途失败时元数据仍是旧版本，不会出现元数据指向缺失歌曲文件的状态
      final existingSongFileIds = <String>{}; // 用于追踪当前存在的歌单ID
      for (final playlist in playlists) {
        existingSongFileIds.add(playlist.id);
        if (_corruptSongPlaylistIds.contains(playlist.id) &&
            playlist.songFilePaths.isEmpty) {
          // 该歌单歌曲文件曾损坏并已隔离保留：不把空列表写回，
          // 避免掩盖损坏事实；用户重新加歌后列表非空，恢复写入
          continue;
        }
        final songFile = await _getSongFile(playlist.id);
        await _writeAtomically(
          songFile,
          jsonEncode(playlist.songFilePaths),
        ); // 将歌曲路径列表保存到文件
        _corruptSongPlaylistIds.remove(playlist.id);
      }

      // 保存歌单元数据
      final metadataFile = await _getMetadataFile();
      final List<Map<String, dynamic>> metadataJsonList = playlists
          .map((playlist) => playlist.toJson()) // 调用 toJson 只包含 ID
          .toList();
      await _writeAtomically(metadataFile, jsonEncode(metadataJsonList));

      // 清理已删除歌单的歌曲路径文件
      // （只删 <id>.json；.corrupt-<时间戳> 隔离文件与 .tmp 临时文件不匹配，不会被删）
      final path = await _getLocalPath();
      final songsDir = Directory('$path/$_songsSubdirectory');
      if (await songsDir.exists()) {
        await for (final entity in songsDir.list()) {
          // 遍历目录中的所有文件
          if (entity is File && entity.path.endsWith('.json')) {
            // 提取文件名为歌单 ID
            final id = p.basenameWithoutExtension(entity.path);
            // 如果这个 ID 不在当前歌单列表中，则删除对应的歌曲文件
            if (!existingSongFileIds.contains(id)) {
              await entity.delete();
            }
          }
        }
      }
    } catch (e) {
      debugPrint('PlaylistManager: 保存歌单失败: $e');
    }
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
      debugPrint('PlaylistManager: 加载全部歌曲顺序失败: $e');
    }
    return []; // 如果文件不存在或出错，返回空列表
  }

  // 保存“全部歌曲”的顺序
  Future<void> saveAllSongsOrder(List<String> songFilePaths) async {
    try {
      final file = await _getAllSongsOrderFile();
      await _writeAtomically(file, jsonEncode(songFilePaths));
    } catch (e) {
      debugPrint('PlaylistManager: 保存全部歌曲顺序失败: $e');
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
      debugPrint('PlaylistManager: 加载歌手排序失败: $e');
    }
    return {};
  }

  // 保存歌手的排序配置
  Future<void> saveArtistSortOrders(Map<String, List<String>> orders) async {
    try {
      final file = await _getArtistSortOrderFile();
      await _writeAtomically(file, jsonEncode(orders));
    } catch (e) {
      debugPrint('PlaylistManager: 保存歌手排序失败: $e');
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
      debugPrint('PlaylistManager: 加载专辑排序失败: $e');
    }
    return {};
  }

  // 保存专辑的排序配置
  Future<void> saveAlbumSortOrders(Map<String, List<String>> orders) async {
    try {
      final file = await _getAlbumSortOrderFile();
      await _writeAtomically(file, jsonEncode(orders));
    } catch (e) {
      debugPrint('PlaylistManager: 保存专辑排序失败: $e');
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
      await _writeAtomically(file, jsonEncode(state.toJson()));
    } catch (e) {
      debugPrint('PlaylistManager: 保存播放状态失败: $e');
    }
  }

  // 加载播放状态
  Future<PlaybackState?> loadPlaybackState() async {
    try {
      final file = await _getPlaybackStateFile();
      if (await file.exists()) {
        final contents = await file.readAsString();
        final json = jsonDecode(contents) as Map<String, dynamic>;
        return PlaybackState.fromJson(json);
      }
    } catch (e) {
      debugPrint('PlaylistManager: 加载播放状态失败: $e');
    }
    return null;
  }

  // 清除播放状态
  Future<void> clearPlaybackState() async {
    try {
      final file = await _getPlaybackStateFile();
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      debugPrint('PlaylistManager: 清除播放状态失败: $e');
    }
  }

  // 保存播放队列
  Future<void> savePlaybackQueue(List<String> queue) async {
    try {
      final file = await _getPlaybackQueueFile();
      await _writeAtomically(file, jsonEncode(queue));
    } catch (e) {
      debugPrint('PlaylistManager: 保存播放队列失败: $e');
    }
  }

  // 加载播放队列
  Future<List<String>?> loadPlaybackQueue() async {
    try {
      final file = await _getPlaybackQueueFile();
      if (await file.exists()) {
        final contents = await file.readAsString();
        return (jsonDecode(contents) as List<dynamic>).cast<String>();
      }
    } catch (e) {
      debugPrint('PlaylistManager: 加载播放队列失败: $e');
    }
    return null;
  }

  // 清除播放队列
  Future<void> clearPlaybackQueue() async {
    try {
      final file = await _getPlaybackQueueFile();
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      debugPrint('PlaylistManager: 清除播放队列失败: $e');
    }
  }
}
