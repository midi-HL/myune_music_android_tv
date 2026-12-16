// 音频可视化:https://pub.dev/packages/sonix

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:colorgram/colorgram.dart';

import '../widgets/lyrics_widget.dart';
import 'playlist/playlist_content_notifier.dart';
import '../widgets/song_detail_page/playbar.dart';
import '../widgets/song_detail_page/app_window_title_bar.dart';
import '../widgets/song_detail_page/animated_album_background.dart';
import '../widgets/song_detail_page/artwork_palette_cache.dart';
import './setting/settings_provider.dart';
import '../widgets/playing_queue_drawer.dart';
import '../widgets/lyrics_settings_drawer.dart';
import '../tv/tv_focus_nav.dart';
import '../services/network/remote_media_registry.dart';
import '../widgets/ui_scale_scope.dart';
import 'playlist/playlist_models.dart';

/// 播放控制栏（横屏 Playbar / 竖屏 PortraitPlaybar）内的可聚焦控件。
bool _inPlaybar(BuildContext context) =>
    context.findAncestorWidgetOfExactType<Playbar>() != null ||
    context.findAncestorWidgetOfExactType<PortraitPlaybar>() != null;

/// 播放页方向键：控制栏只有一行按钮，上方没有任何可聚焦内容。
/// 全局几何导航在 UP 找不到候选时会把焦点交还框架，触发恢复 / 守卫连锁，
/// 真机与 MuMu 均复现「整页无高亮、后续方向键全部失效」。
/// 用页面级 Shortcuts/Actions 就近接管，行为完全确定，不依赖逻辑键名匹配。
class _PlayPageArrowIntent extends Intent {
  const _PlayPageArrowIntent(this.direction);

  final TraversalDirection direction;
}

class _PlayPageArrowAction extends Action<_PlayPageArrowIntent> {
  @override
  Object? invoke(_PlayPageArrowIntent intent) {
    final focus = FocusManager.instance.primaryFocus;
    final context = focus?.context;
    final inBar = context != null && context.mounted && _inPlaybar(context);
    if (!inBar) {
      // 播放队列抽屉 / 歌词设置抽屉等浮层打开时，交回全局几何导航。
      return KeyEventResult.ignored;
    }
    // 左右只在控制栏按钮行内移动；上下保持不动，永不离开这一行。
    final moved = TvFocusController.instance.stepWithinScopedRow(
      intent.direction,
      _inPlaybar,
    );
    if (moved &&
        (intent.direction == TraversalDirection.left ||
            intent.direction == TraversalDirection.right)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final target = FocusManager.instance.primaryFocus?.context;
        if (target != null && target.mounted && _inPlaybar(target)) {
          Scrollable.ensureVisible(
            target,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
          );
        }
      });
    }
    return KeyEventResult.handled;
  }
}

// 公共模糊背景组件
class BackgroundBlurWidget extends StatefulWidget {
  final Widget child;
  @visibleForTesting
  final ArtworkColorExtractor? colorExtractor;

  const BackgroundBlurWidget({
    super.key,
    required this.child,
    this.colorExtractor,
  });

  @override
  State<BackgroundBlurWidget> createState() => _BackgroundBlurWidgetState();
}

class _BackgroundBlurWidgetState extends State<BackgroundBlurWidget>
    with TickerProviderStateMixin {
  late AnimationController _animationController;

  late final ArtworkPaletteCache _paletteCache;

  @override
  void initState() {
    super.initState();
    _paletteCache = ArtworkPaletteCache(
      extract: widget.colorExtractor ?? _extractArtworkColors,
    );
    _animationController = AnimationController(
      duration: const Duration(seconds: 20),
      vsync: this,
    );
  }

  @override
  void dispose() {
    _paletteCache.dispose();
    _animationController.dispose();
    super.dispose();
  }

  void _checkAndUpdateColors(
    Song? song,
    bool isDarkTheme, {
    required bool compatibilityMode,
  }) {
    final pending = _paletteCache.update(
      songPath: song?.filePath,
      artwork: song?.albumArt,
      isDarkTheme: isDarkTheme,
      legacyMeshPalette: !compatibilityMode,
    );
    if (pending == null) return;
    // _load 的 async Future 保证回调在 build 返回之后执行。
    unawaited(
      pending.then((updated) {
        if (mounted && updated) setState(() {});
      }),
    );
  }

  Future<List<Color>> _extractArtworkColors(Uint8List artwork) async {
    final cgColors = await extractColor(MemoryImage(artwork), 6);
    return cgColors.map((cg) => Color.fromARGB(255, cg.r, cg.g, cg.b)).toList();
  }

  List<Color> _getBackgroundColors(bool isDarkTheme) {
    return _paletteCache.colors ??
        (isDarkTheme
            ? const [
                Color(0xFF0B0B0F),
                Color(0xFF08090D),
                Color(0xFF0A0B10),
                Color(0xFF0D0A12),
              ]
            : const [
                Color(0xFFD6D0D2),
                Color(0xFFD0D5D8),
                Color(0xFFD5D8DC),
                Color(0xFFD8D1D6),
              ]);
  }

  bool? _compatibilityAnimationMode;

  void _manageAnimation(bool shouldAnimate, {required bool compatibilityMode}) {
    if (!shouldAnimate) {
      _compatibilityAnimationMode = null;
      if (_animationController.isAnimating) {
        _animationController.stop();
      }
      return;
    }
    if (!_animationController.isAnimating ||
        _compatibilityAnimationMode != compatibilityMode) {
      if (_animationController.isAnimating) _animationController.stop();
      _compatibilityAnimationMode = compatibilityMode;
      _animationController.duration = Duration(
        seconds: compatibilityMode ? 20 : 10,
      );
      // Compatibility mode has a continuous 0..1 loop. Advanced mode restores
      // the original mesh animation's 0..1..0 motion.
      _animationController.repeat(reverse: !compatibilityMode);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final useBlurBackground = settings.useBlurBackground;
    final enableDynamicBackground = settings.enableDynamicBackground;
    final dynamicBackgroundCompatibilityMode =
        settings.dynamicBackgroundCompatibilityMode;

    final isDarkTheme = Theme.of(context).brightness == Brightness.dark;

    return Consumer<PlaylistContentNotifier>(
      builder: (context, playlistNotifier, child) {
        final currentSong = playlistNotifier.currentSong;
        // 延迟到帧后启动动画；无封面或关闭背景时停止无用的逐帧绘制。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _manageAnimation(
              enableDynamicBackground &&
                  useBlurBackground &&
                  currentSong?.albumArt != null,
              compatibilityMode: dynamicBackgroundCompatibilityMode,
            );
          }
        });

        if (enableDynamicBackground &&
            useBlurBackground &&
            currentSong?.albumArt != null) {
          _checkAndUpdateColors(
            currentSong,
            isDarkTheme,
            compatibilityMode: dynamicBackgroundCompatibilityMode,
          );
        }
        // 当没有封面图或用户未启用模糊背景时，使用纯色背景
        if (currentSong?.albumArt == null || !useBlurBackground) {
          return Container(
            color: Theme.of(context).colorScheme.surface,
            child: child,
          );
        }

        if (enableDynamicBackground) {
          return Stack(
            fit: StackFit.expand,
            children: [
              AnimatedAlbumBackground(
                animation: _animationController,
                colors: _getBackgroundColors(isDarkTheme),
                backgroundColor: Theme.of(context).colorScheme.surface,
                isDarkTheme: isDarkTheme,
                artwork: currentSong!.albumArt!,
                textureBlurSigma: 40 / UiScaleScope.of(context).clamp(0.5, 1.5),
                compatibilityMode: dynamicBackgroundCompatibilityMode,
              ),
              if (child != null) child,
            ],
          );
        }

        // 静态高斯模糊背景：只在封面变化时绘制一次，不参与逐帧重绘。
        // 用户确认这类一次性模糊在弱电视上不卡，质感需要保留；要避免的是
        // 把原本不模糊的地方改成实时 / 逐帧高斯模糊。
        // sigma 按 1/visualScale 补偿，使视觉模糊半径与桌面端一致
        // （桌面端 visualScale=1.0，行为不变）。
        final double visual = UiScaleScope.of(context).clamp(0.5, 1.5);
        return Stack(
          fit: StackFit.expand,
          children: [
            ImageFiltered(
              imageFilter: ui.ImageFilter.blur(
                sigmaX: 40 / visual,
                sigmaY: 40 / visual,
                tileMode: TileMode.decal,
              ),
              child: Image.memory(
                currentSong!.albumArt!,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.high,
                errorBuilder: (context, error, stackTrace) =>
                    Container(color: Theme.of(context).colorScheme.surface),
              ),
            ),
            IgnorePointer(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 300),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      Theme.of(
                        context,
                      ).colorScheme.surface.withValues(alpha: 0.8),
                      Theme.of(
                        context,
                      ).colorScheme.surface.withValues(alpha: 0.8),
                    ],
                  ),
                ),
              ),
            ),
            if (child != null) child,
          ],
        );
      },
      child: widget.child,
    );
  }
}

class SongDetailPage extends StatefulWidget {
  const SongDetailPage({super.key});

  @override
  State<SongDetailPage> createState() => _SongDetailPageState();
}

class _SongDetailPageState extends State<SongDetailPage> {
  bool _isHidden = false;
  Timer? _hideTimer;
  bool _lastSettingValue = false;
  bool _autoHideEnabled = false;

  // 网络媒体（B 站 / 网盘）封面按需下载后的回填缓存。Song 本身只带封面 URL，
  // albumArt 为空，播放页原先只显示音符占位；这里补上自动获取与方形缩放。
  Uint8List? _networkArtwork;
  String? _artworkSongPath;
  String? _artworkLoadingPath;

  // 缓存 tear-off，保证 add/remove 用的是同一个回调对象。
  late final bool Function(KeyEvent) _keyHandler = _onHardwareKey;

  @override
  void initState() {
    super.initState();
    // 原版只靠 Listener/MouseRegion 监听鼠标移动来唤醒隐藏的控件栏。电视
    // 盒子 / 遥控器 / 纯键盘没有 pointer move，隐藏后就再也唤不回来。这里
    // 只「观察」硬件按键（返回 false 不拦截），让任何方向键 / 确认键 / 媒体键
    // 都能先恢复控件栏，且不影响 TvInputScope 的几何导航与Flutter默认按键处理。
    HardwareKeyboard.instance.addHandler(_keyHandler);
    // 播放页自己声明「焦点该回到哪里」：任何时候焦点落空，都优先拉回控制栏，
    // 不让全局恢复逻辑跳到底层迷你播放条或保活旧页面。
    TvFocusController.instance.registerRestoreHandler(() {
      final ok = TvFocusController.instance.focusFirstWhere(_inPlaybar);
      if (!ok) {
        // 控件栏正在隐藏 / 刚唤醒还没 rebuild：下一帧再试，绝不让全局
        // _pickLeaf 把焦点扔到底层迷你播放条或旧页面。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            TvFocusController.instance.focusFirstWhere(_inPlaybar);
          }
        });
      }
      return true; // 本页负责恢复，不再走全局兜底
    });

    // 播放页是独立全屏 route，打开时若不主动指定焦点，Flutter 会把初始焦点
    // 交给第一个可聚焦控件 —— 实测是右侧歌词行（TextButton）。歌词行每行都
    // 可聚焦，于是 DOWN 在歌词间跳、LEFT/RIGHT 找不到候选就整页丢失焦点，
    // OK 还会误触发保活旧页面的收藏按钮。这里把焦点明确落到播放控制栏。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // 同步生效，避免被焦点调度队列的防抖吞掉。
        final ok = TvFocusController.instance.focusFirstWhere(_inPlaybar);
        if (!ok) {
          TvFocusController.instance.scheduleFocusWhere(_inPlaybar);
        }
      });
    });
  }

  /// 网络媒体封面：优先用 Song 已带的 albumArt；否则按代理 URL 里的封面地址
  /// 异步下载并回填。失败 / 无封面时保持占位，不阻断播放。
  void _ensureArtwork(Song? song) {
    if (song == null) return;
    final embedded = song.albumArt;
    if (embedded != null && embedded.isNotEmpty) return;
    final path = song.filePath;
    if (!RemoteMediaRegistry.isNetwork(path)) return;
    if (_artworkSongPath == path && _networkArtwork != null) return;
    if (_artworkLoadingPath == path) return;
    _artworkLoadingPath = path;
    unawaited(() async {
      final bytes = await RemoteMediaRegistry.artworkFor(path);
      if (!mounted) return;
      if (bytes != null && bytes.isNotEmpty) {
        setState(() {
          _networkArtwork = bytes;
          _artworkSongPath = path;
        });
      }
      _artworkLoadingPath = null;
    }());
  }

  /// 方向键由页面内的 [_PlayPageDirectionalAction] 通过
  /// TvDirectionalFocusIntent 直接接管（不依赖按逻辑键名匹配，避免某些遥控器
  /// / 手柄 / 模拟器把 UP 映射成不同 logicalKey 时漏接）。
  /// 这里只负责「任意按键唤醒控件栏」与「焦点无效时兜底」，始终不吞键。
  bool _onHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    _handleUserInteraction(_autoHideEnabled);
    final focus = FocusManager.instance.primaryFocus;
    if (!TvFocusController.isValidFocus(focus)) {
      final context = focus?.context;
      // 抽屉 / 对话框里的有效焦点不打扰；只有焦点真的落空才拉回控制栏。
      if (context == null || !context.mounted || !_inPlaybar(context)) {
        TvFocusController.instance.restoreFocusNow();
      }
    }
    return false;
  }

  void _startTimer() {
    _cancelTimer();
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) {
        setState(() {
          _isHidden = true;
        });
      }
    });
  }

  void _cancelTimer() {
    _hideTimer?.cancel();
    _hideTimer = null;
  }

  void _handleUserInteraction(bool autoHideEnabled) {
    if (!autoHideEnabled) return;
    _cancelTimer();
    if (_isHidden) {
      setState(() {
        _isHidden = false;
      });
      // 控件栏隐藏时按钮会退出语义树、焦点随之落空。唤醒后立刻同步把焦点
      // 放回控制栏，保证「按任意键 → 控件栏出现 → 方向键可继续操作」连贯，
      // 不会出现整页无高亮或 OK 误触旧页面按钮。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) TvFocusController.instance.focusFirstWhere(_inPlaybar);
      });
    }
    _startTimer();
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_keyHandler);
    TvFocusController.instance.registerRestoreHandler(null);
    _cancelTimer();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    // 恢复上游原版行为：所有平台一致，播放页无操作 5 秒后隐藏标题栏与
    // 播放控件栏，仅保留封面与歌词，提升视听体验。
    // 移植时一度加过 `&& !TvDevice.isTv` 门控把它关掉；现在遥控器 / 键盘
    // 已能通过 HardwareKeyboard 监听随时唤醒，隐藏不再导致控件不可达。
    final autoHideEnabled = settings.autoHidePlayPageComponents;
    _autoHideEnabled = autoHideEnabled;

    // 监听设置变化
    if (autoHideEnabled != _lastSettingValue) {
      _lastSettingValue = autoHideEnabled;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (autoHideEnabled) {
          _startTimer();
        } else {
          _cancelTimer();
          if (mounted && _isHidden) {
            setState(() {
              _isHidden = false;
            });
          }
        }
      });
    }

    // 获取窗口宽高比
    final size = MediaQuery.of(context).size;
    final aspectRatio = size.aspectRatio;
    final isPortrait = aspectRatio <= 1.0; // 竖屏判断

    // 计算窗口分辨率缩放系数：与桌面端同基准（1150x620）按面积平滑缩放，
    // 并反向补偿 Android/TV 全局 UI 缩放对固定尺寸的二次缩小。这样在任意
    // 分辨率、任意「界面缩放」设置下，封面 / 标题 / 歌词 / 控件栏的视觉大小
    // 都与桌面端一致，不会再出现整体偏小、控件栏过细的问题。
    final double scale = playPageScale(context);

    // Android/TV 全局视觉缩放系数。桌面端没有 UiScaleScope 节点，返回 1.0，
    // 因此下面所有归一运算在桌面端都是恒等变换，行为完全不变。
    final double visual = UiScaleScope.of(context).clamp(0.5, 1.5);

    // Android 系统「字体大小」会通过 MediaQuery.textScaler 二次放大所有文字；
    // 桌面端没有这一层。播放页的字号由应用内「歌词显示设置」精确控制，
    // 这里把系统缩放压制到 1.0 上限（调小仍保留），避免电视端整体偏大。
    // 这是「让同一个设置值在两端视觉一致」，而不是改小任何设置默认值。
    final double systemTextScale =
        MediaQuery.textScalerOf(context).scale(16) / 16.0;

    // 播放页方向键就近接管：Shortcuts 必须放在 Actions 之下（同 TvFocusScope
    // 的结构），控件栏内方向键完全由 _PlayPageArrowAction 处理；抽屉 / 浮层
    // 里返回 ignored，事件继续冒泡到全局 TvDirectionalFocusAction。
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(systemTextScale.clamp(0.8, 1.0)),
      ),
      child: Shortcuts(
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.arrowUp): _PlayPageArrowIntent(
            TraversalDirection.up,
          ),
          SingleActivator(LogicalKeyboardKey.arrowDown): _PlayPageArrowIntent(
            TraversalDirection.down,
          ),
          SingleActivator(LogicalKeyboardKey.arrowLeft): _PlayPageArrowIntent(
            TraversalDirection.left,
          ),
          SingleActivator(LogicalKeyboardKey.arrowRight): _PlayPageArrowIntent(
            TraversalDirection.right,
          ),
        },
        child: Actions(
          actions: <Type, Action<Intent>>{
            _PlayPageArrowIntent: _PlayPageArrowAction(),
          },
          child: Listener(
            onPointerDown: (_) => _handleUserInteraction(autoHideEnabled),
            onPointerMove: (_) => _handleUserInteraction(autoHideEnabled),
            onPointerHover: (_) => _handleUserInteraction(autoHideEnabled),
            onPointerSignal: (_) => _handleUserInteraction(autoHideEnabled),
            child: MouseRegion(
              cursor: _isHidden ? SystemMouseCursors.none : MouseCursor.defer,
              onHover: (_) => _handleUserInteraction(autoHideEnabled),
              child: Scaffold(
                endDrawer: const PlayingQueueDrawer(),
                body: BackgroundBlurWidget(
                  child: Column(
                    children: [
                      // 标题栏
                      AnimatedOpacity(
                        duration: const Duration(milliseconds: 300),
                        opacity: _isHidden ? 0.0 : 1.0,
                        child: IgnorePointer(
                          ignoring: _isHidden,
                          child: Builder(
                            builder: (BuildContext context) {
                              return AppWindowTitleBar(
                                onSettingsPressed: () {
                                  Scaffold.of(context).openDrawer();
                                  TvFocusController.instance
                                      .scheduleFocusInDrawer();
                                },
                              );
                            },
                          ),
                        ),
                      ),
                      // 主内容区域
                      Expanded(
                        child: isPortrait
                            ? // 竖屏：显示歌词和底部播放控制
                              Column(
                                children: [
                                  // 歌词区域
                                  Expanded(
                                    child: Padding(
                                      padding: EdgeInsets.all(20 * scale),
                                      child: Center(
                                        child: Builder(
                                          builder: (context) {
                                            final playlistNotifier = context
                                                .watch<
                                                  PlaylistContentNotifier
                                                >();
                                            final currentLyrics =
                                                playlistNotifier.currentLyrics;
                                            if (currentLyrics.isEmpty) {
                                              return const Center(
                                                child: Text(
                                                  '无歌词数据',
                                                  style: TextStyle(
                                                    fontSize: 20,
                                                    color: Colors.grey,
                                                  ),
                                                ),
                                              );
                                            }
                                            return StreamBuilder<int>(
                                              stream: playlistNotifier
                                                  .lyricLineIndexStream,
                                              initialData: playlistNotifier
                                                  .currentLyricLineIndex,
                                              builder: (context, snapshot) {
                                                // 歌词行是 TextButton，原本每行都能拿焦点。
                                                // 遥控器会把初始焦点落在歌词上、按左右又丢焦点；
                                                // 这里让歌词退出 D-pad 焦点链（鼠标 / 触摸点击
                                                // seek 不受影响），焦点只落在播放控件上。
                                                return ExcludeFocus(
                                                  child: LyricsView(
                                                    maxLinesPerLyric: context
                                                        .watch<
                                                          SettingsProvider
                                                        >()
                                                        .maxLinesPerLyric,
                                                    onTapLine: (index) {
                                                      playlistNotifier
                                                          .seekToLyricLine(
                                                            index,
                                                          );
                                                    },
                                                  ),
                                                );
                                              },
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                  ),
                                  // 底部播放控制栏
                                  AnimatedOpacity(
                                    duration: const Duration(milliseconds: 300),
                                    opacity: _isHidden ? 0.0 : 1.0,
                                    child: IgnorePointer(
                                      ignoring: _isHidden,
                                      child: const PortraitPlaybar(),
                                    ),
                                  ),
                                ],
                              )
                            : LayoutBuilder(
                                builder: (context, constraints) {
                                  final width = constraints.maxWidth;
                                  // Give the controls their touch width when the lyrics
                                  // can still use at least half of the horizontal space.
                                  final preferredInset = 80 * scale;
                                  final controlWidth =
                                      Playbar.minimumControlsWidth(scale);
                                  final inset = math.min(
                                    preferredInset,
                                    math.max(0.0, width * 0.54 - controlWidth),
                                  );
                                  final available = width - inset;
                                  final playerWidth = math.min(
                                    width * 0.54,
                                    math.max(available * 0.4, controlWidth),
                                  );
                                  return Row(
                                    children: [
                                      SizedBox(width: inset),
                                      // 左侧歌曲信息和播放控制区域
                                      SizedBox(
                                        width: playerWidth,
                                        child: Padding(
                                          padding: EdgeInsets.only(
                                            top: 10 * scale,
                                            bottom: 55 * scale,
                                          ),
                                          child: Center(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.center,
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                // Give the controls their full height and
                                                // let the cover use the remaining space.
                                                Flexible(
                                                  child: Consumer<PlaylistContentNotifier>(
                                                    builder:
                                                        (
                                                          context,
                                                          playlistNotifier,
                                                          child,
                                                        ) {
                                                          final currentSong =
                                                              playlistNotifier
                                                                  .currentSong;
                                                          // B 站 / 网盘歌曲只带封面 URL，这里按需下载回填。
                                                          _ensureArtwork(
                                                            currentSong,
                                                          );
                                                          final embedded =
                                                              currentSong
                                                                  ?.albumArt;
                                                          final Uint8List?
                                                          coverArt =
                                                              (embedded !=
                                                                      null &&
                                                                  embedded
                                                                      .isNotEmpty)
                                                              ? embedded
                                                              : (_artworkSongPath ==
                                                                        currentSong
                                                                            ?.filePath
                                                                    ? _networkArtwork
                                                                    : null);
                                                          return LayoutBuilder(
                                                            builder:
                                                                (
                                                                  context,
                                                                  constraints,
                                                                ) {
                                                                  final w =
                                                                      constraints
                                                                          .maxWidth;
                                                                  // 基于窗口分辨率缩放系数计算封面大小，同时不超过父容器宽度
                                                                  final double
                                                                  baseImageSize =
                                                                      310.0 *
                                                                      scale;
                                                                  final double
                                                                  imageSize =
                                                                      math.min(
                                                                        w,
                                                                        baseImageSize,
                                                                      );

                                                                  // 歌曲名 / 作曲家：这是最重要的视觉对齐项。
                                                                  //
                                                                  // 历史问题：原实现 (imageSize*0.05).clamp(20/visual,
                                                                  // 32/visual) 在电视分辨率下恒命中下限 20/visual；
                                                                  // v1.5.0 误把「锁到桌面基准 20/visual」当成修复，
                                                                  // 数值与该下限完全相同，A/B 截图证明像素零变化。
                                                                  //
                                                                  // 真正原因：电视把 720p 画面放大到 1080p 面板，
                                                                  // 同样的逻辑字号在物理上被放大，观感明显大于电脑窗口。
                                                                  // 因此这里显式降到 15 / 10.5「视觉像素」，且不再经过
                                                                  // 任何 clamp（避免又被下限吃掉），按 1/visualScale
                                                                  // 转成逻辑像素。桌面端 visualScale=1.0。
                                                                  final double
                                                                  titleFontSize =
                                                                      15.0 /
                                                                      visual;
                                                                  final double
                                                                  artistFontSize =
                                                                      10.5 /
                                                                      visual;

                                                                  final borderRadius =
                                                                      BorderRadius.circular(
                                                                        12,
                                                                      );
                                                                  const Widget
                                                                  fallback = Icon(
                                                                    Icons
                                                                        .music_note,
                                                                    size: 72,
                                                                    color: Colors
                                                                        .black12,
                                                                  );

                                                                  return Column(
                                                                    mainAxisSize:
                                                                        MainAxisSize
                                                                            .min,
                                                                    crossAxisAlignment:
                                                                        CrossAxisAlignment
                                                                            .center,
                                                                    children: [
                                                                      Flexible(
                                                                        child: SizedBox(
                                                                          width:
                                                                              imageSize,
                                                                          child: Column(
                                                                            mainAxisSize:
                                                                                MainAxisSize.min,
                                                                            crossAxisAlignment:
                                                                                CrossAxisAlignment.stretch,
                                                                            children: [
                                                                              SizedBox(
                                                                                height:
                                                                                    45 *
                                                                                    scale,
                                                                              ),
                                                                              // 歌曲标题
                                                                              AnimatedAlign(
                                                                                duration: const Duration(
                                                                                  milliseconds: 500,
                                                                                ),
                                                                                curve: Curves.easeInOut,
                                                                                alignment: _isHidden
                                                                                    ? Alignment.centerLeft
                                                                                    : Alignment.center,
                                                                                child: AnimatedPadding(
                                                                                  duration: const Duration(
                                                                                    milliseconds: 500,
                                                                                  ),
                                                                                  curve: Curves.easeInOut,
                                                                                  padding: EdgeInsets.only(
                                                                                    left: _isHidden
                                                                                        ? 2.0 *
                                                                                              scale
                                                                                        : 0.0,
                                                                                  ),
                                                                                  child: Text(
                                                                                    currentSong?.title ??
                                                                                        '未知歌曲',
                                                                                    style: TextStyle(
                                                                                      fontSize: titleFontSize,
                                                                                      fontWeight: FontWeight.w600,
                                                                                    ),
                                                                                    textAlign: _isHidden
                                                                                        ? TextAlign.left
                                                                                        : TextAlign.center,
                                                                                    overflow: TextOverflow.ellipsis,
                                                                                    maxLines: 1,
                                                                                    softWrap: false,
                                                                                  ),
                                                                                ),
                                                                              ),
                                                                              // 艺术家
                                                                              AnimatedAlign(
                                                                                duration: const Duration(
                                                                                  milliseconds: 500,
                                                                                ),
                                                                                curve: Curves.easeInOut,
                                                                                alignment: _isHidden
                                                                                    ? Alignment.centerLeft
                                                                                    : Alignment.center,
                                                                                child: AnimatedPadding(
                                                                                  duration: const Duration(
                                                                                    milliseconds: 500,
                                                                                  ),
                                                                                  curve: Curves.easeInOut,
                                                                                  padding: EdgeInsets.only(
                                                                                    left: _isHidden
                                                                                        ? 2.0 *
                                                                                              scale
                                                                                        : 0.0,
                                                                                  ),
                                                                                  child: Text(
                                                                                    currentSong !=
                                                                                            null
                                                                                        ? context
                                                                                                  .watch<
                                                                                                    SettingsProvider
                                                                                                  >()
                                                                                                  .showAlbumName
                                                                                              ? '${currentSong.artist} - ${currentSong.album}'
                                                                                              : currentSong.artist
                                                                                        : '未知歌手',
                                                                                    style: TextStyle(
                                                                                      fontSize: artistFontSize,
                                                                                      color:
                                                                                          Theme.of(
                                                                                            context,
                                                                                          ).colorScheme.onSurface.withValues(
                                                                                            alpha: 0.7,
                                                                                          ),
                                                                                    ),
                                                                                    textAlign: _isHidden
                                                                                        ? TextAlign.left
                                                                                        : TextAlign.center,
                                                                                    maxLines: 1,
                                                                                    overflow: TextOverflow.clip,
                                                                                    softWrap: false,
                                                                                  ),
                                                                                ),
                                                                              ),
                                                                              SizedBox(
                                                                                height:
                                                                                    6 *
                                                                                    scale,
                                                                              ),
                                                                              // 专辑封面
                                                                              Flexible(
                                                                                child: LayoutBuilder(
                                                                                  builder:
                                                                                      (
                                                                                        context,
                                                                                        constraints,
                                                                                      ) => Center(
                                                                                        heightFactor: 1,
                                                                                        child: SizedBox.square(
                                                                                          dimension: math.min(
                                                                                            imageSize,
                                                                                            constraints.maxHeight,
                                                                                          ),
                                                                                          child: DecoratedBox(
                                                                                            decoration: BoxDecoration(
                                                                                              borderRadius: borderRadius,
                                                                                              boxShadow: [
                                                                                                BoxShadow(
                                                                                                  color: Colors.black.withValues(
                                                                                                    alpha: 0.3,
                                                                                                  ),
                                                                                                  blurRadius: 12,
                                                                                                  offset: const Offset(
                                                                                                    0,
                                                                                                    2,
                                                                                                  ),
                                                                                                ),
                                                                                              ],
                                                                                            ),
                                                                                            child: ClipRRect(
                                                                                              borderRadius: borderRadius,
                                                                                              child: AspectRatio(
                                                                                                aspectRatio: 1,
                                                                                                child:
                                                                                                    (coverArt !=
                                                                                                            null &&
                                                                                                        coverArt.isNotEmpty)
                                                                                                    ? Image.memory(
                                                                                                        coverArt,
                                                                                                        // 按方形容器等比裁切缩放；B 站封面
                                                                                                        // 多为 16:9，cover 保证不变形。
                                                                                                        fit: BoxFit.cover,
                                                                                                        cacheWidth:
                                                                                                            (imageSize *
                                                                                                                    2)
                                                                                                                .round(),
                                                                                                        filterQuality: FilterQuality.medium,
                                                                                                        errorBuilder:
                                                                                                            (
                                                                                                              _,
                                                                                                              __,
                                                                                                              ___,
                                                                                                            ) => fallback,
                                                                                                      )
                                                                                                    : const ColoredBox(
                                                                                                        color: Colors.black12,
                                                                                                        child: Center(
                                                                                                          child: fallback,
                                                                                                        ),
                                                                                                      ),
                                                                                              ),
                                                                                            ),
                                                                                          ),
                                                                                        ),
                                                                                      ),
                                                                                ),
                                                                              ),
                                                                            ],
                                                                          ),
                                                                        ),
                                                                      ),
                                                                      SizedBox(
                                                                        height:
                                                                            8 *
                                                                            scale,
                                                                      ),
                                                                      // 播放控制区域
                                                                      AnimatedOpacity(
                                                                        duration: const Duration(
                                                                          milliseconds:
                                                                              300,
                                                                        ),
                                                                        opacity:
                                                                            _isHidden
                                                                            ? 0.0
                                                                            : 1.0,
                                                                        child: IgnorePointer(
                                                                          ignoring:
                                                                              _isHidden,
                                                                          child:
                                                                              const Playbar(),
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  );
                                                                },
                                                          );
                                                        },
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                      // 歌词区域
                                      Expanded(
                                        child: Padding(
                                          padding: EdgeInsets.only(
                                            left: math.min(
                                              preferredInset,
                                              width * 0.1,
                                            ),
                                            right: math.min(
                                              preferredInset,
                                              width * 0.1,
                                            ),
                                            top: 20 * scale,
                                            bottom: 40 * scale,
                                          ),
                                          child: Center(
                                            child: Builder(
                                              builder: (context) {
                                                final playlistNotifier = context
                                                    .watch<
                                                      PlaylistContentNotifier
                                                    >();
                                                final currentLyrics =
                                                    playlistNotifier
                                                        .currentLyrics;
                                                if (currentLyrics.isEmpty) {
                                                  return const Center(
                                                    child: Text(
                                                      '无歌词数据',
                                                      style: TextStyle(
                                                        fontSize: 20,
                                                        color: Colors.grey,
                                                      ),
                                                    ),
                                                  );
                                                }
                                                return StreamBuilder<int>(
                                                  stream: playlistNotifier
                                                      .lyricLineIndexStream,
                                                  initialData: playlistNotifier
                                                      .currentLyricLineIndex,
                                                  builder: (context, snapshot) {
                                                    // 歌词行是 TextButton，原本每行都能拿焦点。
                                                    // 遥控器会把初始焦点落在歌词上、按左右又丢焦点；
                                                    // 这里让歌词退出 D-pad 焦点链（鼠标 / 触摸点击
                                                    // seek 不受影响），焦点只落在播放控件上。
                                                    return ExcludeFocus(
                                                      child: LyricsView(
                                                        maxLinesPerLyric: context
                                                            .watch<
                                                              SettingsProvider
                                                            >()
                                                            .maxLinesPerLyric,
                                                        onTapLine: (index) {
                                                          playlistNotifier
                                                              .seekToLyricLine(
                                                                index,
                                                              );
                                                        },
                                                      ),
                                                    );
                                                  },
                                                );
                                              },
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                      ),
                    ],
                  ),
                ),
                drawer: const LyricsSettingsDrawer(),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
