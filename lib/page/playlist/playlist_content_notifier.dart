import 'dart:io';
import 'dart:typed_data';
import 'dart:math';
import 'dart:async';
import 'dart:convert';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' hide Playlist;
import '../../services/audio/audio_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:colorgram/colorgram.dart';
import 'package:pinyin/pinyin.dart';

import 'playlist_models.dart';
import 'playlist_manager.dart';
import 'song_cover_store.dart';
import 'playback_queue_logic.dart';
import 'network_favorite_sync.dart';
import '../../utils/latest_operation.dart';

import '../setting/settings_provider.dart';
import '../../theme/theme_provider.dart';
import '../statistics_page/playback_tracker.dart';
import '../../src/rust/api/audio_info.dart';
import '../../services/global_hotkey_manager.dart';
import '../../services/search_service.dart';
import '../../services/search_index_store.dart';
import '../../services/notification_service.dart';
import '../../services/android_content_resolver.dart';
import '../../services/network/remote_media_registry.dart';
import '../../utils/search_debouncer.dart';
import '../../utils/artist_separator_logic.dart';
import '../../lyrics/lyric_source.dart';
import '../../lyrics/lyrics_handler.dart';

enum SortCriterion { title, artist, dateModified, file, random, trackNumber }

enum PlayMode { sequence, shuffle, repeatOne }

enum DetailViewContext { playlist, allSongs, artist, album }

class ReplayGainWriteSummary {
  final int total;
  final int success;
  final int failed;

  const ReplayGainWriteSummary({
    required this.total,
    required this.success,
    required this.failed,
  });
}

class _ReplayGainScanResult {
  final double integratedLufs;
  final double peak;

  const _ReplayGainScanResult({
    required this.integratedLufs,
    required this.peak,
  });
}

class EqualizerPreset {
  final String name;
  final List<double> gains;

  const EqualizerPreset(this.name, this.gains);
}

class PlaylistContentNotifier extends ChangeNotifier {
  // --- 播放列表相关 ---
  final PlaylistManager _playlistManager;
  final SettingsProvider _settingsProvider;
  final ThemeProvider _themeProvider;
  final NotificationService _notificationService;
  final Future<Color?> Function(Uint8List) _extractArtworkColor;
  bool _runtimeInitialized = false;
  int _dynamicColorRevision = 0;
  late bool _dynamicColorEnabled;

  bool _allSongsLoaded = false; // 表示全部歌曲是否已加载完成
  bool get allSongsLoaded => _allSongsLoaded;

  List<Playlist> _playlists = []; // 所有歌单列表
  List<Playlist> get playlists => _playlists;
  int _selectedIndex = -1; // 当前选中的歌单索引
  int get selectedIndex => _selectedIndex;
  Playlist? _playingPlaylist; // 当前正在播放的歌单
  Playlist? get playingPlaylist => _playingPlaylist;
  int _playingSongIndex = -1; // 当前播放的歌曲在歌单路径列表中的索引

  final Playlist _allSongsVirtualPlaylist = Playlist(
    // 实际存储的“全部歌曲”歌单
    id: 'all-songs-virtual-id',
    name: '全部歌曲',
  );
  Playlist get allSongsVirtualPlaylist => _allSongsVirtualPlaylist;

  List<Song> _allSongs = []; // 所有不重复歌曲的集合
  List<Song> get allSongs => _allSongs;

  // --- 元数据缓存 ---
  final Map<String, SongMetadataCacheEntry> _songMetadataCache = {};
  Timer? _metadataCacheSaveTimer;

  // --- 封面加载队列 ---
  final Set<String> _visibleCoverPaths = {};
  final Set<String> _pendingCoverRequests = {};

  final LinkedHashSet<String> _coverQueue = LinkedHashSet<String>();
  bool _coverWorkerRunning = false;

  // --- 封面内存缓存 ---
  //
  // 封面与 Song 解耦，单独存放（见 song_cover_store.dart）
  final SongCoverStore _coverStore = SongCoverStore();
  SongCoverStore get coverStore => _coverStore;

  // 已经确认过没有内嵌封面的路径
  final Set<String> _coverlessPaths = {};

  final Set<String> _evictableCoverPaths = {};
  bool _coverEvictionScheduled = false;
  static const int _maxCoverCacheSize = 300;

  // --- 播放器相关 ---
  final AudioService _audioService;
  late final Future<Song> Function(String) _prepareSongForPlayback;
  final LatestOperation _playbackOperation = LatestOperation();
  final PlaybackIntent _playbackIntent = PlaybackIntent();
  // A selection supersedes old events immediately, before mpv opens the file.
  int? _openedRequest;
  bool get _hasOpenedMedia =>
      !_disposed && _openedRequest == _playbackOperation.revision;
  int _playlistLoadRevision = 0;
  bool _disposed = false;
  bool _playbackPreparing = false;
  Player get mediaPlayer => _audioService.player;

  StreamSubscription<bool>? _exclusiveModeSubscription; // 用于管理独占模式的流订阅
  StreamSubscription? _loudnessSubscription; // 用于管理音量响度平衡的流订阅

  bool _isPlaying = false; // 播放器状态
  bool get isPlaying => _isPlaying;

  int _currentSongIndex = -1; // 当前播放歌曲的索引（在当前歌单中）
  Song? _currentSong; // 当前播放的歌曲
  Song? get currentSong => _currentSong;

  Song? _viewingSong; // 当前在详情页查看的歌曲
  Song? get viewingSong => _viewingSong ?? _currentSong;

  bool _stopAfterQueue = false; // 播完当前队列后是否暂停

  bool get stopAfterQueue => _stopAfterQueue;

  PlayMode _playMode = PlayMode.sequence; // 播放模式：顺序、随机、单曲循环
  static const _playModeKey = 'play_mode'; // 存储播放模式的 key
  PlayMode get playMode => _playMode;

  List<int> _shuffledIndices = []; // 用于随机播放时的索引列表
  final Random _random = Random(); // 用于打乱索引

  // --- 播放进度相关 ---
  Duration _currentPosition = Duration.zero; // 当前播放进度
  Duration _totalDuration = Duration.zero; // 当前歌曲总时长

  Duration get currentPosition => _currentPosition;
  Duration get totalDuration => _totalDuration;

  // --- 音调与倍速 ---
  static const double defaultPitch = 1.0;
  static const double defaultPlaybackRate = 1.0;

  double _currentPitch = defaultPitch; // 音调大小
  double _currentPlaybackRate = defaultPlaybackRate; // 播放速度
  Timer? _equalizerApplyTimer;
  Timer? _audioControlSaveTimer;
  static const List<int> equalizerFrequencies = [
    31,
    62,
    125,
    250,
    500,
    1000,
    2000,
    4000,
    8000,
    16000,
  ];
  static const List<EqualizerPreset> equalizerPresets = [
    EqualizerPreset('自定义', [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    EqualizerPreset('默认', [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    EqualizerPreset('流行乐', [1, 2, 3, 2, 0, -1, 0, 2, 3, 2]),
    EqualizerPreset('摇滚乐', [4, 3, 2, 0, -1, -1, 1, 3, 4, 3]),
    EqualizerPreset('古典', [2, 2, 1, 0, 0, 0, -1, 1, 2, 3]),
    EqualizerPreset('爵士', [3, 2, 1, 1, -1, -1, 0, 1, 2, 2]),
    EqualizerPreset('人声', [-2, -1, 0, 1, 3, 4, 3, 1, 0, -1]),
    EqualizerPreset('高音增强', [-3, -2, -2, -1, 0, 1, 3, 5, 6, 6]),
    EqualizerPreset('低音增强', [6, 5, 4, 3, 1, 0, -1, -2, -3, -3]),
    EqualizerPreset('电子乐', [5, 4, 2, 0, -2, 1, 2, 4, 5, 4]),
  ];
  List<double> _equalizerGains = List<double>.filled(
    equalizerFrequencies.length,
    0.0,
  );
  String _equalizerPresetName = '默认';

  static const _pitchKey = 'player_pitch';
  static const _playbackRateKey = 'player_playback_rate';
  static const _equalizerGainsKey = 'player_equalizer_gains';
  static const _equalizerPresetKey = 'player_equalizer_preset';
  static const _enabledEffectsKey = 'player_enabled_effects';
  static const _arnndnModelPathKey = 'player_arnndn_model_path';

  // --- 音效开关 ---
  final Set<String> _enabledEffects = {};
  String? _arnndnModelPath;

  bool isEffectEnabled(String id) => _enabledEffects.contains(id);
  String? get arnndnModelPath => _arnndnModelPath;

  double get currentPitch => _currentPitch;
  double get currentPlaybackRate => _currentPlaybackRate;
  List<double> get equalizerGains => List.unmodifiable(_equalizerGains);
  String get equalizerPresetName => _equalizerPresetName;

  // --- 音量控制 ---
  double _volume = 100.0; // 当前音量
  double _lastVolumeBeforeMute = 100.0; // 静音前的音量

  static const _volumeKey = 'player_volume';
  static const _lastVolumeBeforeMuteKey = 'player_last_volume';

  double get volume => _volume;
  double get lastVolumeBeforeMute => _lastVolumeBeforeMute;

  // --- 歌词相关 --
  late final LyricsHandler _lyricsHandler;

  /// 播放页「歌词选择」：本次临时切换歌词来源并立即生效，不改任何持久化设置。
  Future<void> selectLyricSource(
    LyricSource source, {
    bool refreshOnline = false,
  }) => _lyricsHandler.selectLyricSource(source, refreshOnline: refreshOnline);

  List<LyricLine> get currentLyrics => _lyricsHandler.currentLyrics;
  int get currentLyricLineIndex => _lyricsHandler.currentLyricLineIndex;
  Stream<int> get lyricLineIndexStream => _lyricsHandler.lyricLineIndexStream;

  // 点击歌词跳转到指定行
  Future<void> seekToLyricLine(int index) async {
    final List<LyricLine> lyrics = _lyricsHandler.currentLyrics;
    if (index < 0 || index >= lyrics.length) return;

    final Duration target = lyrics[index].timestamp;
    _lyricsHandler.lockCurrentLyricLine(index);
    await _audioService.seek(
      target + const Duration(milliseconds: 20),
    ); // 给一点提前量
  }

  // --- 搜索相关 ---
  String _searchKeyword = ''; // 当前搜索关键词
  bool _isSearching = false; // 是否正在搜索（用于切换UI）
  List<Song> _filteredSongs = []; // 搜索结果列表

  // --- 搜索优化 ---
  final SearchService _searchService = SearchService();
  final SearchIndexStore _searchIndexStore = SearchIndexStore();
  final SearchDebouncer _searchDebouncer = SearchDebouncer();
  List<SongSearchIndex> _allSongSearchIndices = [];
  Map<String, PersistedIndexEntry> _persistedEntries = {};

  bool _disableHotKeys = false; // 是否禁用快捷键

  String get searchKeyword => _searchKeyword;
  bool get isSearching => _isSearching;
  List<Song> get filteredSongs => _filteredSongs;

  bool get disableHotKeys => _disableHotKeys;

  // --- 日志相关 ---
  File? _logFile;
  File? get logFile => _logFile;

  // --- 独占模式相关 ---
  bool _isExclusiveModeEnabled = false;

  bool get isExclusiveModeEnabled => _isExclusiveModeEnabled;

  // --- 多选相关 ---
  bool _isMultiSelectMode = false; // 是否处于多选模式
  final Set<String> _selectedSongPaths = <String>{}; // 选中的歌曲路径集合
  bool _isWritingReplayGain = false;
  int _replayGainTotal = 0;
  int _replayGainCurrent = 0;
  String _replayGainCurrentTitle = '';
  final List<String> _replayGainFailures = [];

  bool get isMultiSelectMode => _isMultiSelectMode;
  Set<String> get selectedSongPaths => _selectedSongPaths;
  bool get isWritingReplayGain => _isWritingReplayGain;
  int get replayGainTotal => _replayGainTotal;
  int get replayGainCurrent => _replayGainCurrent;
  String get replayGainCurrentTitle => _replayGainCurrentTitle;
  List<String> get replayGainFailures => _replayGainFailures;
  List<Song> get selectedSongs => _currentPlaylistSongs
      .where((song) => _selectedSongPaths.contains(song.filePath))
      .toList();

  // --- 当前歌单的歌曲 ---
  List<Song> _currentPlaylistSongs = []; // 当前选中歌单下的所有歌曲
  bool _isLoadingSongs = false; // 是否正在加载歌曲

  List<Song> get currentPlaylistSongs => _currentPlaylistSongs;
  bool get isLoadingSongs => _isLoadingSongs;

  // 支持的音频文件扩展名
  final List<String> _supportedAudioExtensions = [
    '.mp3',
    '.flac',
    '.wav',
    '.aac',
    '.m4a',
    '.ogg',
    '.wma',
    '.ape',
    '.alac',
    '.opus',
  ];

  // --- SMTC ---

  // --- 音频设备相关 ---
  List<Device> _availableDevices = [];
  Device? _selectedDevice;
  bool _hasAttemptedRestore = false; // 防止每次设备列表变动都重复执行恢复逻辑

  List<Device> get availableDevices => _availableDevices;
  Device? get selectedDevice => _selectedDevice;

  // --- 视图上下文管理 ---
  DetailViewContext _currentDetailViewContext = DetailViewContext.playlist;
  String _activeDetailTitle = ''; // 当前详情页的标题
  List<Song> _activeSongList = []; // 当前详情页显示的歌曲列表
  int _activeSongSortRevision = 0;

  DetailViewContext get currentDetailViewContext => _currentDetailViewContext;
  String get activeDetailTitle => _activeDetailTitle;
  List<Song> get activeSongList => _activeSongList;

  // --- 专辑/歌手筛选状态（保存在 Notifier 中）---
  bool _hideSingleSongAlbums = false;
  bool _hideSingleSongArtists = false;
  bool get hideSingleSongAlbums => _hideSingleSongAlbums;
  bool get hideSingleSongArtists => _hideSingleSongArtists;

  void toggleHideSingleSongAlbums() {
    _hideSingleSongAlbums = !_hideSingleSongAlbums;
    notifyListeners();
  }

  void toggleHideSingleSongArtists() {
    _hideSingleSongArtists = !_hideSingleSongArtists;
    notifyListeners();
  }

  // --- 存储从JSON加载的排序信息 ---
  Map<String, List<String>> _artistSortOrders = {};
  Map<String, List<String>> _albumSortOrders = {};

  // 播放队列相关
  List<Song>? _currentPlayingQueue; // 独立的播放队列，基于当前播放列表
  List<String>? _currentPlayingQueueFilePaths; // 对应的文件路径列表
  int _currentQueueIndex = -1; // 当前播放的歌曲在队列中的索引
  bool _isUsingQueue = false; // 标记是否使用独立队列

  List<Song> get playingQueue => _currentPlayingQueue ?? [];
  List<String> get playingQueueFilePaths => _currentPlayingQueueFilePaths ?? [];
  int get currentQueueIndex => _currentQueueIndex;
  bool get isUsingQueue => _isUsingQueue;

  // --- 无缝播放相关 ---
  bool _gaplessEnabled = false; // 是否启用无缝播放
  String? _preloadedPath;
  int? _gaplessRequest;
  bool get _isGaplessTransitioning =>
      _gaplessRequest == _playbackOperation.revision;

  DateTime? _lastDeviceErrorLogged;
  // 限制日志写入间隔
  static const Duration _audioDeviceErrorInterval = Duration(seconds: 5);

  PlaylistContentNotifier(
    this._settingsProvider,
    this._themeProvider,
    this._notificationService,
  ) : _playlistManager = PlaylistManager(),
      _audioService = AudioService(),
      _extractArtworkColor = _defaultExtractArtworkColor {
    _prepareSongForPlayback = _loadSongForPlayback;
    _initializeThemeAndLyrics();
    _runtimeInitialized = true;
    _setupMediaPlayerListeners(); // 设置 media-kit 的监听器
    _initLogFile();
    _loadAllData(); // 使用一个统一的方法来加载所有数据
    _loadDevices(); // 加载音频设备

    // 初始化全局快捷键 (等待 SettingsProvider 异步加载完成后再执行，避免初始读取为 null)
    _settingsProvider.initializationFuture.then((_) {
      if (!_disposed) GlobalHotkeyManager().init(this, _settingsProvider);
    });
  }

  /// Exercises the real theme request/commit path without starting native audio.
  @visibleForTesting
  PlaylistContentNotifier.forThemeTesting(
    this._settingsProvider,
    this._themeProvider,
    this._notificationService, {
    required AudioService audioService,
    required Future<Color?> Function(Uint8List) extractArtworkColor,
    Map<String, List<String>> artistSortOrders = const {},
    Map<String, List<String>> albumSortOrders = const {},
    Playlist? playingPlaylist,
    int playingSongIndex = -1,
    PlaylistManager? playlistManager,
    Future<Song> Function(String)? prepare,
    LyricsHandler? lyrics,
    bool listenToPlayer = false,
  }) : _playlistManager = playlistManager ?? PlaylistManager(),
       _audioService = audioService,
       _extractArtworkColor = extractArtworkColor {
    _artistSortOrders = artistSortOrders.map(
      (key, value) => MapEntry(key, List<String>.from(value)),
    );
    _albumSortOrders = albumSortOrders.map(
      (key, value) => MapEntry(key, List<String>.from(value)),
    );
    _playingPlaylist = playingPlaylist;
    _playingSongIndex = playingSongIndex;
    final songs = playingPlaylist?.songs;
    if (songs != null &&
        playingSongIndex >= 0 &&
        playingSongIndex < songs.length) {
      _currentSong = songs[playingSongIndex];
      _openedRequest = _playbackOperation.revision;
    }
    _prepareSongForPlayback = prepare ?? _loadSongForPlayback;
    _initializeThemeAndLyrics(lyrics);
    if (listenToPlayer) _listenForPlaybackChanges();
  }

  void _initializeThemeAndLyrics([LyricsHandler? lyrics]) {
    _dynamicColorEnabled = _settingsProvider.useDynamicColor;
    _settingsProvider.addListener(_onDynamicColorSettingChanged);
    _lyricsHandler =
        lyrics ??
        LyricsHandler(
          settingsProvider: _settingsProvider,
          notificationService: _notificationService,
          notifyListeners: notifyListeners,
          getCurrentSong: () => _currentSong,
        );
  }

  void _onDynamicColorSettingChanged() {
    final enabled = _settingsProvider.useDynamicColor;
    if (_dynamicColorEnabled == enabled) return;
    _dynamicColorEnabled = enabled;
    _dynamicColorRevision++;
  }

  Future<void> _initLogFile() async {
    try {
      final appDocDir = await getApplicationDocumentsDirectory();
      final logDir = Directory(p.join(appDocDir.path, 'myune_music', 'logs'));
      if (!await logDir.exists()) {
        await logDir.create(recursive: true);
      }
      _logFile = File(p.join(logDir.path, 'errors.log'));
    } catch (e) {
      // 如果无法创建日志文件，继续运行但不记录日志
    }
  }

  Future<void> _writeErrorToLog(String message, Object error) async {
    if (_logFile == null) return;

    final errorString = error.toString();
    if (errorString.contains('Could not open/initialize audio device')) {
      // 检查上次记录该错误的时间
      final now = DateTime.now();
      if (_lastDeviceErrorLogged != null) {
        final timeSinceLastLog = now.difference(_lastDeviceErrorLogged!);
        if (timeSinceLastLog < _audioDeviceErrorInterval) {
          // 距离上次记录少于5秒不记录
          return;
        }
      }
      // 更新最后记录时间
      _lastDeviceErrorLogged = now;
    }

    try {
      final timestamp = DateTime.now().toString();
      final errorInfo = '[$timestamp] $message\nError details: $error\n\n';
      await _logFile!.writeAsString(errorInfo, mode: FileMode.writeOnlyAppend);
    } catch (e) {
      //
    }
  }

  Future<void> _loadAllData() async {
    // 先加载歌手和专辑排序，避免初始化过程中被覆盖
    _artistSortOrders = await _playlistManager.loadArtistSortOrders();
    _albumSortOrders = await _playlistManager.loadAlbumSortOrders();
    await _loadSongMetadataCache();

    // 加载现有的播放列表
    await _loadPlaylists();
    // 加载播放模式
    await loadPlayMode();
    // 加载音量设置
    await _loadVolumeSetting();
    // 加载音高、倍速和均衡器设置
    await _loadAudioControlSettings();
    // 初始化响度平衡流订阅
    _updateLoudnessSubscription();
    // 恢复播放状态
    await _restorePlaybackState();
    // 恢复无缝播放设置
    updateGaplessMode(_settingsProvider.enableGaplessPlayback);
  }

  // 获取规范化的路径
  String _normalizePath(String path) {
    // content:// URI 是稳定 ID，不能交给 path 包规范化。
    if (AndroidContentResolver.isContentUri(path)) return path;
    // 网络媒体的 filePath 是本机流代理 URL 或 `nas:` 裸标识，不是本地路径。
    // path.normalize 会折叠 `http://` 里的连续斜杠、破坏 URL；破坏后封面
    // 工作线程无法再识别它是网络媒体，会误走本地文件读取而永远拿不到封面。
    // 与 Song 的缓存 key 语义保持一致：网络地址本身就是唯一标识，原样返回。
    // （反哺自 XYkadicloud/myune_music v0.9.5-network.1 的同名修复）
    if (RemoteMediaRegistry.isNetwork(path) || path.contains('://')) {
      return path;
    }
    return p.normalize(path);
  }

  String _pathKey(String path) {
    final normalized = _normalizePath(path);
    return Platform.isWindows && canCheckAsLocalFile(path)
        ? normalized.toLowerCase()
        : normalized;
  }

  String _songDisplayName(String path) {
    if (!AndroidContentResolver.isContentUri(path)) {
      return p.basenameWithoutExtension(path);
    }
    final display = AndroidContentResolver.displayName(path, null);
    return p.basenameWithoutExtension(display);
  }

  Future<String> _readableAudioPath(String path) async {
    if (!AndroidContentResolver.isContentUri(path)) {
      return Uri.file(path).toFilePath(windows: Platform.isWindows);
    }
    return AndroidContentResolver.cachePathForRead(path);
  }

  // 加载歌曲元数据缓存
  Future<void> _loadSongMetadataCache() async {
    try {
      final cacheFile = await _playlistManager.getSongMetadataCacheFile();
      if (!await cacheFile.exists()) {
        return;
      }

      final contents = await cacheFile.readAsString();
      final decoded = jsonDecode(contents);

      if (decoded is Map<String, dynamic>) {
        _songMetadataCache.clear();
        decoded.forEach((key, value) {
          if (value is Map<String, dynamic>) {
            // 统一路径格式以保证缓存命中一致
            _songMetadataCache[_normalizePath(key)] =
                SongMetadataCacheEntry.fromJson(value);
          }
        });
      }
    } catch (e) {
      _songMetadataCache.clear();
    }
  }

  void _scheduleMetadataCacheSave() {
    _metadataCacheSaveTimer?.cancel();
    // 延迟保存降低IO压力，同时不影响用户感知
    _metadataCacheSaveTimer = Timer(const Duration(milliseconds: 400), () {
      _saveSongMetadataCache();
    });
  }

  // 保存歌曲元数据缓存
  Future<void> _saveSongMetadataCache() async {
    try {
      final cacheFile = await _playlistManager.getSongMetadataCacheFile();
      final data = <String, dynamic>{};
      _songMetadataCache.forEach((key, entry) {
        data[key] = entry.toJson();
      });
      await cacheFile.writeAsString(jsonEncode(data));
    } catch (e) {
      //
    }
  }

  // 清理不需要的元数据缓存
  void _pruneMetadataCache(Set<String> validPaths) {
    final normalizedValidPaths = validPaths.map(_normalizePath).toSet();
    final removedKeys = _songMetadataCache.keys
        .where((key) => !normalizedValidPaths.contains(key))
        .toList();
    if (removedKeys.isEmpty) {
      return;
    }
    for (final key in removedKeys) {
      _songMetadataCache.remove(key);
    }
    _scheduleMetadataCacheSave();
  }

  double _sanitizeVolume(double? value, double fallback) {
    if (value == null || value.isNaN || value.isInfinite) {
      return fallback;
    }
    final clamped = value.clamp(0.0, 100.0);
    return clamped.toDouble();
  }

  Future<void> _loadVolumeSetting() async {
    final prefs = await SharedPreferences.getInstance();
    _volume = _sanitizeVolume(prefs.getDouble(_volumeKey), 100.0);

    final defaultLastVolume = _volume < 1.0 ? 100.0 : _volume;
    final storedLastVolume = _sanitizeVolume(
      prefs.getDouble(_lastVolumeBeforeMuteKey),
      defaultLastVolume,
    );
    _lastVolumeBeforeMute = storedLastVolume < 1.0
        ? defaultLastVolume
        : storedLastVolume;

    await _audioService.player.setVolume(_volume);
  }

  Future<void> setVolume(double newVolume) async {
    _volume = _sanitizeVolume(newVolume, 0.0);
    if (_volume > 1.0) _lastVolumeBeforeMute = _volume;

    await _audioService.player.setVolume(_volume);

    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_volumeKey, _volume);
    await prefs.setDouble(_lastVolumeBeforeMuteKey, _lastVolumeBeforeMute);

    notifyListeners();
  }

  void toggleMute() {
    final isMuted = _volume < 1.0;
    final newVolume = isMuted ? _lastVolumeBeforeMute : 0.0;
    setVolume(newVolume);
  }

  double _sanitizePitch(double? value) {
    if (value == null || value.isNaN || value.isInfinite) {
      return defaultPitch;
    }
    return value.clamp(0.5, 1.5).toDouble();
  }

  double _sanitizePlaybackRate(double? value) {
    if (value == null || value.isNaN || value.isInfinite) {
      return defaultPlaybackRate;
    }
    return value.clamp(0.5, 2.0).toDouble();
  }

  double _sanitizeEqualizerGain(double value) {
    if (value.isNaN || value.isInfinite) {
      return 0.0;
    }
    return value.clamp(-12.0, 12.0).toDouble();
  }

  Future<void> _loadAudioControlSettings() async {
    final prefs = await SharedPreferences.getInstance();
    _currentPitch = _sanitizePitch(prefs.getDouble(_pitchKey));
    _currentPlaybackRate = _sanitizePlaybackRate(
      prefs.getDouble(_playbackRateKey),
    );
    _equalizerPresetName = prefs.getString(_equalizerPresetKey) ?? '默认';

    final gainsJson = prefs.getString(_equalizerGainsKey);
    if (gainsJson != null) {
      try {
        final decoded = jsonDecode(gainsJson);
        if (decoded is List && decoded.length == equalizerFrequencies.length) {
          _equalizerGains = decoded
              .map(
                (value) => value is num
                    ? _sanitizeEqualizerGain(value.toDouble())
                    : 0.0,
              )
              .toList();
        }
      } catch (_) {
        _equalizerGains = List<double>.filled(equalizerFrequencies.length, 0.0);
        _equalizerPresetName = '默认';
      }
    } else {
      final preset = equalizerPresets.firstWhere(
        (preset) => preset.name == _equalizerPresetName,
        orElse: () => equalizerPresets[1],
      );
      _equalizerGains = List<double>.from(preset.gains);
    }

    await _audioService.player.setPitch(_currentPitch);
    await _audioService.player.setRate(_currentPlaybackRate);
    await _applyEqualizer();

    // 加载音效开关状态
    final effectsJson = prefs.getString(_enabledEffectsKey);
    if (effectsJson != null) {
      try {
        final decoded = jsonDecode(effectsJson);
        if (decoded is List) {
          _enabledEffects.addAll(decoded.cast<String>());
        }
      } catch (_) {}
    }
    _arnndnModelPath = prefs.getString(_arnndnModelPathKey);
    // 恢复所有已启用的音效
    for (final id in _enabledEffects.toList()) {
      await _applyEffect(id, true);
    }
  }

  Future<void> _saveAudioControlSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_pitchKey, _currentPitch);
    await prefs.setDouble(_playbackRateKey, _currentPlaybackRate);
    await prefs.setString(_equalizerPresetKey, _equalizerPresetName);
    await prefs.setString(_equalizerGainsKey, jsonEncode(_equalizerGains));
    await prefs.setString(
      _enabledEffectsKey,
      jsonEncode(_enabledEffects.toList()),
    );
    if (_arnndnModelPath != null) {
      await prefs.setString(_arnndnModelPathKey, _arnndnModelPath!);
    } else {
      await prefs.remove(_arnndnModelPathKey);
    }
  }

  void _scheduleAudioControlSave() {
    _audioControlSaveTimer?.cancel();
    _audioControlSaveTimer = Timer(const Duration(milliseconds: 300), () {
      _saveAudioControlSettings();
    });
  }

  Future<void> _applyEqualizer() async {
    await _audioService.applyEqualizer(
      gains: _equalizerGains,
      frequencies: equalizerFrequencies,
    );
  }

  void _updateLoudnessSubscription() {
    _loudnessSubscription?.cancel();
    _loudnessSubscription = null;

    if (_settingsProvider.enableReplayGain) {
      _audioService.player.setVolumeGain(0.0);
      _audioService.player.setReplayGain(
        const ReplayGainSettings(
          mode: ReplayGain.track,
          preamp: 0.0,
          fallback: 0.0,
          clip: false,
        ),
      );
    } else {
      _audioService.player.setReplayGain(
        const ReplayGainSettings(
          mode: ReplayGain.no,
          preamp: 0.0,
          fallback: 0.0,
          clip: false,
        ),
      );
    }

    if (_settingsProvider.enableLoudness &&
        !_settingsProvider.enableReplayGain) {
      _loudnessSubscription = _audioService.player.stream.loudness.listen((
        scan,
      ) {
        if (scan == null) {
          return;
        }

        if (scan.state == LoudnessScanState.ready && scan.integrated != null) {
          final targetGain = (-16.0 - scan.integrated!).clamp(-24.0, 24.0);

          _audioService.player.setVolumeGain(targetGain);

          // debugPrint("$targetGain dB");
        } else if (scan.state == LoudnessScanState.unavailable) {
          _audioService.player.setVolumeGain(0.0);
        }
      });
    } else {
      // 只有用户彻底关闭功能时，才重置为 0.0
      _audioService.player.setVolumeGain(0.0);
    }
  }

  void updateLoudnessSettings() {
    _updateLoudnessSubscription();
  }

  void updateReplayGainSettings() {
    _updateLoudnessSubscription();
  }

  @override
  // --- 播放器相关 ---
  void dispose() {
    _disposed = true;
    _dynamicColorRevision++;
    _settingsProvider.removeListener(_onDynamicColorSettingChanged);
    _playbackOperation.begin();
    _playlistLoadRevision++;
    PlaybackTracker().stopTracking();
    _lyricsHandler.dispose();
    _exclusiveModeSubscription?.cancel(); // 取消独占模式订阅
    _loudnessSubscription?.cancel(); // 取消响度流订阅
    if (_runtimeInitialized) {
      _safeDispose(); // 释放播放器资源
      _cleanupSmtc();
    }
    _metadataCacheSaveTimer?.cancel();
    _equalizerApplyTimer?.cancel();
    _audioControlSaveTimer?.cancel();
    _searchDebouncer.dispose();
    if (_runtimeInitialized) {
      _saveSongMetadataCache();
      _saveAudioControlSettings();
      savePlaybackState();
    }
    super.dispose();
  }

  void _safeDispose() {
    _audioService.dispose();
  }

  void _listenForPlaybackChanges() {
    _audioService.player.stream.playing.listen((playing) {
      if (!_hasOpenedMedia || playing != _audioService.player.state.playing)
        return;
      _isPlaying = playing; // 更新内部状态
      if (playing) {
        PlaybackTracker().resumeTracking();
      } else {
        PlaybackTracker().pauseTracking();
      }
      notifyListeners();
    });

    _audioService.player.stream.completed.listen((completed) async {
      if (!completed || !_hasOpenedMedia || _isGaplessTransitioning) return;
      // mpv publishes the state before the broadcast event. A delayed bool
      // has no track identifier, so check that the current file really ended.
      final state = _audioService.player.state;
      final native = state.playlist;
      if (!state.completed ||
          native.items.length != 1 ||
          _playingIdentity(native.items.single.uri) !=
              _playingIdentity(_currentSong!.filePath))
        return;
      final request = _playbackOperation.revision;
      _isPlaying = false;
      notifyListeners();
      if (_disposed ||
          !_playbackOperation.isCurrent(request) ||
          !_playbackIntent.playRequested)
        return;
      await _playNextLogic(automatic: true);
    });

    _audioService.player.stream.playlist.listen((playlist) {
      // Disabling gapless cannot undo a preload that mpv has already entered.
      // Reconcile that track even when the setting changed before this event
      // was delivered. The handler validates both native paths and the logical
      // cursor before committing anything.
      if (_hasOpenedMedia &&
          playlist.index == 1 &&
          playlist == _audioService.player.state.playlist) {
        unawaited(_handleGaplessTransition());
      }
    });
  }

  void _setupMediaPlayerListeners() {
    _listenForPlaybackChanges();
    _audioService.player.stream.position.listen((position) {
      if (!_hasOpenedMedia) return;
      _currentPosition = position; // 更新当前位置
      _lyricsHandler.updateLyricLine(position);

      // notifyListeners();
    });

    _audioService.player.stream.duration.listen((duration) {
      if (!_hasOpenedMedia) return;
      _totalDuration = duration; // 更新总时长
      // notifyListeners();
    });

    // 监听系统媒体控制的指令
    _audioService.player.stream.mediaSessionCommands.listen((command) {
      if (command is MediaSessionCommandNext) {
        playNext();
      } else if (command is MediaSessionCommandPrevious) {
        playPrevious();
      }
    });

    _audioService.player.stream.error.listen((error) {
      final errorString = error.toString();

      // windows 在使用独占模式播放有损压缩的音频格式时
      // mpv会报：MpvLogError(prefix: ao/wasapi, level: LogLevel.error, text: Error initializing device: AUDCLNT_E_BUFFER_SIZE_NOT_ALIGNED (0x88890019))
      // 但实际不影响播放 直接把它过滤掉
      // 每次用 libmpv 都会遇上神秘bug😡
      if (errorString.contains('AUDCLNT_E_BUFFER_SIZE_NOT_ALIGNED')) {
        // _writeErrorToLog("", error);
        return;
      }

      // AO 子系统报错且选中设备已从设备列表消失时，回退到自动选择
      // 处理 mpv 找不到指定设备后回退到默认设备的情况：
      // 此时 audioOutputState 仍为 active，不会触发 _loadDevices 里的 failed 监听，
      // 但 audio-device 仍指向失效设备，每次播放都会报错，需要主动切回 auto
      // 用 MpvLogError.prefix 结构化字段判断 AO 子系统，不依赖 text 字符串匹配
      if (error is MpvLogError &&
          error.prefix.startsWith('ao') &&
          !_settingsProvider.audioDeviceIsAuto) {
        final selected = _selectedDevice;
        if (selected != null && selected.name != 'auto') {
          final stillExists = _audioService.player.state.audioDevices.any(
            (d) => d.name == selected.name,
          );
          if (!stillExists) {
            useAutoDevice();
            _notificationService.info('所选音频设备已移除，已自动切换到默认设备');
            return;
          }
        }
      }

      final isIgnoredPlaybackError = error is MpvLogError
          ? (error.prefix == 'ad' ||
                error.prefix == 'ffmpeg/audio' ||
                error.prefix.startsWith('ffmpeg/audio') ||
                error.text.contains('Error decoding audio') ||
                error.text.contains('decode_frame') ||
                error.text.contains('invalid frame') ||
                error.text.contains('invalid sync'))
          : (errorString.contains('ffmpeg/audio') ||
                errorString.contains('Error decoding audio') ||
                errorString.contains('Failed to recognize file format') ||
                errorString.contains('decode_frame') ||
                errorString.contains('invalid frame') ||
                errorString.contains('invalid sync'));

      final shouldNotifyUI =
          !(_settingsProvider.ignorePlaybackErrors && isIgnoredPlaybackError);

      if (_currentSong != null) {
        final errorMessage =
            '播放 ${p.basename(_currentSong!.filePath)} 出错: $error';
        if (shouldNotifyUI) {
          _notificationService.error(errorMessage);
        }
        // 记录详细错误信息到日志文件
        _writeErrorToLog(errorMessage, error);
        debugPrint('播放${p.basename(_currentSong!.filePath)}出错: $error');
      } else {
        final errorMessage = '播放出错: $error';
        if (shouldNotifyUI) {
          _notificationService.error(errorMessage);
        }
        // 记录详细错误信息到日志文件
        _writeErrorToLog(errorMessage, error);
      }

      // 尝试播放下一首歌曲
      // playNext();
    });
  }

  Future<void> _cleanupSmtc() async {}

  // --- 歌单相关 ---

  Future<void> _loadPlaylists() async {
    final List<Playlist> loadedPlaylists = await _playlistManager
        .loadPlaylists();
    _playlists = loadedPlaylists;
    _selectedIndex = _playlists.isNotEmpty ? 0 : -1;
    // await _updateAllSongsList();
    notifyListeners();

    // 异步加载全部歌曲列表，不阻塞UI
    unawaited(_updateAllSongsList());

    if (_selectedIndex != -1) {
      _loadCurrentPlaylistSongs();
    }
  }

  String _playingIdentity(String path) => RemoteMediaRegistry.isNetwork(path)
      ? RemoteMediaRegistry.identityOf(path)
      : _pathKey(path);

  void _reconcilePlayingCursor() {
    if (_playbackPreparing ||
        _isGaplessTransitioning ||
        _isUsingQueue ||
        _currentSong == null ||
        _playingPlaylist == null)
      return;
    final paths = _playingPlaylist!.songFilePaths;
    final next = reconcilePlayingIndex(
      paths,
      _currentSong!.filePath,
      _playingSongIndex,
      identityOf: _playingIdentity,
    );
    if (next == _playingSongIndex) return;
    _playingSongIndex = next;
    if (_playMode == PlayMode.shuffle)
      _generateShuffledIndices(count: paths.length);
    _refreshGaplessNext();
  }

  Future<void> _savePlaylists() async {
    _reconcilePlayingCursor();
    for (final playlist in _playlists.where((item) => item.isDefault)) {
      await syncNetworkDriveFavorites(playlist);
    }
    await _playlistManager.savePlaylists(_playlists);
  }

  void setSelectedIndex(int index) {
    if (_selectedIndex == index) return;
    _selectedIndex = index;
    // 切换歌单时退出多选模式
    if (_isMultiSelectMode) {
      _isMultiSelectMode = false;
      _selectedSongPaths.clear();
    }
    notifyListeners();
    _loadCurrentPlaylistSongs(); // 选中索引变化时加载歌曲到 UI 和播放器
  }

  // 加载当前选中歌单的歌曲列表
  Future<void> _loadCurrentPlaylistSongs() async {
    final revision = ++_playlistLoadRevision;
    if (_selectedIndex < 0 || _selectedIndex >= _playlists.length) {
      _currentPlaylistSongs = [];
      notifyListeners();
      return;
    }

    _isLoadingSongs = true;
    _currentPlaylistSongs = [];
    notifyListeners();

    final currentPlaylist = _playlists[_selectedIndex];
    // 确保当前播放列表的歌曲已被解析且与文件路径列表一致
    await _ensurePlaylistSongs(currentPlaylist);
    if (_disposed ||
        revision != _playlistLoadRevision ||
        _selectedIndex < 0 ||
        _selectedIndex >= _playlists.length ||
        !identical(_playlists[_selectedIndex], currentPlaylist))
      return;
    _currentPlaylistSongs = currentPlaylist.songs!;
    unawaited(_verifySongMetadataInBackground(currentPlaylist.songFilePaths));

    _isLoadingSongs = false;
    if (_isSearching) {
      _updateFilteredSongs(); // 如果正在搜索，同步更新结果
    }
    notifyListeners();
  }

  // 解析单个歌曲文件的元数据
  Future<Song> _parseSongMetadata(String filePath) async {
    // 网络媒体（WebDAV / FTP / 哔哩哔哩）的 filePath 是本机流代理 URL，
    // 不是本地文件。直接查注册表拿到浏览页构造好的标题 / 歌手 / 时长，
    // 避免误走 File.exists() / readAudioInfo() 而显示「文件不存在」。
    // 本地文件路径不受影响，仍走原来的完整元数据链路。
    final registered = RemoteMediaRegistry.lookup(filePath);
    if (registered != null) return registered;
    // 兜底：极少数无法解码的网络标识（例如 nas: 裸标识）也绝不能落到
    // 本地文件逻辑，否则会显示「文件不存在 (解析失败)」。
    if (RemoteMediaRegistry.isNetwork(filePath)) {
      final normalized = RemoteMediaRegistry.normalizeSong(
        Song(
          title: _songDisplayName(filePath),
          artist: '网络媒体',
          album: '网络媒体',
          filePath: filePath,
        ),
      );
      return RemoteMediaRegistry.lookup(normalized.filePath) ?? normalized;
    }

    final cacheKey = _normalizePath(filePath);
    final cached = _songMetadataCache[cacheKey];

    if (cached != null) {
      return Song(
        title: cached.title,
        artist: cached.artist,
        album: cached.album,
        filePath: filePath,
        albumArt: null,
        duration: cached.durationMs != null
            ? Duration(milliseconds: cached.durationMs!)
            : null,
      );
    }

    final isContentUri = AndroidContentResolver.isContentUri(filePath);
    String title = isContentUri
        ? p.basenameWithoutExtension(
            await AndroidContentResolver.loadDisplayName(filePath),
          )
        : _songDisplayName(filePath);
    String artist = '未知歌手';
    String album = '未知专辑';
    Duration? duration;

    try {
      final file = File(await _readableAudioPath(filePath));
      if (!isContentUri && !await file.exists()) {
        return Song(title: title, artist: '文件不存在 (解析失败)', filePath: filePath);
      }
      final metadata = await readAudioInfo(
        path: file.path,
        options: const AudioInfoOptions(
          needCover: false,
          needLyrics: false,
          needAudioProps: true,
          needExtraTags: false,
          needTrackNumber: false,
        ),
      );
      final stat = await file.stat();

      if (metadata.title != null && metadata.title!.isNotEmpty) {
        title = metadata.title!;
      }
      if (metadata.artist != null && metadata.artist!.isNotEmpty) {
        artist = metadata.artist!;
      }
      if (metadata.album != null && metadata.album!.isNotEmpty) {
        album = metadata.album!;
      }

      if (metadata.durationMs != null) {
        duration = Duration(milliseconds: metadata.durationMs!.toInt());
      }

      _songMetadataCache[cacheKey] = SongMetadataCacheEntry(
        title: title,
        artist: artist,
        album: album,
        durationMs: metadata.durationMs?.toInt(),
        modifiedMs: stat.modified.millisecondsSinceEpoch,
      );
      _scheduleMetadataCacheSave();
    } catch (e) {
      artist = '未知歌手 (解析失败)';
    }

    return Song(
      title: title,
      artist: artist,
      album: album,
      filePath: filePath,
      albumArt: null,
      duration: duration,
    );
  }

  Future<AudioInfo?> _readTrackNumberForSort(String filePath) async {
    final normalizedPath = await _readableAudioPath(filePath);
    final file = File(normalizedPath);

    if (!AndroidContentResolver.isContentUri(filePath) &&
        !await file.exists()) {
      return null;
    }

    try {
      final metadata = await readAudioInfo(
        path: normalizedPath,
        options: const AudioInfoOptions(
          needCover: false,
          needLyrics: false,
          needAudioProps: false,
          needExtraTags: false,
          needTrackNumber: true, // 只读取音轨号
        ),
      );

      return metadata;
    } catch (e) {
      return null;
    }
  }

  // 为播放准备完整元数据（包括封面等）
  Future<Song> _loadSongForPlayback(String filePath) async {
    // 首先获取基础元数据
    final Song basicSong = await _parseSongMetadata(filePath);
    // 网络流没有本地封面，也不该把 http:// 交给 Rust 读标签。以前这里直接
    // 返回 basicSong（albumArt 恒为 null），导致网络媒体和 B 站播放时永远
    // 没有封面。现在按需从 URL 里编码的封面地址下载并回填，本地文件仍走
    // 下面的完整封面/标签链路。
    if (RemoteMediaRegistry.isNetwork(filePath)) {
      if (basicSong.albumArt != null && basicSong.albumArt!.isNotEmpty) {
        return basicSong;
      }
      final Uint8List? art;
      try {
        art = await RemoteMediaRegistry.artworkFor(
          filePath,
        ).timeout(const Duration(seconds: 3), onTimeout: () => null);
      } catch (_) {
        return basicSong;
      }
      if (art == null || art.isEmpty) return basicSong;
      return Song(
        title: basicSong.title,
        artist: basicSong.artist,
        album: basicSong.album,
        filePath: basicSong.filePath,
        albumArt: art,
        duration: basicSong.duration,
        trackNumber: basicSong.trackNumber,
      );
    }
    final cacheKey = _normalizePath(filePath);

    if (basicSong.albumArt != null) {
      return basicSong;
    }

    // 封面已经在内存缓存里直接复用
    final cachedCover = _coverStore.coverOf(cacheKey);
    if (cachedCover != null) {
      return _copySongWithCover(basicSong, cachedCover);
    }

    // 只在没有封面的情况下加载元数据
    try {
      final normalizedPath = await _readableAudioPath(filePath);
      final metadata = await readAudioInfo(
        path: normalizedPath,
        options: const AudioInfoOptions(
          needCover: true,
          needLyrics: false,
          needAudioProps: true,
          needExtraTags: false,
          needTrackNumber: false,
        ),
      );

      // 使用获取到的完整信息创建Song对象
      String title = basicSong.title;
      String artist = basicSong.artist;
      String album = basicSong.album;
      Duration? duration = basicSong.duration;

      if (metadata.title != null && metadata.title!.isNotEmpty) {
        title = metadata.title!;
      }
      if (metadata.artist != null && metadata.artist!.isNotEmpty) {
        artist = metadata.artist!;
      }
      if (metadata.album != null && metadata.album!.isNotEmpty) {
        album = metadata.album!;
      }
      if (metadata.durationMs != null) {
        duration = Duration(milliseconds: metadata.durationMs!.toInt());
      }

      // 更新缓存
      if (_songMetadataCache.containsKey(cacheKey)) {
        final cachedEntry = _songMetadataCache[cacheKey]!;
        _songMetadataCache[cacheKey] = SongMetadataCacheEntry(
          title: cachedEntry.title,
          artist: cachedEntry.artist,
          album: cachedEntry.album,
          durationMs: cachedEntry.durationMs,
          modifiedMs: cachedEntry.modifiedMs,
        );
      }

      final cover = metadata.cover;
      if (cover != null && cover.isNotEmpty) {
        _coverlessPaths.remove(cacheKey);
        // 播种到封面仓库，正在显示这首歌的列表行会立即拿到封面
        _coverStore.put(cacheKey, cover);
      } else {
        _coverlessPaths.add(cacheKey);
      }

      return Song(
        title: title,
        artist: artist,
        album: album,
        filePath: filePath,
        albumArt: cover,
        duration: duration,
      );
    } catch (e) {
      return basicSong;
    }
  }

  Song _copySongWithCover(Song song, Uint8List? cover) {
    return Song(
      title: song.title,
      artist: song.artist,
      album: song.album,
      filePath: song.filePath,
      albumArt: cover,
      duration: song.duration,
      trackNumber: song.trackNumber,
    );
  }

  // 为系统媒体会话构建封面
  MediaSessionArtwork _sessionArtwork(Uint8List? albumArt) {
    if (albumArt == null || albumArt.isEmpty) {
      return MediaSessionArtwork.embedded;
    }
    return MediaSessionArtwork.custom(
      CoverArt(bytes: albumArt, mimeType: _imageMimeOf(albumArt)),
    );
  }

  // 嗅探图片类型（lofty 会连空 MIME 的 APIC 一起读出来，但媒体会话需要可靠的 MIME）
  static String _imageMimeOf(Uint8List bytes) {
    bool startsWith(List<int> signature) {
      if (bytes.length < signature.length) return false;
      for (var i = 0; i < signature.length; i++) {
        if (bytes[i] != signature[i]) return false;
      }
      return true;
    }

    if (startsWith(const [0x89, 0x50, 0x4E, 0x47])) return 'image/png';
    if (startsWith(const [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
    if (startsWith(const [0x47, 0x49, 0x46])) return 'image/gif';
    if (startsWith(const [0x42, 0x4D])) return 'image/bmp';
    if (bytes.length >= 12 &&
        startsWith(const [0x52, 0x49, 0x46, 0x46]) &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'image/webp';
    }
    return 'application/octet-stream';
  }

  bool _updateSongInCollections(
    String filePath,
    Song Function(Song song) updater, {
    bool notify = true,
  }) {
    final targetPath = _normalizePath(filePath);
    bool updated = false;

    void updateList(List<Song> songs) {
      for (int i = 0; i < songs.length; i++) {
        if (songs[i].normalizedPath == targetPath) {
          final newSong = updater(songs[i]);
          // updater 返回同一对象表示无变更，跳过以避免冗余刷新
          if (!identical(newSong, songs[i])) {
            songs[i] = newSong;
            updated = true;
          }
        }
      }
    }

    for (final playlist in _playlists) {
      if (playlist.songs != null) {
        updateList(playlist.songs!);
      }
    }

    // 同步更新不同来源的歌曲列表以保持状态一致
    updateList(_allSongs);
    updateList(_currentPlaylistSongs);
    updateList(_activeSongList);
    updateList(_filteredSongs);

    if (_playingPlaylist?.songs != null) {
      updateList(_playingPlaylist!.songs!);
    }

    if (_currentPlayingQueue != null) {
      updateList(_currentPlayingQueue!);
    }

    // 单独处理当前播放歌曲
    if (_currentSong != null && _currentSong!.normalizedPath == targetPath) {
      final newSong = updater(_currentSong!);
      // 无变更时跳过
      if (!identical(newSong, _currentSong)) {
        _currentSong = newSong;
        updated = true;
      }
    }

    if (updated && notify) {
      notifyListeners();
    }
    return updated;
  }

  // 应用缓存的元数据
  bool _applyCachedMetadata(
    String filePath,
    SongMetadataCacheEntry entry, {
    bool notify = true,
  }) {
    return _updateSongInCollections(filePath, (song) {
      return Song(
        title: entry.title,
        artist: entry.artist,
        album: entry.album,
        filePath: song.filePath,
        albumArt: song.albumArt,
        duration: entry.durationMs != null
            ? Duration(milliseconds: entry.durationMs!)
            : song.duration,
      );
    }, notify: notify);
  }

  Song _markSongMissing(Song song) {
    return Song(
      title: song.title,
      artist: '文件不存在 (解析失败)',
      album: song.album,
      filePath: song.filePath,
      albumArt: null,
      duration: song.duration,
    );
  }

  // 后台校验更新歌曲的元数据
  Future<void> _verifySongMetadataInBackground(
    Iterable<String> filePaths,
  ) async {
    // SAF files are checked when the authorized folder is rescanned. The
    // modification time of a temporary copy cannot verify the original file.
    final localPaths = filePaths
        .where(canCheckAsLocalFile)
        .toList(growable: false);
    if (localPaths.isEmpty) return;

    // 延迟执行以避免与前台操作竞争资源
    await Future.delayed(const Duration(milliseconds: 300));

    // 大批量校验时把通知合并成一次，避免每首歌都重建整个列表页
    bool changed = false;

    for (final filePath in localPaths) {
      final cacheKey = _normalizePath(filePath);
      final cached = _songMetadataCache[cacheKey];
      try {
        final normalizedPath = await _readableAudioPath(filePath);
        final file = File(normalizedPath);
        if (!await file.exists()) {
          if (_songMetadataCache.remove(cacheKey) != null) {
            _scheduleMetadataCacheSave();
          }
          changed |= _updateSongInCollections(
            filePath,
            _markSongMissing,
            notify: false,
          );
          continue;
        }
        final stat = await file.stat();
        final modifiedMs = stat.modified.millisecondsSinceEpoch;

        if (cached != null && cached.modifiedMs == modifiedMs) {
          continue;
        }

        final metadata = await readAudioInfo(
          path: normalizedPath,
          options: const AudioInfoOptions(
            needCover: false,
            needLyrics: false,
            needAudioProps: true,
            needExtraTags: false,
            needTrackNumber: false,
          ),
        );

        final title = (metadata.title != null && metadata.title!.isNotEmpty)
            ? metadata.title!
            : _songDisplayName(filePath);
        final artist = (metadata.artist != null && metadata.artist!.isNotEmpty)
            ? metadata.artist!
            : '未知歌手';
        final album = (metadata.album != null && metadata.album!.isNotEmpty)
            ? metadata.album!
            : '未知专辑';

        final entry = SongMetadataCacheEntry(
          title: title,
          artist: artist,
          album: album,
          durationMs: metadata.durationMs?.toInt(),
          modifiedMs: modifiedMs,
        );

        _songMetadataCache[cacheKey] = entry;
        _scheduleMetadataCacheSave();
        changed |= _applyCachedMetadata(filePath, entry, notify: false);
        _coverlessPaths.remove(cacheKey);
      } catch (_) {
        // A tag parsing failure does not mean the file disappeared. Keep the
        // previously displayed metadata until another scan can read the file.
      }
    }

    if (changed) {
      notifyListeners();
    }
  }

  // --- 封面查询 API（给 widget 层用）---

  String coverCacheKey(String filePath) => _normalizePath(filePath);
  Uint8List? coverOfCacheKey(String cacheKey) => _coverStore.coverOf(cacheKey);

  // 查询某首歌的封面（拿不到时返回 null）
  Uint8List? coverOfPath(String filePath) =>
      _coverStore.coverOf(_normalizePath(filePath));

  // 这首歌的封面是否已经有结论（有封面，或已确认没有内嵌封面）
  bool isCoverResolved(String cacheKey) =>
      _coverStore.contains(cacheKey) || _coverlessPaths.contains(cacheKey);

  // 封面处理
  void requestSongCover(String filePath) {
    final cacheKey = _normalizePath(filePath);
    _visibleCoverPaths.add(cacheKey);
    _evictableCoverPaths.remove(cacheKey);

    // 缓存已命中：订阅该路径的 widget 在写入时就已经收到通知，这里什么都不用做
    if (_coverStore.contains(cacheKey)) {
      return;
    }

    // 已知没有内嵌封面：不必再读一次磁盘
    if (_coverlessPaths.contains(cacheKey)) {
      return;
    }

    // 当前播放歌曲的封面已经在内存里，直接播种给封面仓库
    final current = _currentSong;
    if (current != null &&
        current.normalizedPath == cacheKey &&
        current.albumArt != null &&
        current.albumArt!.isNotEmpty) {
      _coverStore.put(cacheKey, current.albumArt!);
      return;
    }

    // 需要从磁盘加载
    if (_pendingCoverRequests.contains(cacheKey)) {
      return;
    }
    _pendingCoverRequests.add(cacheKey);
    _coverQueue.add(cacheKey);
    _processCoverQueue();
  }

  // 释放封面
  void releaseSongCover(String filePath) {
    final cacheKey = _normalizePath(filePath);
    _visibleCoverPaths.remove(cacheKey);
    _pendingCoverRequests.remove(cacheKey);
    _coverQueue.remove(cacheKey);

    if (_currentSong != null && _currentSong!.normalizedPath == cacheKey) {
      return;
    }

    // 不再立即置空 albumArt
    _evictableCoverPaths.add(cacheKey);
    _scheduleCoverEviction();
  }

  void _scheduleCoverEviction() {
    if (_coverEvictionScheduled) return;
    _coverEvictionScheduled = true;
    // 合并同一帧内的所有淘汰请求，并且避免在 build/layout 阶段触发通知
    scheduleMicrotask(() {
      _coverEvictionScheduled = false;
      _evictCoversIfNeeded();
    });
  }

  void _evictCoversIfNeeded() {
    final overflow = _coverStore.length - _maxCoverCacheSize;
    if (overflow <= 0) return;

    final toEvict = _coverStore.keys
        .where((key) => _evictableCoverPaths.contains(key))
        .take(overflow)
        .toList(growable: false);

    if (toEvict.isEmpty) return;

    // 只丢弃封面缓存，不再替换 song 对象、不再触发整页重建
    for (final key in toEvict) {
      _evictableCoverPaths.remove(key);
      _coverStore.remove(key);
    }
  }

  void _processCoverQueue() {
    if (_coverWorkerRunning) {
      return;
    }
    _coverWorkerRunning = true;
    unawaited(_coverWorker());
  }

  Future<void> _coverWorker() async {
    while (_coverQueue.isNotEmpty) {
      final cacheKey = _coverQueue.first;
      _coverQueue.remove(cacheKey);
      if (!_visibleCoverPaths.contains(cacheKey)) {
        _pendingCoverRequests.remove(cacheKey);
        continue;
      }
      final filePath = cacheKey;
      // 网络媒体的封面由 RemoteMediaRegistry 按需从 URL 下载，不能交给 Rust
      // 读本地标签。cacheKey 经过 p.normalize 后 http:// 会变成 http:/，
      // 因此这里同时按前缀判断。
      if (RemoteMediaRegistry.isNetwork(filePath) ||
          filePath.startsWith('http:')) {
        _coverlessPaths.add(cacheKey);
        _pendingCoverRequests.remove(cacheKey);
        continue;
      }
      try {
        final normalizedPath = await _readableAudioPath(filePath);
        final metadata = await readAudioInfo(
          path: normalizedPath,
          options: const AudioInfoOptions(
            needCover: true,
            needLyrics: false,
            needAudioProps: false,
            needExtraTags: false,
            needTrackNumber: false,
          ),
        );

        final cover = metadata.cover;
        if (cover != null && cover.isNotEmpty) {
          _coverlessPaths.remove(cacheKey);
          _evictableCoverPaths.remove(cacheKey);
          // 只写入封面仓库，按路径通知订阅者
          // 不再替换 song 对象，也不再 notifyListeners 触发整页重建
          _coverStore.put(cacheKey, cover);
        } else {
          _coverlessPaths.add(cacheKey);
        }
      } catch (e) {
        // 记录失败原因，排查封面加载问题
        // debugPrint('加载封面失败: ${p.basename(filePath)} - $e');
      } finally {
        _pendingCoverRequests.remove(cacheKey);
      }
    }
    _coverWorkerRunning = false;
  }

  Future<bool> pickAndAddSongs() async {
    if (_selectedIndex == -1) {
      _notificationService.info('请先在左侧选择一个要添加歌曲的歌单');
      return false;
    }

    final bool allowAnyFormat = _settingsProvider.allowAnyFormat;

    FilePickerResult? result;
    if (allowAnyFormat) {
      result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: true,
        lockParentWindow: true,
      );
    } else {
      result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: [
          'wav',
          'wady',
          'wavarc',
          'flac',
          'alac',
          'ape',
          'mp3',
          'aac',
          'm4a',
          'ogg',
          'opus',
          'wma',
          'aiff',
          'pcm',
        ],
        allowMultiple: true,
        lockParentWindow: true,
      );
    }

    if (result == null) {
      return false; // 用户取消
    }

    final currentPlaylist = _playlists[_selectedIndex];
    final List<String> newSongPaths = [];

    for (final platformFile in result.files) {
      if (platformFile.path != null) {
        final pathToAdd = p.normalize(platformFile.path!);
        if (!currentPlaylist.songFilePaths.contains(pathToAdd)) {
          newSongPaths.add(pathToAdd);
        }
      }
    }
    // 如果不为空，说明有新歌曲被添加
    if (newSongPaths.isNotEmpty) {
      // 后台异步处理歌曲添加
      _processSongsInBackground(currentPlaylist, newSongPaths);
      return true; // 真的有添加
    }
    // 如果确实选择了文件，但 newSongPaths 为空，说明选择是重复歌曲
    else if (result.files.isNotEmpty) {
      _notificationService.info('所选歌曲已存在于当前歌单中');
      return false;
    }
    // 其他情况不提示
    else {
      return false;
    }
  }

  Future<void> _processSongsInBackground(
    Playlist currentPlaylist,
    List<String> newSongPaths,
  ) async {
    _isLoadingSongs = true;
    notifyListeners();

    try {
      // 分批处理歌曲以避免阻塞UI
      const batchSize = 10;
      final List<Song> parsedSongs = [];

      // 分批解析歌曲元数据
      for (int i = 0; i < newSongPaths.length; i += batchSize) {
        final end = (i + batchSize < newSongPaths.length)
            ? i + batchSize
            : newSongPaths.length;
        final batch = newSongPaths.sublist(i, end);

        // 并行处理同一批次的歌曲
        final batchSongs = await Future.wait(
          batch.map((path) => _parseSongMetadata(path)).toList(),
        );

        parsedSongs.addAll(batchSongs);
        await Future.delayed(const Duration(milliseconds: 10)); // 允许UI更新
      }

      // 添加歌曲路径到播放列表
      currentPlaylist.songFilePaths.addAll(newSongPaths);

      // 更新歌曲对象列表
      if (currentPlaylist.songs != null) {
        currentPlaylist.songs!.addAll(parsedSongs);
      } else {
        // 如果之前没有解析过歌曲，则全部重新解析
        await _ensurePlaylistSongs(currentPlaylist);
      }

      // 保存播放列表
      await _savePlaylists();

      // 更新当前播放列表和所有歌曲列表
      if (_selectedIndex == _playlists.indexOf(currentPlaylist)) {
        _currentPlaylistSongs = currentPlaylist.songs ?? [];
      }
      await _updateAllSongsList();

      _notificationService.info('成功添加 ${newSongPaths.length} 首歌曲');
    } catch (e, stackTrace) {
      _notificationService.error('添加歌曲时发生错误: $e');
      _writeErrorToLog('添加歌曲时发生错误', e);
      debugPrint('添加歌曲错误详情: $e\nStack trace: $stackTrace');

      // 恢复到添加前的状态
      // 移除已添加的歌曲路径
      currentPlaylist.songFilePaths.removeWhere(
        (path) => newSongPaths.contains(path),
      );

      // 重新加载播放列表
      await _loadCurrentPlaylistSongs();
      await _updateAllSongsList();
    } finally {
      _isLoadingSongs = false;
      notifyListeners();
    }
  }

  Future<bool> addPlaylist(String name, {List<String>? folderPaths}) async {
    final trimmedName = name.trim();

    if (trimmedName.isEmpty) {
      _notificationService.info('歌单名称不能为空');
      return false; // 失败
    }

    if (_playlists.any((playlist) => playlist.name == trimmedName)) {
      _notificationService.info('歌单名称 $trimmedName 已存在');
      return false; // 失败
    }

    // 如果提供了folderPaths，则创建基于文件夹的播放列表
    final playlist = folderPaths != null && folderPaths.isNotEmpty
        ? Playlist(
            name: trimmedName,
            isFolderBased: true,
            folderPaths: folderPaths,
          )
        : Playlist(name: trimmedName);

    _playlists.add(playlist);
    _selectedIndex = _playlists.length - 1;
    notifyListeners();

    // 如果是基于文件夹的播放列表，先完成扫描再执行后续操作
    // 避免 _scanFoldersAndAddSongs 与 _loadCurrentPlaylistSongs 并发竞争
    if (folderPaths != null && folderPaths.isNotEmpty) {
      await _scanFoldersAndAddSongs(folderPaths, playlist: playlist);
    }

    await _savePlaylists();
    await _loadCurrentPlaylistSongs(); // 扫描完成后再加载歌曲
    await _updateAllSongsList();
    _notificationService.info('已成功创建歌单 $trimmedName');

    notifyListeners();
    return true; // 成功
  }

  /// 跨平台路径差异计算：使用 Map<小写路径, Set<实际路径>> 处理大小写敏感/不敏感差异
  /// - 大小写不敏感系统(Windows/macOS)：同名不同大小写视为同一文件，保留旧路径
  /// - 大小写敏感系统(Linux)：保留所有实际路径的差异
  ({List<String> added, List<String> removed}) _computePathDiff(
    List<String> oldPaths,
    Iterable<String> newRawPaths,
  ) {
    final oldMap = _buildPathMap(oldPaths);
    final newMap = _buildPathMap(newRawPaths);

    final oldKeys = oldMap.keys.toSet();
    final newKeys = newMap.keys.toSet();
    final commonKeys = newKeys.intersection(oldKeys);

    final added = <String>[];
    final removed = <String>[];

    // 键仅在旧集合中 -> 删除
    for (final key in oldKeys.difference(newKeys)) {
      removed.addAll(oldMap[key]!);
    }
    // 键仅在新集合中 -> 新增
    for (final key in newKeys.difference(oldKeys)) {
      added.addAll(newMap[key]!);
    }
    // 共有键：大小写敏感系统(Linux)上需要检查实际路径差异
    if (!Platform.isWindows) {
      for (final key in commonKeys) {
        final oldActual = oldMap[key]!;
        final newActual = newMap[key]!;
        for (final fp in oldActual) {
          if (!newActual.contains(fp)) removed.add(fp);
        }
        for (final fp in newActual) {
          if (!oldActual.contains(fp)) added.add(fp);
        }
      }
    }

    return (added: added, removed: removed);
  }

  Map<String, Set<String>> _buildPathMap(Iterable<String> paths) {
    final map = <String, Set<String>>{};
    for (final fp in paths) {
      map.putIfAbsent(_pathKey(fp), () => {}).add(fp);
    }
    return map;
  }

  // 扫描文件夹并添加歌曲
  Future<Iterable<String>> _scanFolderPaths(String folderPath) async {
    if (AndroidContentResolver.isContentUri(folderPath)) {
      final files = await AndroidContentResolver.listAudioFiles(folderPath);
      return files.map((file) => file['uri']).whereType<String>();
    }
    final directory = Directory(folderPath);
    if (!await directory.exists()) {
      throw FileSystemException('目录不可用，已保留原歌单', folderPath);
    }
    final paths = <String>[];
    await for (final file in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (file is File &&
          _supportedAudioExtensions.contains(
            p.extension(file.path).toLowerCase(),
          )) {
        paths.add(p.normalize(file.path));
      }
    }
    return paths;
  }

  Future<void> _scanFoldersAndAddSongs(
    List<String> folderPaths, {
    required Playlist playlist,
  }) async {
    if (!playlist.isFolderBased) return;

    _isLoadingSongs = true;
    notifyListeners();

    try {
      final songPaths = await collectFolderPaths(folderPaths, _scanFolderPaths);
      if (!_playlists.contains(playlist)) return;

      // 使用跨平台路径差异计算
      final diff = _computePathDiff(playlist.songFilePaths, songPaths);
      final addedPaths = diff.added;
      final removedPathsNormalized = diff.removed
          .map((fp) => _pathKey(fp))
          .toSet();

      // 先解析新增歌曲元数据，确认无异常后再修改 playlist 状态
      // 仅在歌曲已加载时解析新增歌曲
      final List<Song> newSongs = [];
      if (playlist.songs != null) {
        final parsed = await Future.wait(
          addedPaths.map((path) => _parseSongMetadata(path)),
        );
        newSongs.addAll(parsed);
      }

      // 所有解析成功后，统一修改 playlist 状态
      // 从现有列表中移除已删除的歌曲
      playlist.songFilePaths.removeWhere(
        (path) => removedPathsNormalized.contains(_pathKey(path)),
      );

      // 添加新增的歌曲到末尾
      playlist.songFilePaths.addAll(addedPaths);

      // 更新播放列表的歌曲对象列表（仅在已加载时维护）
      if (playlist.songs != null) {
        playlist.songs!.removeWhere(
          (song) => removedPathsNormalized.contains(_pathKey(song.filePath)),
        );
        playlist.songs!.addAll(newSongs);
      }

      await _savePlaylists();

      // 如果当前选中的就是这个播放列表，则更新当前播放列表歌曲
      if (_selectedIndex == _playlists.indexOf(playlist)) {
        _currentPlaylistSongs = playlist.songs ?? [];
      }

      // 更新所有歌曲列表
      await _updateAllSongsList();

      // 显示操作结果信息
      if (addedPaths.isNotEmpty || removedPathsNormalized.isNotEmpty) {
        _notificationService.info(
          '刷新完成：新增 ${addedPaths.length} 首歌曲，移除 ${removedPathsNormalized.length} 首歌曲',
        );
      } else {
        _notificationService.info('刷新完成：没有发现变化');
      }
    } catch (e) {
      _notificationService.error('扫描文件夹时出错: $e');
    } finally {
      _isLoadingSongs = false;
      notifyListeners();
    }
  }

  /// 通过歌单ID刷新指定的文件夹歌单，返回新增和移除的文件路径
  Future<({List<String> added, List<String> removed})>
  refreshFolderPlaylistById(String playlistId) async {
    final index = _playlists.indexWhere((p) => p.id == playlistId);
    if (index < 0) return (added: <String>[], removed: <String>[]);

    final playlist = _playlists[index];
    if (!playlist.isFolderBased) {
      return (added: <String>[], removed: <String>[]);
    }

    final songPaths = await collectFolderPaths(
      List<String>.from(playlist.folderPaths),
      _scanFolderPaths,
    );
    if (!_playlists.contains(playlist))
      return (added: <String>[], removed: <String>[]);

    final diff = _computePathDiff(playlist.songFilePaths, songPaths);
    final addedPaths = diff.added;
    final removedPathsNormalized = diff.removed
        .map((fp) => _pathKey(fp))
        .toSet();

    // 先解析新增歌曲元数据，确认无异常后再修改 playlist 状态
    // 仅在歌曲已加载时解析新增歌曲
    List<Song>? parsedAddedSongs;
    if (playlist.songs != null) {
      parsedAddedSongs = await Future.wait(
        addedPaths.map((path) => _parseSongMetadata(path)),
      );
    }

    // 所有解析成功后，统一修改 playlist 状态
    playlist.songFilePaths.removeWhere(
      (path) => removedPathsNormalized.contains(_pathKey(path)),
    );
    playlist.songFilePaths.addAll(addedPaths);

    if (playlist.songs != null) {
      playlist.songs!.removeWhere(
        (song) => removedPathsNormalized.contains(_pathKey(song.filePath)),
      );
      playlist.songs!.addAll(parsedAddedSongs!);
    }

    await _savePlaylists();

    if (_selectedIndex == index) {
      _currentPlaylistSongs = playlist.songs ?? [];
    }

    await _updateAllSongsList();
    notifyListeners();

    return (added: addedPaths, removed: diff.removed);
  }

  // 更新播放列表的文件夹路径
  Future<void> updatePlaylistFolders(
    int index,
    List<String> folderPaths,
  ) async {
    if (index < 0 || index >= _playlists.length) return;

    final playlist = _playlists[index];
    if (!playlist.isFolderBased) return;

    playlist.folderPaths = List<String>.from(folderPaths);
    await _savePlaylists();

    // 重新扫描文件夹内容
    await _scanFoldersAndAddSongs(playlist.folderPaths, playlist: playlist);

    _notificationService.info('已更新 ${playlist.name}');
    notifyListeners();
  }

  // 刷新基于文件夹的播放列表
  Future<void> refreshFolderPlaylist() async {
    if (_selectedIndex < 0 || _selectedIndex >= _playlists.length) return;

    final playlist = _playlists[_selectedIndex];
    if (!playlist.isFolderBased) return;

    _isLoadingSongs = true;
    notifyListeners();

    try {
      // 重新扫描时文件内容可能变了
      _coverlessPaths.clear();
      await _scanFoldersAndAddSongs(playlist.folderPaths, playlist: playlist);
      // _notificationService.info('已刷新文件夹内容');
    } catch (e) {
      // _notificationService.error('刷新文件夹内容时出错: $e');
    } finally {
      _isLoadingSongs = false;
      notifyListeners();
    }
  }

  Future<bool> deletePlaylist(int index) async {
    // 边界条件检查
    if (index < 0 || index >= _playlists.length) {
      return false;
    }

    final playlistToDelete = _playlists[index];
    if (playlistToDelete.isDefault) {
      _notificationService.error('默认歌单不可删除');
      return false;
    }

    final deletedPlaylistName = playlistToDelete.name;

    // 如果正在播放的歌单被删除，则停止播放
    if (_playingPlaylist?.id == playlistToDelete.id) {
      await stop();
    }

    // 基于旧列表创建一个全新的列表实例
    final newPlaylists = List<Playlist>.from(_playlists);
    newPlaylists.removeAt(index); // 在新列表上执行删除操作

    // 计算删除后，UI上应该选中的新索引
    int newSelectedIndex = _selectedIndex;
    if (_selectedIndex == index) {
      newSelectedIndex = -1; // 如果删除的是当前选中的，则取消选中
    } else if (_selectedIndex > index) {
      newSelectedIndex--; // 否则，如果索引在被删除项之后，则减一
    }

    // 将新的列表和新的索引赋值给状态变量
    _playlists = newPlaylists;
    _selectedIndex = newSelectedIndex;

    // 根据新的选中状态，更新右侧的歌曲列表显示
    if (_selectedIndex == -1) {
      _currentPlaylistSongs = [];
    }

    await _savePlaylists();
    await _updateAllSongsList();

    // 如果有新的选中项，则加载其歌曲；否则，手动通知UI刷新
    if (_selectedIndex != -1) {
      await _loadCurrentPlaylistSongs();
    } else {
      notifyListeners();
    }
    _notificationService.info('已删除歌单 “$deletedPlaylistName”');

    return true; // 表示删除成功
  }

  bool editPlaylistName(int index, String newName) {
    final trimmedName = newName.trim();

    // 检查名称是否为空
    if (trimmedName.isEmpty) {
      _notificationService.info('歌单名称不能为空');
      return false; // 操作失败
    }

    // 检查名称是否重复（要排除自己）
    if (_playlists.any(
      (p) => p.name == trimmedName && _playlists.indexOf(p) != index,
    )) {
      _notificationService.info('歌单名称 "$trimmedName" 已存在');
      return false; // 操作失败
    }

    // 如果一切正常，执行重命名逻辑
    final oldName = _playlists[index].name;
    final newPlaylists = List<Playlist>.from(_playlists);
    newPlaylists[index].name = trimmedName;
    _playlists = newPlaylists;

    _savePlaylists();

    _notificationService.info('已将歌单 “$oldName” 重命名为 “$trimmedName”');
    notifyListeners();

    return true;
  }

  // 当前播放歌曲在播放队列（playingQueueSongs）中的索引，没有正在播放的歌曲时返回 -1
  int get currentPlayingQueueIndex {
    final song = _currentSong;
    if (song == null) return -1;

    final queue = playingQueueSongs;
    if (queue.isEmpty) return -1;

    // 优先使用播放器记录的索引；索引与队列不同步时退回按路径查找
    final index = _isUsingQueue ? _currentQueueIndex : _playingSongIndex;
    if (index >= 0 &&
        index < queue.length &&
        _playingIdentity(queue[index].filePath) ==
            _playingIdentity(song.filePath)) {
      return index;
    }

    return queue.indexWhere(
      (queueSong) =>
          _playingIdentity(queueSong.filePath) ==
          _playingIdentity(song.filePath),
    );
  }

  // 获取当前播放队列的歌曲列表
  List<Song> get playingQueueSongs {
    if (_isUsingQueue && _currentPlayingQueue != null) {
      return _currentPlayingQueue!;
    } else {
      if (_playingPlaylist == null || _playingPlaylist!.songs == null) {
        return [];
      }
      return _playingPlaylist!.songs!;
    }
  }

  // 将当前播放队列保存为新歌单
  Future<bool> saveQueueAsPlaylist(
    String playlistName,
    List<Song> queue,
  ) async {
    final trimmedName = playlistName.trim();

    if (trimmedName.isEmpty) {
      _notificationService.info('歌单名称不能为空');
      return false;
    }

    if (_playlists.any((playlist) => playlist.name == trimmedName)) {
      _notificationService.info('歌单名称 "$trimmedName" 已存在');
      return false;
    }

    if (await addPlaylist(trimmedName)) {
      final newPlaylist = _playlists[_playlists.length - 1];

      // 添加歌曲路径和歌曲对象到新歌单
      newPlaylist.songFilePaths = queue.map((song) => song.filePath).toList();
      newPlaylist.songs = List.from(queue);

      await _savePlaylists();

      await _updateAllSongsList();

      _notificationService.info(
        '已成功创建歌单 "$trimmedName"，包含 ${queue.length} 首歌曲',
      );

      notifyListeners();
      return true;
    }

    return false;
  }

  // 确保播放列表的歌曲已被解析
  Future<void> _ensurePlaylistSongs(Playlist playlist) async {
    if (playlist.songs == null) {
      final List<Song> songsWithMetadata = [];
      for (final filePath in playlist.songFilePaths) {
        final song = await _parseSongMetadata(filePath);
        songsWithMetadata.add(song);
      }
      playlist.songs = songsWithMetadata;
    } else {
      // 检查歌曲列表是否与文件路径列表一致
      if (playlist.songs!.length != playlist.songFilePaths.length) {
        // 重新解析所有歌曲
        final List<Song> songsWithMetadata = [];
        for (final filePath in playlist.songFilePaths) {
          final song = await _parseSongMetadata(filePath);
          songsWithMetadata.add(song);
        }
        playlist.songs = songsWithMetadata;
      } else {
        // 检查文件路径是否匹配
        bool needsUpdate = false;
        for (int i = 0; i < playlist.songFilePaths.length; i++) {
          if (playlist.songs![i].filePath != playlist.songFilePaths[i]) {
            needsUpdate = true;
            break;
          }
        }

        if (needsUpdate) {
          // 重新解析所有歌曲
          final List<Song> songsWithMetadata = [];
          for (final filePath in playlist.songFilePaths) {
            final song = await _parseSongMetadata(filePath);
            songsWithMetadata.add(song);
          }
          playlist.songs = songsWithMetadata;
        }
      }
    }
  }

  // 查找歌单中不存在的文件
  // [playlistIds] 为空时扫描所有歌单
  // 返回 Map<歌单ID, MapEntry<歌单名, 无效文件路径列表>>
  Future<Map<String, MapEntry<String, List<String>>>> findInvalidFiles({
    List<String>? playlistIds,
  }) async {
    final Map<String, MapEntry<String, List<String>>> invalidFiles = {};
    final targetIds = playlistIds?.toSet();

    for (final playlist in _playlists) {
      if (targetIds != null && !targetIds.contains(playlist.id)) continue;

      final invalidPaths = <String>[];

      for (final path in playlist.songFilePaths) {
        if (!canCheckAsLocalFile(path)) continue;
        final file = File(path);
        if (!await file.exists()) {
          invalidPaths.add(path);
        }
      }

      if (invalidPaths.isNotEmpty) {
        invalidFiles[playlist.id] = MapEntry(playlist.name, invalidPaths);
      }
    }

    return invalidFiles;
  }

  // 清理歌单中指定的文件路径
  // [filesToRemove] key为歌单ID，value为要删除的文件路径集合
  Future<int> cleanInvalidFiles({
    Map<String, Set<String>>? filesToRemove,
  }) async {
    int totalRemoved = 0;
    final affectedIndices = <int>{};

    for (int i = 0; i < _playlists.length; i++) {
      final playlist = _playlists[i];

      final targetSet = filesToRemove?[playlist.id];
      final originalLength = playlist.songFilePaths.length;

      Set<String> removedNormalized;
      if (targetSet != null && targetSet.isNotEmpty) {
        // 移除指定的文件路径
        removedNormalized = targetSet.map((fp) => _pathKey(fp)).toSet();
        playlist.songFilePaths = playlist.songFilePaths.where((path) {
          return !removedNormalized.contains(_pathKey(path));
        }).toList();
      } else if (filesToRemove == null) {
        // 未提供过滤条件时，移除所有不存在的文件（兼容旧行为）
        final updatedPaths = <String>[];
        final removedPaths = <String>[];
        for (final path in playlist.songFilePaths) {
          if (!canCheckAsLocalFile(path)) {
            updatedPaths.add(path);
            continue;
          }
          final file = File(path);
          if (await file.exists()) {
            updatedPaths.add(path);
          } else {
            removedPaths.add(path);
          }
        }
        playlist.songFilePaths = updatedPaths;
        removedNormalized = removedPaths.map((fp) => _pathKey(fp)).toSet();
      } else {
        continue;
      }

      final removed = originalLength - playlist.songFilePaths.length;
      if (removed > 0) {
        // 同步更新 songs 列表
        if (playlist.songs != null) {
          playlist.songs!.removeWhere(
            (song) => removedNormalized.contains(_pathKey(song.filePath)),
          );
        }
        affectedIndices.add(i);
        totalRemoved += removed;
      }
    }

    if (totalRemoved > 0) {
      await _savePlaylists();

      if (affectedIndices.contains(_selectedIndex)) {
        _currentPlaylistSongs = _playlists[_selectedIndex].songs ?? [];
      }

      await _updateAllSongsList();
      notifyListeners();
    }

    return totalRemoved;
  }

  // --- 播放控制 ---
  Future<void> play() async {
    // stop unloads media. Only an explicit selection may reopen the player.
    if (_disposed ||
        (!_hasOpenedMedia && !_playbackPreparing && !_isGaplessTransitioning))
      return;
    _playbackIntent.play();
    if (_playbackPreparing) return;
    final request = _playbackOperation.revision;
    await _playbackOperation.run(request, (isCurrent) async {
      if (_disposed || !_playbackIntent.playRequested) return;
      if (_gaplessEnabled &&
          _audioService.player.state.playlist.items.length <= 1) {
        await _refreshGaplessNextNow();
      }
      if (_disposed || !isCurrent() || !_playbackIntent.playRequested) return;
      await _audioService.player.play();
      if (_disposed || !isCurrent() || !_playbackIntent.playRequested) return;
      _isPlaying = true;
      PlaybackTracker().resumeTracking();
      notifyListeners();
    });
  }

  Future<void> pause() async {
    if (_disposed) return;
    _playbackIntent.pause();
    final request = _playbackOperation.revision;
    await _playbackOperation.run(request, (isCurrent) async {
      if (_disposed || _playbackIntent.playRequested) return;
      await _audioService.player.pause();
      if (_disposed || !isCurrent() || _playbackIntent.playRequested) return;
      _isPlaying = false;
      PlaybackTracker().pauseTracking();
      notifyListeners();
    });
  }

  Future<void> stop() async {
    if (_disposed) return;
    _dynamicColorRevision++;
    _playbackIntent.pause();
    final request = _playbackOperation.begin();
    _playbackPreparing = false;
    _preloadedPath = null;
    _isPlaying = false;
    PlaybackTracker().stopTracking();
    await _playbackOperation.run(request, (isCurrent) async {
      await _audioService.player.stop();
      if (_disposed || !isCurrent()) return;
      final oldPath = _currentSong?.normalizedPath;
      _currentSong = null;
      if (oldPath != null && !_visibleCoverPaths.contains(oldPath)) {
        _evictableCoverPaths.add(oldPath);
        _scheduleCoverEviction();
      }
      _currentSongIndex = -1;
      _playingPlaylist = null;
      _playingSongIndex = -1;
      _isUsingQueue = false;
      _currentPlayingQueue = null;
      _currentPlayingQueueFilePaths = null;
      _currentQueueIndex = -1;
      _currentPosition = Duration.zero;
      _totalDuration = Duration.zero;
      _lyricsHandler.clearLyrics();
      if (_disposed || !isCurrent()) return;
      await savePlaybackState();
      if (!_disposed && isCurrent()) notifyListeners();
    });
  }

  Future<void> setPitch(double pitch) async {
    if (pitch < 0.5 || pitch > 1.5) return;
    _currentPitch = pitch;
    await _audioService.player.setPitch(pitch);
    await _saveAudioControlSettings();
    notifyListeners(); // 通知 UI 更新
  }

  Future<void> setPlaybackRate(double rate) async {
    if (rate < 0.5 || rate > 2.0) return;
    _currentPlaybackRate = rate;
    await _audioService.player.setRate(rate);
    await _saveAudioControlSettings();
    notifyListeners(); // 通知 UI 更新
  }

  Future<void> setEqualizerBand(int index, double gain) async {
    if (index < 0 || index >= _equalizerGains.length) return;
    _equalizerGains[index] = _sanitizeEqualizerGain(gain);
    _equalizerPresetName = '自定义';
    _equalizerApplyTimer?.cancel();
    _equalizerApplyTimer = Timer(const Duration(milliseconds: 160), () {
      _applyEqualizer();
    });
    _scheduleAudioControlSave();
    notifyListeners();
  }

  Future<void> commitEqualizerBand(int index, double gain) async {
    if (index < 0 || index >= _equalizerGains.length) return;
    _equalizerGains[index] = _sanitizeEqualizerGain(gain);
    _equalizerPresetName = '自定义';
    _equalizerApplyTimer?.cancel();
    await _applyEqualizer();
    await _saveAudioControlSettings();
    notifyListeners();
  }

  Future<void> applyEqualizerPreset(EqualizerPreset preset) async {
    if (preset.gains.length != equalizerFrequencies.length) return;
    _equalizerPresetName = preset.name;
    _equalizerGains = preset.gains
        .map((gain) => _sanitizeEqualizerGain(gain))
        .toList();
    await _applyEqualizer();
    await _saveAudioControlSettings();
    notifyListeners();
  }

  Future<void> resetAudioControls() async {
    _currentPitch = defaultPitch;
    _currentPlaybackRate = defaultPlaybackRate;
    _equalizerPresetName = '默认';
    _equalizerGains = List<double>.filled(equalizerFrequencies.length, 0.0);
    await _audioService.player.setPitch(_currentPitch);
    await _audioService.player.setRate(_currentPlaybackRate);
    await _applyEqualizer();
    // 重置所有音效
    for (final id in _enabledEffects.toList()) {
      await _applyEffect(id, false);
    }
    _enabledEffects.clear();
    await _saveAudioControlSettings();
    notifyListeners();
  }

  // --- 音效开关管理 ---

  Future<void> toggleEffect(String id, bool enabled) async {
    if (enabled) {
      if (id == 'vocalBoost' && _enabledEffects.contains('vocalRemover')) {
        _enabledEffects.remove('vocalRemover');
        await _applyEffect('vocalRemover', false);
      } else if (id == 'vocalRemover' &&
          _enabledEffects.contains('vocalBoost')) {
        _enabledEffects.remove('vocalBoost');
        await _applyEffect('vocalBoost', false);
      }
      _enabledEffects.add(id);
    } else {
      _enabledEffects.remove(id);
    }
    await _applyEffect(id, enabled);
    await _saveAudioControlSettings();
    notifyListeners();
  }

  Future<void> setArnndnModelPath(String? path) async {
    _arnndnModelPath = path;
    await _saveAudioControlSettings();
  }

  void showNotification(String message) {
    _notificationService.info(message);
  }

  Future<void> _applyEffect(String id, bool enabled) async {
    final player = _audioService.player;
    try {
      switch (id) {
        case 'crossfeed':
          await player.updateAudioEffects(
            (e) => e.updateCrossfeed(
              (m) => m.copyWith(enabled: enabled, strength: 0.4, range: 0.5),
            ),
          );
        case 'earwax':
          await player.updateAudioEffects(
            (e) => e.updateCrossfeed(
              (m) => m.copyWith(enabled: enabled, strength: 0.3),
            ),
          );
        case 'widerStereo':
          await player.updateAudioEffects((e) {
            var r = e.updateExtrastereo(
              (m) => m.copyWith(enabled: enabled, m: 1.2),
            );
            r = r.updateStereowiden(
              (m) => m.copyWith(enabled: enabled, delay: 15, drymix: 0.8),
            );
            return r;
          });
        case 'haas':
          await player.updateAudioEffects(
            (e) => e.updateHaas(
              (m) => m.copyWith(
                enabled: enabled,
                level_in: 0.8,
                level_out: 0.8,
                side_gain: 0.35,
                middle_source: HaasSource.mid,
              ),
            ),
          );
        case 'vocalBoost':
          await player.updateAudioEffects(
            (e) => e.updateStereotools(
              (m) => m.copyWith(enabled: enabled, mlev: 1.4, slev: 0.8),
            ),
          );
        case 'vocalRemover':
          await player.updateAudioEffects(
            (e) => e.updateStereotools(
              (m) => m.copyWith(enabled: enabled, mlev: 0.15, slev: 1.1),
            ),
          );
        case 'acompressor':
          await player.updateAudioEffects(
            (e) => e.updateAcompressor((m) => m.copyWith(enabled: enabled)),
          );
        case 'softClip':
          await player.updateAudioEffects((e) {
            var r = e.updateAlimiter(
              (m) => m.copyWith(enabled: enabled, limit: 0.95),
            );
            r = r.updateAsoftclip((m) => m.copyWith(enabled: enabled));
            return r;
          });
        case 'deNoise':
          await player.updateAudioEffects((e) {
            var r = e.updateAgate(
              (m) => m.copyWith(enabled: enabled, threshold: 0.04),
            );
            r = r.updateAfftdn((m) => m.copyWith(enabled: enabled));
            return r;
          });
        case 'virtualbass':
          await player.updateAudioEffects(
            (e) => e.updateVirtualbass((m) => m.copyWith(enabled: enabled)),
          );
        case 'subboost':
          await player.updateAudioEffects((e) {
            var r = e.updateAsubboost(
              (m) => m.copyWith(enabled: enabled, dry: 0.7, wet: 0.5),
            );
            r = r.updateBass((m) => m.copyWith(enabled: enabled, g: 3));
            return r;
          });
        case 'crystalizer':
          await player.updateAudioEffects((e) {
            var r = e.updateCrystalizer((m) => m.copyWith(enabled: enabled));
            r = r.updateTreble((m) => m.copyWith(enabled: enabled, g: 2));
            return r;
          });
        case 'tilt':
          await player.updateAudioEffects((e) {
            var r = e.updateAtilt((m) => m.copyWith(enabled: enabled));
            r = r.updateTiltshelf((m) => m.copyWith(enabled: enabled));
            return r;
          });
        case 'vinyl':
          await player.updateAudioEffects((e) {
            var r = e.updateAemphasis((m) => m.copyWith(enabled: false));
            r = r.updateAcrusher((m) => m.copyWith(enabled: false));
            r = r.updateAtilt((m) => m.copyWith(enabled: false));

            r = r.updateHighpass(
              (m) => m.copyWith(enabled: enabled, frequency: 150),
            );
            r = r.updateLowpass(
              (m) => m.copyWith(enabled: enabled, frequency: 7500),
            );

            return r;
          });
        case 'exciter':
          await player.updateAudioEffects(
            (e) => e.updateAexciter((m) => m.copyWith(enabled: enabled)),
          );
        case 'echo':
          await player.updateAudioEffects(
            (e) => e.updateAecho(
              (m) => m.copyWith(
                enabled: enabled,
                in_gain: 0.8,
                out_gain: 0.5,
                delays: '80|160',
                decays: '0.35|0.15',
              ),
            ),
          );
        case 'deesser':
          await player.updateAudioEffects(
            (e) => e.updateDeesser((m) => m.copyWith(enabled: enabled)),
          );
        case 'declip':
          await player.updateAudioEffects(
            (e) => e.updateAdeclip((m) => m.copyWith(enabled: enabled)),
          );
        case 'arnndn':
          if (_arnndnModelPath != null) {
            await player.updateAudioEffects(
              (e) => e.copyWith(
                arnndn: ArnndnSettings(
                  enabled: enabled,
                  model: _arnndnModelPath!,
                ),
              ),
            );
          }
      }
    } catch (e) {
      //
    }
  }

  // 用于无缝播放模式下，将下一首预加载到 mpv playlist 中
  String? _peekNextPath() {
    // 独立队列模式
    if (_isUsingQueue &&
        _currentPlayingQueue != null &&
        _currentPlayingQueue!.isNotEmpty) {
      final songCount = _currentPlayingQueue!.length;
      final currentIndex = _currentQueueIndex;

      int nextIndex;

      if (_playMode == PlayMode.shuffle) {
        if (_shuffledIndices.length != songCount) return null;
        final int currentShuffledPos = _shuffledIndices.indexOf(currentIndex);
        if (currentShuffledPos == -1) return null;
        // 到达随机列表末尾
        if (currentShuffledPos == _shuffledIndices.length - 1) {
          if (_stopAfterQueue) return null;
          // 循环到随机列表开头
          return _currentPlayingQueueFilePaths![_shuffledIndices[0]];
        }
        nextIndex = _shuffledIndices[currentShuffledPos + 1];
      } else if (_playMode == PlayMode.repeatOne) {
        if (_stopAfterQueue) return null;
        nextIndex = currentIndex;
      } else {
        // 顺序模式
        if (currentIndex == songCount - 1 && _stopAfterQueue) return null;
        nextIndex = (currentIndex + 1) % songCount;
      }

      if (nextIndex >= 0 && nextIndex < _currentPlayingQueueFilePaths!.length) {
        return _currentPlayingQueueFilePaths![nextIndex];
      }
      return null;
    }

    // 歌单模式
    if (_playingPlaylist == null || _playingPlaylist!.songFilePaths.isEmpty) {
      return null;
    }

    final songCount = _playingPlaylist!.songFilePaths.length;
    final currentIndex = _playingSongIndex;

    int nextIndex;

    if (_playMode == PlayMode.shuffle) {
      if (_shuffledIndices.length != songCount) return null;
      final int currentShuffledPos = _shuffledIndices.indexOf(currentIndex);
      if (currentShuffledPos == -1) return null;
      if (currentShuffledPos == _shuffledIndices.length - 1) {
        if (_stopAfterQueue) return null;
        return _playingPlaylist!.songFilePaths[_shuffledIndices[0]];
      }
      nextIndex = _shuffledIndices[currentShuffledPos + 1];
    } else if (_playMode == PlayMode.repeatOne) {
      if (_stopAfterQueue) return null;
      nextIndex = currentIndex;
    } else {
      if (currentIndex == songCount - 1 && _stopAfterQueue) return null;
      nextIndex = (currentIndex + 1) % songCount;
    }

    if (nextIndex >= 0 && nextIndex < _playingPlaylist!.songFilePaths.length) {
      return _playingPlaylist!.songFilePaths[nextIndex];
    }
    return null;
  }

  /// 计算下一首的索引（不修改状态），供 _handleGaplessTransition 使用
  int _peekNextIndex() {
    final paths = _isUsingQueue
        ? _currentPlayingQueueFilePaths
        : _playingPlaylist?.songFilePaths;
    return nextGaplessIndex(
      _isUsingQueue ? _currentQueueIndex : _playingSongIndex,
      paths?.length ?? 0,
      shuffleOrder: _playMode == PlayMode.shuffle ? _shuffledIndices : null,
      repeatOne: _playMode == PlayMode.repeatOne,
    );
  }

  void updateGaplessMode(bool enabled) {
    if (_disposed) return;
    _gaplessEnabled = enabled;
    if (enabled) {
      _audioService.enableGapless();
      _refreshGaplessNext();
    } else {
      _audioService.disableGapless();
      _refreshGaplessNext(clear: true);
    }
    notifyListeners();
  }

  void _refreshGaplessNext({bool clear = false}) {
    if (!_hasOpenedMedia || (!_gaplessEnabled && !clear)) return;
    final request = _playbackOperation.revision;
    unawaited(
      _playbackOperation.run(request, (isCurrent) async {
        if (isCurrent()) await _refreshGaplessNextNow();
      }),
    );
  }

  Future<void> _refreshGaplessNextNow() async {
    if (!_hasOpenedMedia) return;
    // index 1 is already audible: never remove it as an old preload. Its
    // playlist event will advance the logical cursor and trim index 0.
    final request = _playbackOperation.revision;
    final next = _gaplessEnabled ? _peekNextPath() : null;
    bool active() =>
        _hasOpenedMedia &&
        _playbackOperation.isCurrent(request) &&
        _audioService.player.state.playlist.index == 0 &&
        (_gaplessEnabled ? _peekNextPath() : null) == next;
    if (!active()) return;
    await _audioService.replaceNext(next, shouldContinue: active);
    if (active()) _preloadedPath = next;
  }

  @visibleForTesting
  Future<void> waitForPlaybackOperationsForTesting() =>
      _playbackOperation.run(_playbackOperation.revision, (_) async {});

  @visibleForTesting
  Future<void> handleGaplessTransitionForTesting() =>
      _handleGaplessTransition();

  bool get _isQueueBoundary {
    final paths = _isUsingQueue
        ? _currentPlayingQueueFilePaths
        : _playingPlaylist?.songFilePaths;
    final index = _isUsingQueue ? _currentQueueIndex : _playingSongIndex;
    if (paths == null || paths.isEmpty || index < 0) return false;
    if (_playMode == PlayMode.repeatOne) return true;
    if (_playMode == PlayMode.shuffle) {
      return _shuffledIndices.isNotEmpty &&
          _shuffledIndices.indexOf(index) == _shuffledIndices.length - 1;
    }
    return index == paths.length - 1;
  }

  Future<void> _handleGaplessTransition() async {
    // An index-1 transition may already be audible after gapless is disabled.
    // Reconcile it once, while the later preload remains conditional below.
    if (!_hasOpenedMedia || _isGaplessTransitioning) return;
    final playlist = _playingPlaylist;
    final paths = _isUsingQueue
        ? _currentPlayingQueueFilePaths
        : _playingPlaylist?.songFilePaths;
    final previousIndex = _isUsingQueue
        ? _currentQueueIndex
        : _playingSongIndex;
    final native = _audioService.player.state.playlist;
    final preload = _preloadedPath;
    if (paths == null ||
        previousIndex < 0 ||
        previousIndex >= paths.length ||
        native.index != 1 ||
        native.items.length != 2 ||
        preload == null)
      return;
    final from = _playingIdentity(native.items.first.uri);
    final to = _playingIdentity(native.items.last.uri);
    if (from != _playingIdentity(paths[previousIndex]) ||
        from != _playingIdentity(_currentSong!.filePath) ||
        to != _playingIdentity(preload))
      return;
    // A list edit can change the predicted successor after mpv has already
    // entered the old preload. Commit the native item's actual identity.
    var nextIndex = _peekNextIndex();
    if (nextIndex < 0 ||
        nextIndex >= paths.length ||
        _playingIdentity(paths[nextIndex]) != to) {
      nextIndex = paths.indexWhere((path) => _playingIdentity(path) == to);
      if (nextIndex < 0) return;
    }
    final path = paths[nextIndex];
    _dynamicColorRevision++;
    final pauseAtBoundary = _stopAfterQueue && _isQueueBoundary;
    if (pauseAtBoundary) _playbackIntent.pause();
    final request = _playbackOperation.begin();
    _gaplessRequest = request;
    _openedRequest = request;
    _preloadedPath = null;
    final startsNewShuffleCycle =
        _playMode == PlayMode.shuffle &&
        _shuffledIndices.isNotEmpty &&
        _shuffledIndices.indexOf(previousIndex) == _shuffledIndices.length - 1;
    if (startsNewShuffleCycle) {
      _generateShuffledIndices(count: paths.length);
      _shuffledIndices.remove(nextIndex);
      _shuffledIndices.insert(0, nextIndex);
    }
    // mpv has already switched to this item. Advance the logical cursor before
    // waiting for metadata so a manual NEXT now advances from B to C, not A to B.
    final usedQueue = _isUsingQueue;
    if (usedQueue) {
      _currentQueueIndex = nextIndex;
    } else {
      _playingSongIndex = nextIndex;
    }
    bool active() {
      if (_disposed ||
          !_playbackOperation.isCurrent(request) ||
          !identical(playlist, _playingPlaylist))
        return false;
      final queue = _isUsingQueue
          ? _currentPlayingQueueFilePaths
          : playlist?.songFilePaths;
      final cursor = _isUsingQueue ? _currentQueueIndex : _playingSongIndex;
      return queue != null &&
          cursor >= 0 &&
          cursor < queue.length &&
          _playingIdentity(queue[cursor]) == to;
    }

    bool stillEntered() =>
        active() && _audioService.player.state.playlist == native;
    try {
      if (pauseAtBoundary) {
        await _playbackOperation.run(request, (_) async {
          if (!stillEntered() || _playbackIntent.playRequested) return;
          // A native transition may beat removal of the final preload. Keep
          // native/logical identity aligned, but stop output at this boundary.
          await _audioService.player.pause();
          if (!stillEntered()) return;
          _isPlaying = false;
        });
        if (!stillEntered()) return;
      }
      // Slow artwork/metadata reads must not block stop or a manual selection.
      final song = await _prepareSongForPlayback(path);
      if (!stillEntered()) return;
      await _playbackOperation.run(request, (_) async {
        if (!stillEntered()) return;
        await _audioService.player.setMediaSession(
          MediaSession(
            appName: 'MyuneMusic',
            title: song.title,
            artist: song.artist,
            album: song.album,
            artwork: _sessionArtwork(song.albumArt),
            autoApplyPlaylistNavigation: false,
          ),
        );
        if (!stillEntered()) return;
        final oldPath = _currentSong?.normalizedPath;
        _currentSong = song;
        _evictableCoverPaths.remove(song.normalizedPath);
        if (oldPath != null &&
            oldPath != song.normalizedPath &&
            !_visibleCoverPaths.contains(oldPath)) {
          _evictableCoverPaths.add(oldPath);
          _scheduleCoverEviction();
        }
        _lyricsHandler.clearLyrics();
        if (!stillEntered()) return;
        unawaited(_lyricsHandler.loadLyricsForSong(song.filePath));
        unawaited(extractAndApplyDynamicColor(song.albumArt));
        PlaybackTracker().startTracking(song);
        if (!_playbackIntent.playRequested) PlaybackTracker().pauseTracking();
        if (!stillEntered()) return;
        await _audioService.removeFirst();
        if (!active()) return;
        final next = _peekNextPath();
        if (_gaplessEnabled && _playbackIntent.playRequested && next != null) {
          // removeFirst has already trimmed the native list. Append directly:
          // the asynchronously published PlayerState may still report index 1.
          await _audioService.player.add(
            Media(RemoteMediaRegistry.normalizePlayablePath(next)),
          );
          if (active()) _preloadedPath = next;
        }
        if (!active()) return;
        await savePlaybackState();
        if (active()) notifyListeners();
      });
    } catch (error) {
      if (!_disposed && _playbackOperation.isCurrent(request)) {
        unawaited(_writeErrorToLog('无缝切歌失败', error));
      }
    } finally {
      if (_gaplessRequest == request) _gaplessRequest = null;
    }
  }

  // 根据播放模式播放下一首
  Future<void> _playNextLogic({bool automatic = false}) async {
    // 独立队列
    if (_isUsingQueue &&
        _currentPlayingQueue != null &&
        _currentPlayingQueue!.isNotEmpty) {
      int nextIndex;
      final songCount = _currentPlayingQueue!.length;
      final currentIndex = _currentQueueIndex;

      if (_playMode == PlayMode.shuffle) {
        // 只有在随机索引列表为空或者长度不匹配时才重新生成
        if (_shuffledIndices.length != songCount) {
          _generateShuffledIndices(count: songCount);
        }

        int currentShuffledPos = _shuffledIndices.indexOf(currentIndex);
        // 如果当前歌曲不在随机列表中（异常情况）
        if (currentShuffledPos == -1) {
          // 重新生成随机列表
          _generateShuffledIndices(count: songCount);
          currentShuffledPos = -1; // 从新的随机列表的第一首开始
        }
        // 如果已经播放到列表末尾
        else if (currentShuffledPos == _shuffledIndices.length - 1) {
          //
          if (_stopAfterQueue && automatic) {
            return;
          }
          // 播放完一轮后重新生成随机列表
          _generateShuffledIndices(count: songCount);
          currentShuffledPos = -1; // 从新的随机列表的第一首开始
        }

        nextIndex =
            _shuffledIndices[(currentShuffledPos + 1) %
                _shuffledIndices.length];
      } else if (_playMode == PlayMode.repeatOne && automatic) {
        if (_stopAfterQueue) {
          return;
        }
        // 只有在自动播放且为单曲循环模式时才重复播放当前歌曲
        nextIndex = currentIndex;
      } else {
        if (currentIndex == songCount - 1 && _stopAfterQueue && automatic) {
          return;
        }
        // 顺序播放或其他情况（包括手动点击下一首）
        nextIndex = (currentIndex + 1) % songCount;
      }

      _currentQueueIndex = nextIndex; // 更新队列索引
      await _startPlaybackNow();
      return;
    }

    // 否则按原来的逻辑播放
    if (_playingPlaylist == null || _playingPlaylist!.songFilePaths.isEmpty) {
      await stop();
      return;
    }

    int nextIndex;
    final songCount = _playingPlaylist!.songFilePaths.length;
    final currentIndex = _playingSongIndex;

    if (_playMode == PlayMode.shuffle) {
      // 只有在随机索引列表为空或者长度不匹配时才重新生成
      if (_shuffledIndices.length != songCount) {
        _generateShuffledIndices(count: songCount);
      }

      int currentShuffledPos = _shuffledIndices.indexOf(currentIndex);
      // 如果当前歌曲不在随机列表中（异常情况）
      if (currentShuffledPos == -1) {
        // 重新生成随机列表
        _generateShuffledIndices(count: songCount);
        currentShuffledPos = -1; // 从新的随机列表的第一首开始
      }
      // 如果已经播放到列表末尾
      else if (currentShuffledPos == _shuffledIndices.length - 1) {
        if (_stopAfterQueue && automatic) {
          return; // 不再播放下一首
        }
        // 播放完一轮后重新生成随机列表
        _generateShuffledIndices(count: songCount);
        currentShuffledPos = -1; // 从新的随机列表的第一首开始
      }
      // // 有10%的概率重新生成随机列表
      // else if (_random.nextDouble() < 0.1) {
      //   _generateShuffledIndices(count: songCount);
      //   currentShuffledPos = -1; // 从新的随机列表的第一首开始
      // }

      nextIndex =
          _shuffledIndices[(currentShuffledPos + 1) % _shuffledIndices.length];
    } else if (_playMode == PlayMode.repeatOne && automatic) {
      if (_stopAfterQueue) {
        return; // 不再播放下一首
      }
      // 只有在自动播放且为单曲循环模式时才重复播放当前歌曲
      nextIndex = currentIndex;
    } else {
      if (currentIndex == songCount - 1 && _stopAfterQueue && automatic) {
        return; // 不再播放下一首
      }
      // 顺序播放或其他情况（包括手动点击下一首）
      nextIndex = (currentIndex + 1) % songCount;
    }

    _playingSongIndex = nextIndex; // 更新播放索引
    await _startPlaybackNow();
  }

  Future<void> playNext() async {
    await _playNextLogic();
  }

  // 播放上一首
  Future<void> playPrevious() async {
    // 独立队列
    if (_isUsingQueue &&
        _currentPlayingQueue != null &&
        _currentPlayingQueue!.isNotEmpty) {
      int prevIndex;
      final songCount = _currentPlayingQueue!.length;
      final currentIndex = _currentQueueIndex;

      // 根据不同的播放模式计算上一首的索引
      if (_playMode == PlayMode.shuffle) {
        // 随机模式下，在随机索引列表中找到上一个位置
        if (_shuffledIndices.length != songCount) {
          _generateShuffledIndices(count: songCount);
        }

        int currentShuffledPos = _shuffledIndices.indexOf(currentIndex);
        if (currentShuffledPos == -1 || currentShuffledPos == 0) {
          // 如果当前歌曲不在随机列表中，或已经是第一首，则跳到随机列表的最后一首
          currentShuffledPos = _shuffledIndices.length;
        }
        prevIndex =
            _shuffledIndices[(currentShuffledPos - 1) %
                _shuffledIndices.length];
      } else {
        // 顺序播放或其他情况（包括手动点击上一首）
        // `+ songCount` 是为了防止 `currentIndex` 为 0 时出现负数
        prevIndex = (currentIndex - 1 + songCount) % songCount;
      }

      // 更新队列索引
      _currentQueueIndex = prevIndex;
      await _startPlaybackNow();
      return;
    }

    if (_playingPlaylist == null || _playingPlaylist!.songFilePaths.isEmpty) {
      return;
    }

    int prevIndex;
    final songCount = _playingPlaylist!.songFilePaths.length;
    final currentIndex = _playingSongIndex;

    // 根据不同的播放模式计算上一首的索引
    if (_playMode == PlayMode.shuffle) {
      // 随机模式下，在随机索引列表中找到上一个位置
      if (_shuffledIndices.length != songCount) {
        _generateShuffledIndices(count: songCount);
      }

      int currentShuffledPos = _shuffledIndices.indexOf(currentIndex);
      if (currentShuffledPos == -1 || currentShuffledPos == 0) {
        // 如果当前歌曲不在随机列表中，或已经是第一首，则跳到随机列表的最后一首
        currentShuffledPos = _shuffledIndices.length;
      }
      prevIndex =
          _shuffledIndices[(currentShuffledPos - 1) % _shuffledIndices.length];
    } else {
      // 顺序播放或其他情况（包括手动点击上一首）
      // `+ songCount` 是为了防止 `currentIndex` 为 0 时出现负数
      prevIndex = (currentIndex - 1 + songCount) % songCount;
    }

    // 更新播放索引
    _playingSongIndex = prevIndex;
    await _startPlaybackNow();
  }

  // 这个方法专门用于播放抽屉内的点击事件
  Future<void> playSongFromQueue(int index) async {
    if (_isUsingQueue) {
      // 队列模式下：播放队列中的歌曲
      if (_currentPlayingQueue == null ||
          index < 0 ||
          index >= _currentPlayingQueue!.length) {
        return;
      }

      _currentQueueIndex = index;

      if (_playMode == PlayMode.shuffle) {
        final count = _currentPlayingQueue!.length;
        _generateShuffledIndices(count: count);
        _shuffledIndices.remove(index);
        _shuffledIndices.insert(0, index);
      }

      await _startPlaybackNow();
    } else {
      // 歌单模式下：播放当前播放列表中的歌曲
      if (_playingPlaylist == null ||
          _playingPlaylist!.songs == null ||
          index < 0 ||
          index >= _playingPlaylist!.songs!.length) {
        return;
      }

      _playingSongIndex = index;

      if (_playMode == PlayMode.shuffle) {
        final count = _playingPlaylist!.songFilePaths.length;
        _generateShuffledIndices(count: count);
        _shuffledIndices.remove(index);
        _shuffledIndices.insert(0, index);
      }

      await _startPlaybackNow();
    }
  }

  // 切换播放模式
  void togglePlayMode() {
    switch (_playMode) {
      case PlayMode.sequence:
        _playMode = PlayMode.shuffle;
        _generateShuffledIndices();
        break;
      case PlayMode.shuffle:
        _playMode = PlayMode.repeatOne;
        break;
      case PlayMode.repeatOne:
        _playMode = PlayMode.sequence;
        break;
    }
    _savePlayMode(); // 保存当前模式
    _refreshGaplessNext();
    notifyListeners();
  }

  // 生成随机播放索引列表
  void _generateShuffledIndices({int? count}) {
    // 如果调用时没有传入 count (值为 null)，则使用旧的逻辑，以 _currentPlaylistSongs 的长度为准。
    // 如果传入了 count，则使用传入的 count。
    final int listSize =
        count ??
        (_isUsingQueue
            ? _currentPlayingQueue?.length ?? 0
            : _playingPlaylist?.songFilePaths.length ?? 0);

    _shuffledIndices = List.generate(listSize, (i) => i);
    _shuffledIndices.shuffle(_random);
  }

  Future<void> _savePlayMode() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_playModeKey, _playMode.index);
  }

  Future<void> loadPlayMode() async {
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getInt(_playModeKey);
    if (index != null && index >= 0 && index < PlayMode.values.length) {
      _playMode = PlayMode.values[index];
      notifyListeners(); // 确保 UI 更新
    }
  }

  void _initQueueFromCurrentPlaylist() {
    if (_playingPlaylist != null && _playingPlaylist!.songs != null) {
      _currentPlayingQueue = List<Song>.from(_playingPlaylist!.songs!);
      _currentPlayingQueueFilePaths = List<String>.from(
        _playingPlaylist!.songFilePaths,
      );
      _currentQueueIndex = _playingSongIndex;
      _isUsingQueue = true;
    }
  }

  // 批量添加歌曲到当前播放队列
  Future<void> addSongsToPlayingQueue(List<Song> songs) async {
    if (songs.isEmpty) return;
    // 与 playFromDynamicList 一致，兼容裸媒体标识。
    final playable = songs
        .map(RemoteMediaRegistry.normalizeSong)
        .toList(growable: false);

    // 如果没有正在播放的歌单，创建一个临时播放列表
    if (_playingPlaylist == null) {
      await playFromDynamicList(playable, 0);
      _notificationService.info('已添加 ${playable.length} 首歌曲到播放队列');
      return;
    }

    await _ensurePlaylistSongs(_playingPlaylist!);

    // 初始化
    if (!_isUsingQueue) {
      _initQueueFromCurrentPlaylist();
    }

    int addedCount = 0;
    int skippedCount = 0;

    for (final song in playable) {
      // 检查歌曲是否已经在队列中
      if (!_currentPlayingQueue!.any(
        (s) => _playingIdentity(s.filePath) == _playingIdentity(song.filePath),
      )) {
        // 将歌曲添加到队列的末尾
        _currentPlayingQueue!.add(song);
        _currentPlayingQueueFilePaths!.add(song.filePath);
        addedCount++;
      } else {
        skippedCount++;
      }
    }

    // 如果当前是随机播放模式，重新生成随机列表
    if (_playMode == PlayMode.shuffle) {
      _generateShuffledIndices(count: _currentPlayingQueue!.length);
    }

    String message = '';
    if (addedCount > 0) {
      message += '已添加 $addedCount 首歌曲到播放队列';
    }
    if (skippedCount > 0) {
      if (message.isNotEmpty) message += '，';
      message += '跳过 $skippedCount 首已在队列中的歌曲';
    }

    if (message.isNotEmpty) {
      _notificationService.info(message);
    }

    _refreshGaplessNext();
    await savePlaybackState();

    notifyListeners();
  }

  // 添加歌曲到当前播放队列
  Future<void> addToPlayingQueue(Song song) async {
    await addSongsToPlayingQueue([song]);
  }

  // 添加歌曲到当前播放队列的下一首位置
  Future<void> addToPlayingQueueNext(Song song) async {
    // 如果没有正在播放的歌单，创建一个临时播放列表，只有这首歌
    if (_playingPlaylist == null) {
      await playFromDynamicList([song], 0);
      _notificationService.info('已将歌曲设置为下一首：${song.title}');
      return;
    }

    await _ensurePlaylistSongs(_playingPlaylist!);

    // 初始化
    if (!_isUsingQueue) {
      _initQueueFromCurrentPlaylist();
    }

    song = RemoteMediaRegistry.normalizeSong(song);
    final edit = moveQueueItemNext<Song>(
      _currentPlayingQueue!,
      _currentQueueIndex,
      song,
      (item) => _playingIdentity(item.filePath),
    );
    if (!edit.changed) {
      _notificationService.info('这首歌曲正在播放');
      return;
    }
    _currentPlayingQueue = edit.items;
    _currentPlayingQueueFilePaths = edit.items
        .map((item) => item.filePath)
        .toList();
    _currentQueueIndex = edit.currentIndex;
    final nextIndex = edit.nextIndex;

    // 随机模式的处理
    if (_playMode == PlayMode.shuffle) {
      // 重新生成随机列表，但需要确保新添加的歌曲作为下一首播放
      _generateShuffledIndices(count: _currentPlayingQueue!.length);

      // 找到新歌曲在随机列表中的位置
      final int newSongRandomIndex = _shuffledIndices.indexOf(nextIndex);

      // 如果新歌曲不在预期位置，调整随机列表
      if (newSongRandomIndex !=
          _shuffledIndices.indexOf(_currentQueueIndex) + 1) {
        // 移除新歌曲的索引
        _shuffledIndices.remove(nextIndex);
        // 在当前播放歌曲索引之后插入新歌曲索引
        final int currentSongRandomPos = _shuffledIndices.indexOf(
          _currentQueueIndex,
        );
        if (currentSongRandomPos >= 0) {
          _shuffledIndices.insert(currentSongRandomPos + 1, nextIndex);
        } else {
          // 如果当前歌曲不在随机列表中，添加到开头
          _shuffledIndices.insert(0, nextIndex);
        }
      }
    }

    _notificationService.info('已将歌曲设置为下一首：${song.title}');

    _refreshGaplessNext();
    await savePlaybackState();

    notifyListeners();
  }

  // --- 歌曲播放 ---

  // 播放指定索引的歌曲
  Future<void> playSongAtIndex(int index) async {
    if (_selectedIndex < 0 ||
        _selectedIndex >= _playlists.length ||
        index < 0 ||
        index >= _currentPlaylistSongs.length)
      return;

    _isUsingQueue = false;
    _currentPlayingQueue = null;
    _currentPlayingQueueFilePaths = null;
    _currentQueueIndex = -1;

    // 更新播放上下文
    _playingPlaylist = _playlists[_selectedIndex];
    _playingSongIndex = index;

    if (_playMode == PlayMode.shuffle) {
      final count = _playingPlaylist!.songFilePaths.length;
      _generateShuffledIndices(count: count);
      _shuffledIndices.remove(index);
      _shuffledIndices.insert(0, index);
    }

    await _startPlaybackNow();
  }

  Future<void> _startPlaybackNow() async {
    _dynamicColorRevision++;
    final request = _playbackOperation.begin();
    _playbackPreparing = true;
    _playbackIntent.play();
    final paths = _isUsingQueue
        ? _currentPlayingQueueFilePaths
        : _playingPlaylist?.songFilePaths;
    final index = _isUsingQueue ? _currentQueueIndex : _playingSongIndex;
    if (paths == null || index < 0 || index >= paths.length) {
      _playbackPreparing = false;
      return;
    }
    final songFilePath = paths[index];

    try {
      final songToPlay = await _prepareSongForPlayback(songFilePath);
      if (_disposed || !_playbackOperation.isCurrent(request)) return;
      await _playbackOperation.run(request, (isCurrent) async {
        bool active() => !_disposed && isCurrent();
        if (!active()) return;
        await _audioService.player.setMediaSession(
          MediaSession(
            appName: 'MyuneMusic',
            title: songToPlay.title,
            artist: songToPlay.artist,
            album: songToPlay.album,
            artwork: _sessionArtwork(songToPlay.albumArt),
            autoApplyPlaylistNavigation: false,
          ),
        );
        if (!active()) return;
        final preload = _gaplessEnabled ? _peekNextPath() : null;
        if (_gaplessEnabled) {
          await _audioService.playSongGapless(
            songFilePath,
            nextPath: preload,
            pitch: _currentPitch,
            rate: _currentPlaybackRate,
            eqGains: _equalizerGains,
            eqFrequencies: equalizerFrequencies,
            exclusiveMode: _isExclusiveModeEnabled,
            shouldContinue: active,
            shouldPlay: () => _playbackIntent.playRequested,
          );
        } else {
          await _audioService.playSong(
            songFilePath,
            pitch: _currentPitch,
            rate: _currentPlaybackRate,
            eqGains: _equalizerGains,
            eqFrequencies: equalizerFrequencies,
            exclusiveMode: _isExclusiveModeEnabled,
            shouldContinue: active,
            shouldPlay: () => _playbackIntent.playRequested,
          );
        }
        if (!active()) return;
        final oldSongPath = _currentSong?.normalizedPath;
        _currentSong = songToPlay;
        _openedRequest = request;
        _preloadedPath = preload;
        _isPlaying =
            _playbackIntent.playRequested && _audioService.player.state.playing;
        // The queue can be reordered while metadata/native open is pending.
        // Align to the committed path before saving or choosing its successor.
        final currentPaths = _isUsingQueue
            ? _currentPlayingQueueFilePaths
            : _playingPlaylist?.songFilePaths;
        if (currentPaths != null) {
          final previousIndex = _isUsingQueue
              ? _currentQueueIndex
              : _playingSongIndex;
          final alignedIndex = reconcilePlayingIndex(
            currentPaths,
            songToPlay.filePath,
            previousIndex,
            identityOf: _playingIdentity,
          );
          if (_isUsingQueue) {
            _currentQueueIndex = alignedIndex;
          } else {
            _playingSongIndex = alignedIndex;
          }
          if (alignedIndex != previousIndex && _playMode == PlayMode.shuffle) {
            _generateShuffledIndices(count: currentPaths.length);
          }
          if (preload != (_gaplessEnabled ? _peekNextPath() : null)) {
            _refreshGaplessNext(clear: !_gaplessEnabled);
          }
        }
        _evictableCoverPaths.remove(songToPlay.normalizedPath);
        if (oldSongPath != null &&
            oldSongPath != songToPlay.normalizedPath &&
            !_visibleCoverPaths.contains(oldSongPath)) {
          _evictableCoverPaths.add(oldSongPath);
          _scheduleCoverEviction();
        }
        _lyricsHandler.clearLyrics();
        if (!active()) return;
        unawaited(_lyricsHandler.loadLyricsForSong(songToPlay.filePath));
        unawaited(extractAndApplyDynamicColor(songToPlay.albumArt));
        PlaybackTracker().startTracking(songToPlay);
        if (!_playbackIntent.playRequested) PlaybackTracker().pauseTracking();
        await savePlaybackState();
        if (active()) notifyListeners();
      });
    } catch (error) {
      if (!_disposed && _playbackOperation.isCurrent(request)) {
        _notificationService.error('播放失败：${_songDisplayName(songFilePath)}');
        unawaited(_writeErrorToLog('播放失败', error));
      }
    } finally {
      if (_playbackOperation.isCurrent(request)) _playbackPreparing = false;
    }
  }

  // 启用独占模式
  Future<void> toggleExclusiveMode(bool? value) async {
    if (value == null) return;

    if (value) {
      try {
        await _audioService.player.setAudioExclusive(true);
        _isExclusiveModeEnabled = true;
      } catch (e) {
        _notificationService.error('启用独占模式失败: $e');
        _isExclusiveModeEnabled = false;
      }
    } else {
      try {
        await _audioService.player.setAudioExclusive(false);
        _isExclusiveModeEnabled = false;
      } catch (e) {
        _notificationService.error('禁用独占模式失败: $e');
      }
    }

    notifyListeners();
  }

  // 加载可用的音频设备
  Future<void> _loadDevices() async {
    try {
      // 监听音频设备变化
      _audioService.player.stream.audioDevices.listen((devices) {
        _availableDevices = devices;
        notifyListeners();

        // 如果是第一次获取到设备列表，尝试恢复用户上次的选择
        if (!_hasAttemptedRestore && devices.isNotEmpty) {
          _restoreSavedDevice(devices);
          _hasAttemptedRestore = true; // 标记已执行过恢复
        }
      });

      // 获取当前选择的音频设备
      _audioService.player.stream.audioDevice.listen((device) {
        _selectedDevice = device;
        notifyListeners();
      });

      // 监听音频输出状态：AO 初始化失败且选中设备已从设备列表消失时，回退到自动选择
      _audioService.player.stream.audioOutputState
          .where((state) => state == AudioOutputState.failed)
          .listen((_) {
            if (_settingsProvider.audioDeviceIsAuto) return;
            final selected = _selectedDevice;
            if (selected == null || selected.name == 'auto') return;
            // 结合设备列表判断选中设备是否真的消失
            final stillExists = _audioService.player.state.audioDevices.any(
              (d) => d.name == selected.name,
            );
            if (!stillExists) {
              useAutoDevice();
              _notificationService.info('所选音频设备已移除，已自动切换到默认设备');
            }
          });
    } catch (e) {
      _notificationService.error('加载音频设备时出错: $e');
    }
  }

  // 比对并恢复设备
  Future<void> _restoreSavedDevice(List<Device> devices) async {
    // 如果上次存的是"自动"，或者没有存储记录，则不做操作(默认为auto)
    if (_settingsProvider.audioDeviceIsAuto) {
      // 使用自动音频设备
      await _audioService.player.setAudioDevice(
        const Device(name: 'auto', description: 'Auto'),
      );
      return;
    }

    final String? savedName = _settingsProvider.audioDeviceName;
    final String? savedDesc = _settingsProvider.audioDeviceDesc;

    if (savedName == null) return;

    // 遍历当前可用设备列表进行比对
    // 这里比对name和description，比直接对比对象更安全
    try {
      final matchedDevice = devices.firstWhere((device) {
        return device.name == savedName && device.description == savedDesc;
      });

      await _audioService.player.setAudioDevice(matchedDevice);
      // 不需要手动设 _selectedDevice，stream.audioDevice 会回调更新
    } catch (e) {
      // firstWhere 没找到会抛出异常，说明上次保存的设备当前不可用
      // 此时不做任何操作，保持auto即可
      _notificationService.error('恢复音频设备失败: $e');
      _settingsProvider.setAudioDeviceToAuto();
    }
  }

  // 选择音频设备
  Future<void> selectDevice(Device device) async {
    try {
      await _audioService.player.setAudioDevice(device);
      _selectedDevice = device;
      notifyListeners();

      _settingsProvider.setAudioDevice(device.name, device.description);
    } catch (e) {
      _notificationService.error('设置音频设备失败: $e');
    }
  }

  // 使用自动选择音频设备
  Future<void> useAutoDevice() async {
    try {
      await _audioService.player.setAudioDevice(
        const Device(name: 'auto', description: 'Auto'),
      );
      _selectedDevice = const Device(name: 'auto', description: 'Auto');
      notifyListeners();

      _settingsProvider.setAudioDeviceToAuto();
    } catch (e) {
      _notificationService.error('设置自动音频设备失败: $e');
    }
  }

  // 保存播放状态
  Future<void> savePlaybackState() async {
    final paths = _isUsingQueue
        ? _currentPlayingQueueFilePaths
        : _playingPlaylist?.songFilePaths;
    final index = _isUsingQueue ? _currentQueueIndex : _playingSongIndex;
    if (_currentSong == null ||
        paths == null ||
        index < 0 ||
        index >= paths.length) {
      await _playlistManager.clearPlaybackState();
      await _playlistManager.clearPlaybackQueue();
      return;
    }
    final queue = List<String>.from(paths);
    final state = PlaybackState(
      playlistId: _playingPlaylist?.id,
      songIndex: index,
      usesQueue: _isUsingQueue,
      songPath: queue[index],
      shuffleOrder: List<int>.from(_shuffledIndices),
    );
    await _playlistManager.savePlaybackSnapshot(state, queue);
  }

  Future<void> _restorePlaybackState() async {
    if (_disposed || _playbackOperation.revision != 0) return;
    final request = _playbackOperation.begin();
    bool active() => !_disposed && _playbackOperation.isCurrent(request);
    final state = await _playlistManager.loadPlaybackState();
    final savedQueue = await _playlistManager.loadPlaybackQueue();
    if (state == null || !active()) return;
    final existing = _playlists
        .where((playlist) => playlist.id == state.playlistId)
        .firstOrNull;
    final paths = state.usesQueue || existing == null
        ? List<String>.from(savedQueue ?? const <String>[])
        : List<String>.from(existing.songFilePaths);
    var index = state.songPath == null
        ? state.songIndex
        : paths.indexOf(state.songPath!);
    if (index < 0 || index >= paths.length) return;
    final target =
        existing ??
        Playlist(id: state.playlistId, name: '恢复的播放列表', songFilePaths: paths);
    _playbackPreparing = true;
    try {
      final songs = await Future.wait(paths.map(_parseSongMetadata));
      if (!active()) return;
      final path = paths[index];
      final song = await _prepareSongForPlayback(path);
      if (!active()) return;
      await _playbackOperation.run(request, (isCurrent) async {
        if (!active()) return;
        await _audioService.player.setMediaSession(
          MediaSession(
            appName: 'MyuneMusic',
            title: song.title,
            artist: song.artist,
            album: song.album,
            artwork: _sessionArtwork(song.albumArt),
            autoApplyPlaylistNavigation: false,
          ),
        );
        if (!active()) return;
        if (canCheckAsLocalFile(path) && !await File(path).exists()) return;
        if (!active()) return;
        await _audioService.player.open(
          Media(RemoteMediaRegistry.normalizePlayablePath(path)),
          play: _playbackIntent.playRequested,
        );
        if (!active()) return;
        _playingPlaylist = target;
        _isUsingQueue = state.usesQueue;
        if (state.usesQueue) {
          _currentPlayingQueue = songs;
          _currentPlayingQueueFilePaths = paths;
          _currentQueueIndex = index;
          _playingSongIndex = target.songFilePaths.indexOf(path);
        } else {
          target.songs = songs;
          _playingSongIndex = index;
        }
        _currentSong = song;
        _openedRequest = request;
        _isPlaying =
            _playbackIntent.playRequested && _audioService.player.state.playing;
        _evictableCoverPaths.remove(song.normalizedPath);
        final order = state.shuffleOrder;
        if (order != null &&
            order.length == paths.length &&
            order.toSet().length == paths.length &&
            order.every((item) => item >= 0 && item < paths.length)) {
          _shuffledIndices = List<int>.from(order);
        } else if (_playMode == PlayMode.shuffle) {
          _generateShuffledIndices(count: paths.length);
        }
        unawaited(_lyricsHandler.loadLyricsForSong(song.filePath));
        unawaited(extractAndApplyDynamicColor(song.albumArt));
        PlaybackTracker().startTracking(song);
        if (!_playbackIntent.playRequested) PlaybackTracker().pauseTracking();
        notifyListeners();
      });
    } catch (error) {
      if (active()) unawaited(_writeErrorToLog('恢复播放状态失败', error));
    } finally {
      if (_playbackOperation.isCurrent(request)) _playbackPreparing = false;
    }
  }

  // -- 主题管理 --
  // 提取并应用动态主题色
  Future<void> extractAndApplyDynamicColor(Uint8List? albumArt) async {
    // Even an empty cover invalidates the previous song's pending extraction.
    final request = ++_dynamicColorRevision;
    final song = currentSong;
    final manualRevision = _themeProvider.manualColorRevision;
    if (_disposed ||
        !_settingsProvider.useDynamicColor ||
        albumArt == null ||
        albumArt.isEmpty ||
        song == null ||
        !identical(song.albumArt, albumArt)) {
      return;
    }

    try {
      final color = await _extractArtworkColor(albumArt);
      if (color == null ||
          _disposed ||
          request != _dynamicColorRevision ||
          !_settingsProvider.useDynamicColor ||
          currentSong == null ||
          _playingIdentity(currentSong!.filePath) !=
              _playingIdentity(song.filePath) ||
          !identical(currentSong?.albumArt, albumArt) ||
          _themeProvider.manualColorRevision != manualRevision)
        return;
      await _themeProvider.setSeedColor(color);
    } catch (e) {
      // print('提取颜色失败 $e');
    }
  }

  static Future<Color?> _defaultExtractArtworkColor(Uint8List albumArt) async {
    final colors = await extractColor(MemoryImage(albumArt), 1);
    if (colors.isEmpty) return null;
    final dominant = colors.first;
    return Color.fromRGBO(dominant.r, dominant.g, dominant.b, 1.0);
  }

  // --- 歌曲排序 ---

  // 排序歌曲
  Future<void> reorderSong(int oldIndex, int newIndex) async {
    if (_selectedIndex < 0) return;

    // 边界检查
    if (oldIndex < 0 || oldIndex >= _currentPlaylistSongs.length) return;

    // 确保 newIndex 也在有效范围内
    if (newIndex < 0 || newIndex >= _currentPlaylistSongs.length) return;

    final song = _currentPlaylistSongs.removeAt(oldIndex);
    _currentPlaylistSongs.insert(newIndex, song);

    // 同步更新 playlist.songs（引用一致时已随 _currentPlaylistSongs 同步）
    final currentPlaylist = _playlists[_selectedIndex];
    if (currentPlaylist.songs != null &&
        !identical(_currentPlaylistSongs, currentPlaylist.songs) &&
        oldIndex >= 0 &&
        oldIndex < currentPlaylist.songs!.length &&
        newIndex >= 0 &&
        newIndex <= currentPlaylist.songs!.length) {
      currentPlaylist.songs!.removeAt(oldIndex);
      currentPlaylist.songs!.insert(newIndex, song);
    }

    final movedPath = currentPlaylist.songFilePaths.removeAt(oldIndex);
    currentPlaylist.songFilePaths.insert(newIndex, movedPath);

    await _savePlaylists();

    notifyListeners();
  }

  // 排序歌单
  Future<void> reorderPlaylist(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;

    if (_playlists[oldIndex].isDefault || _playlists[newIndex].isDefault) {
      _notificationService.info('默认歌单不能改变顺序');
      notifyListeners();
      return;
    }

    final String? selectedId = _selectedIndex != -1
        ? _playlists[_selectedIndex].id
        : null;

    final item = _playlists.removeAt(oldIndex);
    _playlists.insert(newIndex, item);

    // 根据id重新找索引
    // 这样即使歌单位置变了, selectedIndex 也会自动指向挪动后的那个位置
    if (selectedId != null) {
      _selectedIndex = _playlists.indexWhere((e) => e.id == selectedId);
    }

    notifyListeners();

    await _savePlaylists();
  }

  // 使用指定方式进行排序
  Future<List<String>> _sortFilePaths({
    required List<String> paths,
    required SortCriterion criterion,
    required bool descending,
  }) async {
    if (criterion == SortCriterion.file) {
      final sortedPaths = List<String>.from(paths)
        ..sort((a, b) {
          final nameA = p.basename(a).toLowerCase();
          final nameB = p.basename(b).toLowerCase();
          return nameA.compareTo(nameB);
        });
      return descending ? sortedPaths.reversed.toList() : sortedPaths;
    }

    // 如果是按标题或歌手，需要歌曲的元数据
    if (criterion == SortCriterion.title || criterion == SortCriterion.artist) {
      // 创建一个包含路径和元数据的临时列表
      final sortableList = <Map<String, dynamic>>[];
      for (final path in paths) {
        final metadata = await _parseSongMetadata(path);
        sortableList.add({'path': path, 'metadata': metadata});
      }

      String mixedPinyin(String text) {
        final buffer = StringBuffer();
        for (final char in text.characters) {
          final pinyin = PinyinHelper.getPinyin(char);

          // 如果能成功转换成拼音就用拼音，否则保留原字符
          if (pinyin.isNotEmpty && pinyin != char) {
            buffer.write(pinyin);
          } else {
            buffer.write(char.toLowerCase());
          }
        }
        return buffer.toString();
      }

      // 对这个临时列表进行排序
      sortableList.sort((a, b) {
        final songA = a['metadata'] as Song;
        final songB = b['metadata'] as Song;

        final valueA = (criterion == SortCriterion.title
            ? songA.title
            : songA.artist);
        final valueB = (criterion == SortCriterion.title
            ? songB.title
            : songB.artist);

        final mixedA = mixedPinyin(valueA);
        final mixedB = mixedPinyin(valueB);

        final result = mixedA.compareTo(mixedB);
        return descending ? -result : result;
      });

      // 提取出排好序的路径并返回
      return sortableList.map((item) => item['path'] as String).toList();
    }

    // 音轨号排序
    if (criterion == SortCriterion.trackNumber) {
      final sortableList = <Map<String, dynamic>>[];
      for (final path in paths) {
        final audioInfo = await _readTrackNumberForSort(path);
        final trackNumber = audioInfo?.trackNumber ?? 9999; // 没有音轨号的排到最后
        sortableList.add({'path': path, 'trackNumber': trackNumber});
      }

      sortableList.sort((a, b) {
        final trackNumberA = a['trackNumber'] as int;
        final trackNumberB = b['trackNumber'] as int;

        final result = trackNumberA.compareTo(trackNumberB);
        return descending ? -result : result;
      });

      return sortableList.map((item) => item['path'] as String).toList();
    }

    // 如果是按修改日期
    if (criterion == SortCriterion.dateModified) {
      // 创建一个包含路径和修改日期的临时列表
      final sortableList = <Map<String, dynamic>>[];
      for (final path in paths) {
        try {
          final file = File(path);
          final lastModified = await file.lastModified();
          sortableList.add({'path': path, 'date': lastModified});
        } catch (e) {
          // 如果文件不存在或无法访问，给一个很早的日期，让它排在后面
          sortableList.add({'path': path, 'date': DateTime(1970)});
        }
      }

      // 对列表进行排序
      sortableList.sort((a, b) {
        final dateA = a['date'] as DateTime;
        final dateB = b['date'] as DateTime;
        return descending ? dateB.compareTo(dateA) : dateA.compareTo(dateB);
      });

      // 提取路径并返回
      return sortableList.map((item) => item['path'] as String).toList();
    }

    // 如果是随机排序
    if (criterion == SortCriterion.random) {
      final random = Random();
      final randomizedPaths = List<String>.from(paths);
      // dart 自带的列表元素随机排序
      randomizedPaths.shuffle(random);
      return randomizedPaths;
    }

    return paths; // 如果出现意外情况，返回原列表
  }

  // 排序当前选中的歌单
  Future<void> sortCurrentPlaylist({
    required SortCriterion criterion,
    required bool descending,
  }) async {
    if (_selectedIndex < 0) return;

    final currentPlaylist = _playlists[_selectedIndex];
    final originalPaths = List<String>.from(currentPlaylist.songFilePaths);

    // 调用排序方法
    final sortedPaths = await _sortFilePaths(
      paths: originalPaths,
      criterion: criterion,
      descending: descending,
    );

    // 更新数据模型
    currentPlaylist.songFilePaths = sortedPaths;

    // 同时更新songs列表的顺序
    if (currentPlaylist.songs != null) {
      final songMap = {
        for (final song in currentPlaylist.songs!) song.filePath: song,
      };
      currentPlaylist.songs = sortedPaths
          .map((path) => songMap[path]!)
          .toList();
    }

    await _savePlaylists();

    await _loadCurrentPlaylistSongs();

    notifyListeners();
  }

  // --- 对选中歌曲的一些操作 ---

  // 删除选定的歌曲
  Future<void> removeSongFromCurrentPlaylist(int index) async {
    if (_selectedIndex < 0 || _selectedIndex >= _playlists.length) {
      return;
    }
    if (index < 0 || index >= _currentPlaylistSongs.length) {
      return;
    }

    final currentPlaylist = _playlists[_selectedIndex];
    final songToRemove = _currentPlaylistSongs[index];

    // 从UI列表和数据模型列表中都移除
    currentPlaylist.songFilePaths.remove(songToRemove.filePath);

    // 如果删除的是正在播放的歌曲
    if (_currentSong?.filePath == songToRemove.filePath &&
        _playingPlaylist?.id == currentPlaylist.id) {
      await stop(); // 直接停止
    }
    _notificationService.info('已移除歌曲：${songToRemove.title}');
    await _loadCurrentPlaylistSongs();

    await _updateAllSongsList();

    await _savePlaylists();
  }

  // 同上,适用于全部歌曲页面
  Future<void> removeSongFromAllPlaylists(
    String filePath, {
    required String songTitle,
  }) async {
    final bool wasPlaying = _currentSong?.filePath == filePath;

    // 遍历所有歌单，移除包含该路径的项
    for (final playlist in _playlists) {
      playlist.songFilePaths.remove(filePath);
    }

    // 如果删除的是正在播放的歌曲，停止播放
    if (wasPlaying) {
      await stop();
    }

    await _savePlaylists();

    await _updateAllSongsList();
    _notificationService.info('已移除歌曲：$songTitle');
    await _loadCurrentPlaylistSongs();

    notifyListeners();
  }

  // 将歌曲移动到顶部
  Future<void> moveSongToTop(int index) async {
    if (_selectedIndex == -1 ||
        index < 0 ||
        index >= _currentPlaylistSongs.length ||
        _playlists[_selectedIndex].songFilePaths.isEmpty) {
      return;
    }

    final songToMove = _currentPlaylistSongs.removeAt(index);
    _currentPlaylistSongs.insert(0, songToMove);

    // 同步更新 playlist.songs（引用一致时已随 _currentPlaylistSongs 同步）
    final playlist = _playlists[_selectedIndex];
    if (playlist.songs != null &&
        !identical(_currentPlaylistSongs, playlist.songs) &&
        index >= 0 &&
        index < playlist.songs!.length) {
      playlist.songs!.removeAt(index);
      playlist.songs!.insert(0, songToMove);
    }

    final songPath = playlist.songFilePaths.removeAt(index);
    playlist.songFilePaths.insert(0, songPath);

    // 如果当前播放的歌曲被移动，更新 currentSongIndex
    if (_currentSongIndex == index) {
      _currentSongIndex = 0;
    } else if (_currentSongIndex > index) {
      _currentSongIndex--;
    }
    _notificationService.info('已将歌曲“${songToMove.title}”置于顶部');

    await _savePlaylists();

    notifyListeners();
  }

  // --- 多选相关 ---

  // 进入多选模式
  void enterMultiSelectMode() {
    if (_isMultiSelectMode) return;
    _isMultiSelectMode = true;
    _selectedSongPaths.clear();
    notifyListeners();
  }

  // 退出多选模式
  void exitMultiSelectMode() {
    if (!_isMultiSelectMode) return;
    _isMultiSelectMode = false;
    _selectedSongPaths.clear();
    notifyListeners();
  }

  // 切换歌曲的选中状态
  void toggleSongSelection(Song song) {
    if (!_isMultiSelectMode) return;

    if (_selectedSongPaths.contains(song.filePath)) {
      _selectedSongPaths.remove(song.filePath);
    } else {
      _selectedSongPaths.add(song.filePath);
    }
    notifyListeners();
  }

  // 删除选中的歌曲
  Future<void> removeSelectedSongs() async {
    if (!_isMultiSelectMode) return;
    if (_selectedSongPaths.isEmpty) return;
    if (_selectedIndex < 0 || _selectedIndex >= _playlists.length) return;

    final currentPlaylist = _playlists[_selectedIndex];

    // // 检查是否是基于文件夹的播放列表
    // if (currentPlaylist.isFolderBased) {
    //   _notificationService.info('基于文件夹歌单不支持删除歌曲');
    //   return;
    // }

    final selectedSongs = _currentPlaylistSongs
        .where((song) => _selectedSongPaths.contains(song.filePath))
        .toList();

    // 从当前播放列表中移除选中的歌曲
    for (final song in selectedSongs) {
      currentPlaylist.songFilePaths.remove(song.filePath);

      // 如果删除的是正在播放的歌曲
      if (_currentSong?.filePath == song.filePath &&
          _playingPlaylist?.id == currentPlaylist.id) {
        await stop(); // 直接停止
      }
    }

    _notificationService.info('已移除 ${selectedSongs.length} 首歌曲');

    // 清空选中状态
    _selectedSongPaths.clear();
    _isMultiSelectMode = false;

    // 重新加载当前播放列表
    await _loadCurrentPlaylistSongs();
    await _updateAllSongsList();

    await _savePlaylists();
  }

  // 全选所有歌曲
  void selectAllSongs() {
    if (!_isMultiSelectMode) return;

    _selectedSongPaths.clear();
    for (final song in _currentPlaylistSongs) {
      _selectedSongPaths.add(song.filePath);
    }
    notifyListeners();
  }

  // 取消选择所有歌曲
  void deselectAllSongs() {
    if (!_isMultiSelectMode) return;

    _selectedSongPaths.clear();
    notifyListeners();
  }

  Future<ReplayGainWriteSummary> writeReplayGainTagsForSelectedSongs({
    required double targetLufs,
  }) async {
    if (_isWritingReplayGain) {
      _notificationService.info('ReplayGain 标签写入任务正在进行中');
      return const ReplayGainWriteSummary(total: 0, success: 0, failed: 0);
    }
    if (_selectedSongPaths.isEmpty) {
      _notificationService.info('未选择任何歌曲');
      return const ReplayGainWriteSummary(total: 0, success: 0, failed: 0);
    }

    final selectedSongs = this.selectedSongs;
    if (selectedSongs.isEmpty) {
      _notificationService.info('未选择任何歌曲');
      return const ReplayGainWriteSummary(total: 0, success: 0, failed: 0);
    }

    _isWritingReplayGain = true;
    _replayGainTotal = selectedSongs.length;
    _replayGainCurrent = 0;
    _replayGainCurrentTitle = '';
    _replayGainFailures.clear();
    notifyListeners();

    // 需要第2个player进行扫描
    final scanner = Player(
      configuration: const PlayerConfiguration(resumePlayback: false),
    );
    StreamSubscription? loudnessSubscription;
    var success = 0;
    var failed = 0;

    try {
      await scanner.setAudioNullUntimed(true);
      await scanner.setAudioStreamSilence(true);
    } catch (_) {
      // 扫描播放器不需要实际输出音频
    }

    try {
      for (var i = 0; i < selectedSongs.length; i++) {
        final song = selectedSongs[i];
        _replayGainCurrent = i + 1;
        _replayGainCurrentTitle = song.title;
        notifyListeners();

        if (_currentSong?.filePath == song.filePath && _isPlaying) {
          failed++;
          _replayGainFailures.add(song.title);
          notifyListeners();
          continue;
        }

        try {
          final scan = await _scanReplayGainForSong(
            scanner,
            song.filePath,
            loudnessSubscriptionSetter: (subscription) {
              loudnessSubscription = subscription;
            },
          );

          final gainDb = targetLufs - scan.integratedLufs;
          await writeReplayGainTags(
            path: song.filePath,
            gainDb: gainDb,
            peak: scan.peak,
          );

          success++;
        } catch (e) {
          failed++;
          _replayGainFailures.add(song.title);
          notifyListeners();
          debugPrint('ReplayGain 写入失败: ${song.filePath}, $e');
        }
      }
    } finally {
      await loudnessSubscription?.cancel();
      try {
        await scanner.stop();
      } catch (_) {
        //
      }
      await scanner.dispose();
      _isWritingReplayGain = false;
      notifyListeners();
    }

    _notificationService.info('ReplayGain 写入完成：成功 $success 首，失败 $failed 首');

    return ReplayGainWriteSummary(
      total: selectedSongs.length,
      success: success,
      failed: failed,
    );
  }

  Future<_ReplayGainScanResult> _scanReplayGainForSong(
    Player scanner,
    String filePath, {
    required void Function(StreamSubscription subscription)
    loudnessSubscriptionSetter,
  }) async {
    final completer = Completer<_ReplayGainScanResult>();

    await scanner.stop();

    final subscription = scanner.stream.loudness.listen((scan) {
      if (scan == null || completer.isCompleted) {
        return;
      }

      if (scan.state == LoudnessScanState.ready && scan.integrated != null) {
        final peak = _normalizeReplayGainPeak(scan.truePeak ?? scan.samplePeak);
        completer.complete(
          _ReplayGainScanResult(integratedLufs: scan.integrated!, peak: peak),
        );
      } else if (scan.state == LoudnessScanState.unavailable) {
        completer.completeError('无法扫描该音频文件的响度');
      }
    });
    loudnessSubscriptionSetter(subscription);

    try {
      await scanner.open(Media(filePath), play: false);
      return await completer.future.timeout(
        const Duration(seconds: 45),
        onTimeout: () => throw TimeoutException('扫描 ReplayGain 超时'),
      );
    } finally {
      await subscription.cancel();
    }
  }

  double _normalizeReplayGainPeak(double? peak) {
    if (peak == null || peak.isNaN || peak.isInfinite || peak <= 0) {
      return 1.0;
    }

    // 若底层返回 dBTP，通常会落在 -100..0 dB 附近
    if (peak <= 0) {
      return pow(10, peak / 20).toDouble();
    }

    return peak;
  }

  // 直接添加歌曲到指定歌单（通过路径列表）
  Future<void> addSongsToPlaylist(
    int playlistIndex,
    List<String> songPaths,
  ) async {
    if (playlistIndex < 0 || playlistIndex >= _playlists.length) {
      _notificationService.error('无效的歌单索引');
      return;
    }

    final targetPlaylist = _playlists[playlistIndex];

    // 检查是否是基于文件夹的播放列表
    if (targetPlaylist.isFolderBased) {
      _notificationService.info('基于文件夹的歌单不支持手动添加歌曲');
      return;
    }

    // 过滤掉已经存在于目标歌单中的歌曲
    final newSongPaths = songPaths
        .where((path) => !targetPlaylist.songFilePaths.contains(path))
        .toList();

    if (newSongPaths.isEmpty) {
      _notificationService.info('所选歌曲已存在于目标歌单中');
      return;
    }

    // 添加新歌曲到目标歌单
    targetPlaylist.songFilePaths.addAll(newSongPaths);

    // 如果目标歌单已经解析过歌曲，则同时解析并添加新歌曲
    if (targetPlaylist.songs != null) {
      final List<Song> newSongs = [];
      for (final path in newSongPaths) {
        final song = await _parseSongMetadata(path);
        newSongs.add(song);
      }
      targetPlaylist.songs!.addAll(newSongs);
    }

    // 保存播放列表
    await _savePlaylists();

    // 如果目标歌单是当前选中的歌单，则更新UI
    if (_selectedIndex == playlistIndex) {
      await _loadCurrentPlaylistSongs();
    }

    // 更新所有歌曲列表
    await _updateAllSongsList();

    // 计算被排除的歌曲数量
    final excludedCount = songPaths.length - newSongPaths.length;
    final message = excludedCount > 0
        ? '成功添加 ${newSongPaths.length} 首歌曲到歌单"${targetPlaylist.name}"（已排除 $excludedCount 首重复歌曲）'
        : '成功添加 ${newSongPaths.length} 首歌曲到歌单"${targetPlaylist.name}"';

    _notificationService.info(message);
  }

  // 按歌单ID添加歌曲路径（支持所有歌单类型，包括文件夹歌单）
  // 返回实际新增的歌曲数量
  Future<int> addSongsToPlaylistById(
    String playlistId,
    List<String> songPaths,
  ) async {
    final index = _playlists.indexWhere((p) => p.id == playlistId);
    if (index < 0) return 0;

    final targetPlaylist = _playlists[index];

    // 过滤掉已经存在的路径
    final existingSet = targetPlaylist.songFilePaths
        .map((fp) => _pathKey(fp))
        .toSet();
    final newPaths = songPaths
        .where((path) => !existingSet.contains(_pathKey(path)))
        .toList();

    if (newPaths.isEmpty) return 0;

    // 添加新歌曲路径
    targetPlaylist.songFilePaths.addAll(newPaths);

    // 如果歌单已解析过歌曲，则解析并添加新歌曲
    if (targetPlaylist.songs != null) {
      final parsedSongs = await Future.wait(
        newPaths.map((path) => _parseSongMetadata(path)),
      );
      targetPlaylist.songs!.addAll(parsedSongs);
    }

    await _savePlaylists();

    if (_selectedIndex == index) {
      if (targetPlaylist.songs != null) {
        _currentPlaylistSongs = targetPlaylist.songs!;
      } else {
        await _loadCurrentPlaylistSongs();
      }
    }

    await _updateAllSongsList();
    notifyListeners();

    return newPaths.length;
  }

  /// 从指定歌单移除若干路径（用于网络硬盘「取消收藏」时的同步）。
  /// 与 removeSongFromAllPlaylists 不同：不停止播放、不弹通知、不影响其它歌单。
  Future<void> removeSongPathsFromPlaylist(
    String playlistId,
    List<String> paths,
  ) async {
    final index = _playlists.indexWhere((p) => p.id == playlistId);
    if (index < 0 || paths.isEmpty) return;
    final target = _playlists[index];
    final wanted = paths.map(_normalizePath).toSet();
    final before = target.songFilePaths.length;
    target.songFilePaths.removeWhere(
      (path) => wanted.contains(_normalizePath(path)),
    );
    if (target.songFilePaths.length == before) return;
    target.songs?.removeWhere(
      (song) => wanted.contains(_normalizePath(song.filePath)),
    );
    await _savePlaylists();
    if (_selectedIndex == index) await _loadCurrentPlaylistSongs();
    await _updateAllSongsList();
    notifyListeners();
  }

  /// 批量为多个歌单添加歌曲，仅执行一次保存和更新
  Future<int> addSongsToPlaylists(Map<String, List<String>> songsMap) async {
    int totalAdded = 0;
    final affectedIndices = <int>{};

    for (final entry in songsMap.entries) {
      final playlistId = entry.key;
      final songPaths = entry.value;
      final index = _playlists.indexWhere((p) => p.id == playlistId);
      if (index < 0) continue;

      final targetPlaylist = _playlists[index];
      final existingSet = targetPlaylist.songFilePaths
          .map((fp) => _pathKey(fp))
          .toSet();
      final newPaths = songPaths
          .where((path) => !existingSet.contains(_pathKey(path)))
          .toList();

      if (newPaths.isEmpty) continue;

      targetPlaylist.songFilePaths.addAll(newPaths);

      if (targetPlaylist.songs != null) {
        final parsedSongs = await Future.wait(
          newPaths.map((path) => _parseSongMetadata(path)),
        );
        targetPlaylist.songs!.addAll(parsedSongs);
      }

      affectedIndices.add(index);
      totalAdded += newPaths.length;
    }

    if (totalAdded == 0) return 0;

    await _savePlaylists();

    if (affectedIndices.contains(_selectedIndex)) {
      await _loadCurrentPlaylistSongs();
    }

    await _updateAllSongsList();
    notifyListeners();

    return totalAdded;
  }

  // -------

  // 这个方法是专门给歌曲详情页用的
  Future<SongDetails?> getCurrentSongDetails() async {
    final targetSong = viewingSong;
    if (targetSong == null) {
      // _notificationService.error('没有当前播放的歌曲');
      return null;
    }

    final filePath = targetSong.filePath;
    // 网络媒体的 filePath 是本机代理 URL：没有本地文件可 stat，元数据与封面
    // 都在注册表 / URL 里。旧逻辑会走 File.exists() 并显示「文件不存在」。
    if (RemoteMediaRegistry.isNetwork(filePath)) {
      final song =
          RemoteMediaRegistry.lookup(filePath) ??
          RemoteMediaRegistry.normalizeSong(targetSong);
      Uint8List? art = song.albumArt;
      if (art == null || art.isEmpty) {
        try {
          art = await RemoteMediaRegistry.artworkFor(
            filePath,
          ).timeout(const Duration(seconds: 4), onTimeout: () => null);
        } catch (_) {
          art = null;
        }
      }
      return SongDetails(
        title: song.title,
        artist: song.artist,
        album: song.album,
        duration: song.duration,
        albumArt: art,
        filePath: filePath,
      );
    }
    final normalizedPath = await _readableAudioPath(filePath);
    final file = File(normalizedPath);

    if (!AndroidContentResolver.isContentUri(filePath) &&
        !await file.exists()) {
      // _notificationService.error('歌曲文件不存在：${p.basename(filePath)}');
      return SongDetails(
        title: '文件不存在',
        artist: '未知',
        album: '未知',
        duration: Duration.zero,
        albumArt: null,
        filePath: filePath,
      );
    }

    try {
      final metadata = await readAudioInfo(
        path: normalizedPath,
        options: const AudioInfoOptions(
          needCover: true,
          needLyrics: false,
          needAudioProps: true,
          needExtraTags: true,
          needTrackNumber: false,
        ),
      );
      final stat = await file.stat();

      final Uint8List? albumArtBytes = metadata.cover;

      return SongDetails(
        title: metadata.title ?? _songDisplayName(filePath),
        artist: metadata.artist ?? '未知歌手',
        album: metadata.album ?? '未知专辑',
        duration: metadata.durationMs != null
            ? Duration(milliseconds: metadata.durationMs!.toInt())
            : Duration.zero,
        albumArt: albumArtBytes,
        bitrate: metadata.bitrate,
        sampleRate: metadata.sampleRate,
        filePath: filePath,
        created: stat.type == FileSystemEntityType.file ? stat.changed : null,
        modified: stat.type == FileSystemEntityType.file ? stat.modified : null,
        year: metadata.year,
        genre: metadata.genre,
        albumArtist: metadata.albumArtist,
      );
    } catch (e) {
      _notificationService.error('读取歌曲详情失败：${p.basename(filePath)}');
      return SongDetails(
        title: (filePath), // 至少提供文件名作为标题
        artist: '未知歌手 (解析失败)',
        album: '未知专辑',
        duration: Duration.zero,
        albumArt: null,
        filePath: filePath,
      );
    }
  }

  void setViewingSong(Song? song) {
    _viewingSong = song;
    notifyListeners();
  }

  void clearViewingSong() {
    _viewingSong = null;
    notifyListeners();
  }

  void setStopAfterQueue(bool value) {
    if (_stopAfterQueue != value) {
      _stopAfterQueue = value;
      _refreshGaplessNext();
      notifyListeners();
    }
  }

  // --- 上下文管理 ---

  void setActiveArtistView(String artistName) {
    _currentDetailViewContext = DetailViewContext.artist;
    _activeDetailTitle = artistName;
    _activeSongList = List<Song>.from(songsByArtist[artistName] ?? []);

    // 应用持久化排序
    final savedOrder = _artistSortOrders[artistName];
    if (savedOrder != null) {
      _activeSongList = _applySavedSongOrder(_activeSongList, savedOrder);
    }

    if (_isSearching) stopSearch();
    notifyListeners();
  }

  void setActiveAlbumView(String albumName) {
    _currentDetailViewContext = DetailViewContext.album;
    _activeDetailTitle = albumName;
    _activeSongList = List<Song>.from(songsByAlbum[albumName] ?? []);

    // 应用持久化排序
    final savedOrder = _albumSortOrders[albumName];
    if (savedOrder != null) {
      _activeSongList = _applySavedSongOrder(_activeSongList, savedOrder);
    }

    if (_isSearching) stopSearch();
    notifyListeners();
  }

  List<Song> _applySavedSongOrder(List<Song> songs, List<String> savedOrder) {
    final byPath = {for (final song in songs) song.filePath: song};
    final ordered = <Song>[];
    for (final path in savedOrder) {
      final song = byPath.remove(path);
      if (song != null) ordered.add(song);
    }
    ordered.addAll(byPath.values);
    return ordered;
  }

  // 进入全部歌曲页面时调用
  void setActiveAllSongsView() {
    _currentDetailViewContext = DetailViewContext.allSongs;
    // 进入新视图时，如果正在搜索，则停止上一个视图的搜索
    if (_isSearching) {
      stopSearch();
    }
    notifyListeners();
  }

  // 返回到主播放列表视图时调用
  void clearActiveDetailView() {
    _currentDetailViewContext = DetailViewContext.playlist;
    _activeDetailTitle = '';
    _activeSongList = [];
    if (_isSearching) {
      stopSearch();
    }
    notifyListeners();
  }

  // 为歌手/专辑详情页提供排序的功能
  Future<void> sortActiveSongList({
    required SortCriterion criterion,
    required bool descending,
  }) async {
    // 确保当前视图是歌手或专辑，否则直接返回
    if (_currentDetailViewContext != DetailViewContext.artist &&
        _currentDetailViewContext != DetailViewContext.album) {
      return;
    }

    if (_activeSongList.isEmpty) {
      return;
    }

    final revision = ++_activeSongSortRevision;
    final context = _currentDetailViewContext;
    final title = _activeDetailTitle;
    final sourceList = _activeSongList;
    final originalSongs = List<Song>.from(sourceList);
    final sortedPaths = await _sortFilePaths(
      paths: originalSongs.map((s) => s.filePath).toList(),
      criterion: criterion,
      descending: descending,
    );
    if (_disposed ||
        revision != _activeSongSortRevision ||
        context != _currentDetailViewContext ||
        title != _activeDetailTitle ||
        !identical(sourceList, _activeSongList) ||
        !listEquals(originalSongs, _activeSongList)) {
      return;
    }

    // 根据排好序的路径，更新内存中的_activeSongList
    final Map<String, Song> songMap = {
      for (final s in originalSongs) s.filePath: s,
    };
    _activeSongList = sortedPaths.map((path) => songMap[path]!).toList();

    if (context == DetailViewContext.artist) {
      // 如果当前是歌手视图，更新歌手排序 Map
      _artistSortOrders[title] = sortedPaths;

      await _playlistManager.saveArtistSortOrders(_artistSortOrders);
    } else if (context == DetailViewContext.album) {
      // 如果当前是专辑视图，更新专辑排序 Map
      _albumSortOrders[title] = sortedPaths;

      await _playlistManager.saveAlbumSortOrders(_albumSortOrders);
    }

    if (!_disposed) notifyListeners();
  }

  // 清理无效的排序数据（指向不存在歌曲的路径）
  void _cleanupInvalidSortingData() {
    final validPaths = _allSongs.map((song) => song.filePath).toSet();

    // 清理专辑排序数据
    final albumsToRemove = <String>[];
    _albumSortOrders.forEach((albumName, paths) {
      paths.removeWhere((path) => !validPaths.contains(path));
      // 如果排序列表为空，则移除该专辑的排序数据
      if (paths.isEmpty) {
        albumsToRemove.add(albumName);
      }
    });
    for (final albumName in albumsToRemove) {
      _albumSortOrders.remove(albumName);
    }

    // 清理歌手排序数据
    final artistsToRemove = <String>[];
    _artistSortOrders.forEach((artistName, paths) {
      paths.removeWhere((path) => !validPaths.contains(path));
      // 如果排序列表为空，则移除该歌手的排序数据
      if (paths.isEmpty) {
        artistsToRemove.add(artistName);
      }
    });
    for (final artistName in artistsToRemove) {
      _artistSortOrders.remove(artistName);
    }

    // 保存清理后的排序数据
    _playlistManager.saveAlbumSortOrders(_albumSortOrders);
    _playlistManager.saveArtistSortOrders(_artistSortOrders);
  }

  Future<void> playFromDynamicList(List<Song> songs, int startIndex) async {
    // 确保索引有效
    if (startIndex < 0 || startIndex >= songs.length) {
      return;
    }

    // 兼容旧队列 / 外部传入的 `bilibili:{bvid}:{cid}` 裸媒体标识：
    // 统一还原成可播放的本机代理 URL，并把元数据回填进注册表。
    // 本地文件与其它调用方完全不受影响。
    final playable = songs
        .map(RemoteMediaRegistry.normalizeSong)
        .toList(growable: false);

    final dynamicPlaylist = Playlist(
      // 使用时间戳确保ID的唯一性，避免与现有歌单冲突
      id: 'dynamic-playlist-${DateTime.now().millisecondsSinceEpoch}',
      name: '动态播放列表',
      // 将 List<Song> 转换为播放器需要的 List<String>
      songFilePaths: playable.map((s) => s.filePath).toList(),
      songs: List<Song>.from(playable),
    );

    _isUsingQueue = false;
    _currentPlayingQueue = null;
    _currentPlayingQueueFilePaths = null;
    _currentQueueIndex = -1;

    // 设置播放上下文为这个新创建的临时歌单
    _playingPlaylist = dynamicPlaylist;
    _playingSongIndex = startIndex;

    if (_playMode == PlayMode.shuffle) {
      _generateShuffledIndices(count: songs.length);
      _shuffledIndices.remove(startIndex);
      _shuffledIndices.insert(0, startIndex);
    }

    notifyListeners();

    // 所有后续的播放逻辑都将在这个临时歌单上进行
    await _startPlaybackNow();
  }

  // --- 分组歌曲 ---

  // 根据设置的自定义分隔符，将歌手字符串拆分为独立歌手
  List<String> getIndividualArtists(String artistString) {
    final artists = splitArtistNames(
      artistString,
      _settingsProvider.artistSeparators,
    );
    return artists.isEmpty ? ['未知歌手'] : artists;
  }

  // 多歌手识别与分组
  Map<String, List<Song>> get songsByArtist {
    final Map<String, List<Song>> grouped = {};

    for (final song in _allSongs) {
      final individualArtists = getIndividualArtists(song.artist);

      for (final artistName in individualArtists) {
        grouped.putIfAbsent(artistName, () => []).add(song);
      }
    }

    return grouped;
  }

  // 这个的逻辑与上面类似，只是键变成了专辑名
  Map<String, List<Song>> get songsByAlbum {
    final Map<String, List<Song>> grouped = {};
    for (final song in _allSongs) {
      // 使用专辑名作为分组的键
      grouped.putIfAbsent(song.album, () => []).add(song);
    }
    return grouped;
  }

  // 用于歌手列表外部的缩略图显示，确保与歌手详情页内部的头图一致
  Song? getArtistCoverSong(String artistName, List<Song> songs) {
    final savedOrder = _artistSortOrders[artistName];
    List<Song> orderedSongs;

    if (savedOrder != null && savedOrder.isNotEmpty) {
      // 按保存的顺序重排歌曲
      final songMap = {for (final song in songs) song.filePath: song};
      orderedSongs = savedOrder
          .map((path) => songMap[path])
          .where((song) => song != null)
          .cast<Song>()
          .toList();
      // 添加不在保存顺序中的新歌曲
      for (final song in songs) {
        if (!orderedSongs.contains(song)) {
          orderedSongs.add(song);
        }
      }
    } else {
      orderedSongs = songs;
    }

    // 返回第一首封面已经在缓存里的歌曲
    // 否则退化为第一首，由列表项自己去申请封面
    for (final song in orderedSongs) {
      if (_coverStore.contains(song.normalizedPath)) {
        return song;
      }
    }
    return orderedSongs.isNotEmpty ? orderedSongs.first : null;
  }

  // 处理在歌手/专辑详情页中的拖动排序
  Future<void> reorderActiveSongList(int oldIndex, int newIndex) async {
    // 安全检查，确保当前视图是歌手或专辑
    if (_currentDetailViewContext != DetailViewContext.artist &&
        _currentDetailViewContext != DetailViewContext.album) {
      return;
    }

    // 更新列表顺序
    final song = _activeSongList.removeAt(oldIndex);
    _activeSongList.insert(newIndex, song);

    // 提取出新的文件路径顺序
    final newPathOrder = _activeSongList.map((s) => s.filePath).toList();

    // 根据当前视图上下文，保存到对应的json文件
    if (_currentDetailViewContext == DetailViewContext.artist) {
      _artistSortOrders[_activeDetailTitle] = newPathOrder;
      await _playlistManager.saveArtistSortOrders(_artistSortOrders);
    } else if (_currentDetailViewContext == DetailViewContext.album) {
      _albumSortOrders[_activeDetailTitle] = newPathOrder;
      await _playlistManager.saveAlbumSortOrders(_albumSortOrders);
    }

    notifyListeners();
  }

  // --- 全部歌曲页面相关 ---

  Future<void> _updateAllSongsList() async {
    // 初始化加载状态
    _allSongsLoaded = false;
    notifyListeners();

    // 从所有歌单中获取当前所有可用的、不重复的歌曲路径集合
    final allAvailablePaths = <String>{};
    for (final playlist in _playlists) {
      allAvailablePaths.addAll(playlist.songFilePaths);
    }
    _pruneMetadataCache(allAvailablePaths);

    // 加载旧顺序并合并新路径
    final List<String> savedOrder = await _playlistManager.loadAllSongsOrder();
    savedOrder.removeWhere((path) => !allAvailablePaths.contains(path));
    final existingPathsInOrder = savedOrder.toSet();
    final newPaths = allAvailablePaths.where(
      (path) => !existingPathsInOrder.contains(path),
    );
    savedOrder.addAll(newPaths);

    // 解析元数据
    final dedupedSongs = <Song>[];
    final seen = <String>{};

    // final stopwatch = Stopwatch()..start();

    for (final path in savedOrder) {
      final song = await _parseSongMetadata(path);

      final artist = song.artist.trim().toLowerCase();
      final title = song.title.trim().toLowerCase();
      final album = song.album.trim().toLowerCase();

      // https://github.com/xiaobaimc/myune_music/issues/111
      final key = (album.isNotEmpty && album != '未知专辑')
          ? '$artist|$title|$album'
          : '$artist|$title';

      if (seen.add(key)) {
        dedupedSongs.add(song);
      }
    }

    _allSongs = dedupedSongs;

    // 在后台 Isolate 中执行
    unawaited(_buildSearchIndices());

    final finalPathOrder = _allSongs.map((s) => s.filePath).toList();
    await _playlistManager.saveAllSongsOrder(finalPathOrder);

    // 同步更新虚拟播放列表的路径，以便播放逻辑正常工作
    _syncAllSongsVirtualPlaylist();
    _reconcilePlayingCursor();
    unawaited(
      _verifySongMetadataInBackground(_allSongsVirtualPlaylist.songFilePaths),
    );
    // if (_isSearching) {
    //   _updateFilteredSongs(searchInAllSongs: true); // 如果正在搜索，同步更新结果
    // }
    // 清理无效的排序数据
    _cleanupInvalidSortingData();

    // 标记加载完成
    _allSongsLoaded = true;
    notifyListeners();
  }

  void _syncAllSongsVirtualPlaylist() {
    final isPlayingAllSongs =
        !_isUsingQueue && identical(_playingPlaylist, _allSongsVirtualPlaylist);
    // During an open or native transition the cursor names the requested item,
    // while _currentSong still names the previously committed item.
    final oldPaths = _allSongsVirtualPlaylist.songFilePaths;
    final playingPath =
        isPlayingAllSongs &&
            (_playbackPreparing || _isGaplessTransitioning) &&
            _playingSongIndex >= 0 &&
            _playingSongIndex < oldPaths.length
        ? oldPaths[_playingSongIndex]
        : _currentSong?.filePath;
    final paths = _allSongs.map((song) => song.filePath).toList();
    _allSongsVirtualPlaylist.songFilePaths = paths;
    _allSongsVirtualPlaylist.songs = List<Song>.from(_allSongs);
    if (!isPlayingAllSongs) return;
    if (playingPath != null) {
      final index = reconcilePlayingIndex(
        paths,
        playingPath,
        _playingSongIndex,
        identityOf: _playingIdentity,
      );
      if (index != _playingSongIndex) {
        _playingSongIndex = index;
        if (_playMode == PlayMode.shuffle) {
          _generateShuffledIndices(count: paths.length);
        }
      }
    }
    // The current index may be unchanged while its successor moved.
    _refreshGaplessNext();
  }

  Future<void> reorderAllSongs(int oldIndex, int newIndex) async {
    // 在内存中对歌曲列表进行排序
    final song = _allSongs.removeAt(oldIndex);
    _allSongs.insert(newIndex, song);

    // 提取出新的文件路径顺序
    final newPathOrder = _allSongs.map((s) => s.filePath).toList();

    // 将新的顺序保存到磁盘
    await _playlistManager.saveAllSongsOrder(newPathOrder);

    _syncAllSongsVirtualPlaylist();

    notifyListeners();
  }

  // 从全部歌曲列表播放歌曲
  Future<void> playSongFromAllSongs(int index) async {
    if (index < 0 || index >= _allSongs.length) {
      return;
    }

    _isUsingQueue = false;
    _currentPlayingQueue = null;
    _currentPlayingQueueFilePaths = null;
    _currentQueueIndex = -1;

    // 设置播放上下文为虚拟歌单
    _playingPlaylist = _allSongsVirtualPlaylist;
    _playingSongIndex = index;

    if (_playMode == PlayMode.shuffle) {
      final count = _allSongsVirtualPlaylist.songFilePaths.length;
      _generateShuffledIndices(count: count);
      _shuffledIndices.remove(index);
      _shuffledIndices.insert(0, index);
    }

    await _startPlaybackNow();
  }

  // 用于排序全部歌曲列表
  Future<void> sortAllSongs({
    required SortCriterion criterion,
    required bool descending,
  }) async {
    final originalPaths = _allSongs.map((s) => s.filePath).toList();

    // 调用核心排序方法
    final sortedPaths = await _sortFilePaths(
      paths: originalPaths,
      criterion: criterion,
      descending: descending,
    );

    // 持久化保存
    await _playlistManager.saveAllSongsOrder(sortedPaths);

    // 重新加载全部歌曲列表以匹配新顺序
    final sortedSongList = <Song>[];
    for (final path in sortedPaths) {
      sortedSongList.add(await _parseSongMetadata(path));
    }
    _allSongs = sortedSongList;
    _syncAllSongsVirtualPlaylist();

    notifyListeners();
  }

  // 给全部歌曲页面用的置于顶部方法
  Future<void> moveSongToTopInAllSongs(int index) async {
    if (index <= 0 || index >= _allSongs.length) {
      // 如果已经是第一首或索引无效，则不操作
      return;
    }

    final songToMove = _allSongs.removeAt(index);
    _allSongs.insert(0, songToMove);

    // 提取出新的文件路径顺序
    final newPathOrder = _allSongs.map((s) => s.filePath).toList();

    await _playlistManager.saveAllSongsOrder(newPathOrder);

    _syncAllSongsVirtualPlaylist();

    _notificationService.info('已将歌曲“${songToMove.title}”置于顶部');

    notifyListeners();
  }

  // --- 搜索相关 ---

  void setViewContextForPlaylist() {
    _currentDetailViewContext = DetailViewContext.playlist;
  }

  void startSearch() {
    if (_isSearching) return;
    _isSearching = true;
    _searchKeyword = ''; // 每次开始搜索时清空关键词
    _updateFilteredSongs(); // 更新一次，显示原始列表
    notifyListeners();
  }

  void stopSearch() {
    if (!_isSearching) return;
    _isSearching = false;
    _searchKeyword = '';
    _filteredSongs = []; // 清空过滤结果
    notifyListeners();
  }

  void search(String keyword) {
    _searchKeyword = keyword;
    // 防抖：延迟 300ms 执行实际搜索，避免每次按键都全量过滤
    _searchDebouncer.run(() {
      _updateFilteredSongs();
      notifyListeners();
    });
  }

  void _updateFilteredSongs() {
    List<Song> sourceList;

    // 根据当前视图上下文，选择正确的数据源
    switch (_currentDetailViewContext) {
      case DetailViewContext.playlist:
        sourceList = _currentPlaylistSongs;
        break;
      case DetailViewContext.allSongs:
        sourceList = _allSongs;
        break;
      case DetailViewContext.artist:
      case DetailViewContext.album:
        // 对于歌手和专辑详情页，都从_activeSongList中搜索
        sourceList = _activeSongList;
        break;
    }

    if (_searchKeyword.isEmpty) {
      // 如果关键词为空，则显示完整的源列表
      _filteredSongs = List.from(sourceList);
    } else {
      // 使用多路搜索策略：精确 → 拼音首字母 → 全拼 → 模糊
      final indices = _getIndicesForSongs(sourceList);
      final results = _searchService.search(_searchKeyword, indices);
      _filteredSongs = results.map((r) => r.song).toList();
    }
  }

  List<SongSearchIndex> _getIndicesForSongs(List<Song> songs) {
    if (identical(songs, _allSongs) && _allSongSearchIndices.isNotEmpty) {
      return _allSongSearchIndices;
    }
    // 从持久化条目快速构建索引（不调用 PinyinHelper）
    return songs.map((song) {
      final entry = _persistedEntries[song.filePath];
      if (entry != null) {
        return SongSearchIndex.fromPersisted(
          song,
          titlePinyin: entry.titlePinyin,
          artistPinyin: entry.artistPinyin,
          titleInitials: entry.titleInitials,
          artistInitials: entry.artistInitials,
        );
      }
      return SongSearchIndex(song); // 回退：实时构建
    }).toList();
  }

  // 构建搜索索引
  Future<void> _buildSearchIndices() async {
    try {
      final result = await _searchIndexStore.buildIndex(_allSongs);
      _allSongSearchIndices = result.indices;
      _persistedEntries = result.entries;
    } catch (e) {
      debugPrint('搜索索引构建失败: $e');
    }
  }

  // 控制快捷键启用/禁用的方法
  void setDisableHotKeys(bool value) {
    _disableHotKeys = value;
  }
}
