import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';
import 'package:provider/provider.dart';
import 'package:rxdart/rxdart.dart';
import '../../page/playlist/playlist_content_notifier.dart';
import '../volume_control_state.dart';
import '../balance_rate_control.dart';
import '../play_pause_button.dart';
import '../play_mode_button.dart';
import '../../tv/tv_focus_nav.dart';
import '../ui_scale_scope.dart';

// 格式化时间函数
String _formatDuration(Duration duration) {
  if (duration == Duration.zero) return '00:00';
  String twoDigits(int n) => n.toString().padLeft(2, '0');
  final minutes = twoDigits(duration.inMinutes.remainder(60));
  final seconds = twoDigits(duration.inSeconds.remainder(60));
  return "$minutes:$seconds";
}

// 歌词显示设置入口。桌面端原本挂在窗口标题栏上，而 Android 上标题栏
// 返回 SizedBox.shrink()，入口随窗口化一起消失；这里补回播放控制排，
// 抽屉本身由 SongDetailPage 的 Scaffold.drawer 提供。
Widget buildLyricsSettingsButton(
  BuildContext context, {
  required Color color,
  required double size,
}) {
  return IconButton(
    icon: Icon(Icons.text_format, color: color, size: size),
    iconSize: size,
    tooltip: '歌词显示设置',
    onPressed: () {
      TvOverlayRegistry.instance.closeAll();
      Scaffold.of(context).openDrawer();
      TvFocusController.instance.scheduleFocusInDrawer();
    },
  );
}

class Playbar extends StatefulWidget {
  const Playbar({super.key});

  static double minimumControlsWidth(double scale) {
    // IconButton reserves a 48dp target, and larger icons need their padding.
    return const [
      28,
      36,
      28,
      24,
      24,
      24,
      23,
      23,
    ].fold(0.0, (total, size) => total + math.max(48.0, size * scale + 16.0));
  }

  @override
  State<Playbar> createState() => _PlaybarState();
}

class _PlaybarState extends State<Playbar> {
  double _currentSliderValue = 0.0;
  bool _isDraggingSlider = false; // 判断用户是否正在拖动滑块
  int _dragSessionId = 0;

  @override
  void initState() {
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
  }

  @override
  void dispose() {
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final Color onBarColor = colorScheme.onSurface;
    final Color accentColor = colorScheme.primary;

    // 与播放页共用同一缩放系数：按窗口面积平滑缩放 + 反向补偿 Android/TV
    // 全局 UI 缩放，保证控件栏的字号 / 进度条 / 图标与桌面端比例一致。
    final double scale = playPageScale(context);

    // 顶级 Consumer，确保 Playbar 整体能响应 PlaylistContentNotifier 的变化
    return Consumer<PlaylistContentNotifier>(
      builder: (context, playlistNotifier, child) {
        final Player player = playlistNotifier.mediaPlayer;

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 播放时间显示
            StreamBuilder<Duration?>(
              stream: player.stream.position.throttleTime(
                const Duration(milliseconds: 200),
              ), // 监听当前位置
              initialData:
                  playlistNotifier.currentPosition, // 使用 Notifier 中的同步数据
              builder: (context, positionSnapshot) {
                final currentPosition = positionSnapshot.data ?? Duration.zero;
                return StreamBuilder<Duration?>(
                  stream: player.stream.duration, // 监听总时长
                  initialData:
                      playlistNotifier.totalDuration, // 使用 Notifier 中的同步数据
                  builder: (context, totalDurationSnapshot) {
                    final totalDuration =
                        totalDurationSnapshot.data ?? Duration.zero;
                    return RepaintBoundary(
                      child: Text(
                        '${_formatDuration(currentPosition)} / ${_formatDuration(totalDuration)}',
                        style: TextStyle(
                          color: onBarColor.withValues(alpha: 0.7),
                          fontSize: 12 * scale,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
            SizedBox(height: 8 * scale),
            // 进度条
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2.0 * scale,
                thumbShape: RoundSliderThumbShape(
                  enabledThumbRadius: 6.0 * scale,
                ),
                overlayShape: SliderComponentShape.noOverlay,
                activeTrackColor: accentColor,
                inactiveTrackColor: onBarColor.withValues(alpha: 0.7),
                thumbColor: accentColor,
                showValueIndicator: ShowValueIndicator.onDrag,
              ),
              child: StreamBuilder<Duration?>(
                stream: player.stream.position.throttleTime(
                  const Duration(milliseconds: 200),
                ),
                initialData: player.state.position,
                builder: (context, snapshot) {
                  final currentPosition = snapshot.data ?? Duration.zero;
                  final totalDuration = player.state.duration;
                  double sliderValue = 0.0;

                  if (_isDraggingSlider) {
                    sliderValue = _currentSliderValue;
                  } else {
                    sliderValue = totalDuration.inMilliseconds == 0
                        ? 0.0
                        : currentPosition.inMilliseconds /
                              totalDuration.inMilliseconds;
                  }

                  // TV 上进度条不参与键盘焦点遍历，避免 Slider 吞掉方向键。
                  return TvPointerOnlySlider(
                    child: Slider(
                      value: sliderValue.clamp(0.0, 1.0),
                      min: 0.0,
                      max: 1.0,
                      label: _isDraggingSlider
                          ? _formatDuration(
                              Duration(
                                milliseconds:
                                    (player.state.duration.inMilliseconds *
                                            sliderValue)
                                        .round(),
                              ),
                            )
                          : null,
                      onChanged: (double newValue) {
                        setState(() {
                          _isDraggingSlider = true;
                          _currentSliderValue = newValue;
                        });
                      },
                      onChangeStart: (double startValue) {
                        _dragSessionId++;
                        _isDraggingSlider = true; // 开始拖动
                      },
                      onChangeEnd: (double endValue) async {
                        final currentSessionId = _dragSessionId;
                        final totalDuration = player.state.duration;
                        final seekPosition = Duration(
                          milliseconds:
                              (totalDuration.inMilliseconds * endValue).round(),
                        );
                        player.seek(seekPosition); // 拖动结束后才实际 seek
                        await Future.delayed(const Duration(milliseconds: 200));
                        if (mounted && _dragSessionId == currentSessionId) {
                          setState(() {
                            _isDraggingSlider = false; // 结束拖动
                            _currentSliderValue =
                                totalDuration.inMilliseconds == 0
                                ? 0.0
                                : seekPosition.inMilliseconds /
                                      totalDuration.inMilliseconds;
                          });
                        }
                      },
                    ),
                  );
                },
              ),
            ),
            SizedBox(height: 4 * scale),
            // 播放控制按钮
            LayoutBuilder(
              builder: (context, constraints) {
                final controls = Row(
                  mainAxisAlignment:
                      MainAxisAlignment.spaceBetween, // 使左右两边的内容分别对齐到两端
                  children: [
                    // 左侧
                    Row(
                      mainAxisSize: MainAxisSize.min, // 确保这个Row只占用必要的空间
                      children: [
                        // 上一首
                        IconButton(
                          icon: Icon(
                            Icons.skip_previous,
                            color: onBarColor,
                            size: 28 * scale,
                          ),
                          onPressed: () => playlistNotifier.playPrevious(),
                        ),
                        // 播放/暂停按钮
                        StreamBuilder<bool>(
                          stream: player.stream.playing,
                          initialData: playlistNotifier.isPlaying,
                          builder: (context, snapshot) {
                            final isPlaying = snapshot.data ?? false;
                            return PlayPauseButton(
                              isPlaying: isPlaying,
                              color: accentColor,
                              size: 36.0 * scale,
                              onPressed: isPlaying
                                  ? playlistNotifier.pause
                                  : playlistNotifier.play,
                            );
                          },
                        ),
                        // 下一首
                        IconButton(
                          icon: Icon(
                            Icons.skip_next,
                            color: onBarColor,
                            size: 28 * scale,
                          ),
                          onPressed: () => playlistNotifier.playNext(),
                        ),
                      ],
                    ),
                    // 右侧
                    Row(
                      mainAxisSize: MainAxisSize.min, // 确保这个Row只占用必要的空间
                      children: [
                        // 随机播放按钮 (现在放在右侧功能键组)
                        Consumer<PlaylistContentNotifier>(
                          builder: (context, notifier, _) {
                            return PlayModeButton(
                              playMode: notifier.playMode,
                              color: onBarColor.withValues(alpha: 0.7),
                              activeColor: accentColor,
                              size: 24.0 * scale,
                              onPressed: () {
                                notifier.togglePlayMode();
                              },
                            );
                          },
                        ),
                        // 音量控制
                        VolumeControl(
                          player: player,
                          iconColor: onBarColor,
                          size: 24.0 * scale,
                        ),
                        // // 声道平衡、倍速控制
                        BalanceRateControl(
                          player: player,
                          iconColor: onBarColor,
                          size: 24.0 * scale,
                        ),
                        // 播放列表
                        IconButton(
                          icon: const Icon(Icons.lyrics_outlined),
                          iconSize: 23 * scale,
                          tooltip: '播放列表',
                          onPressed: () {
                            // 打开右侧抽屉
                            TvOverlayRegistry.instance.closeAll();
                            Scaffold.of(context).openEndDrawer();
                            TvFocusController.instance.scheduleFocusInDrawer();
                          },
                        ),
                        // 歌词显示设置（原窗口标题栏入口在 Android 上被移除）
                        buildLyricsSettingsButton(
                          context,
                          color: onBarColor.withValues(alpha: 0.7),
                          size: 23 * scale,
                        ),
                      ],
                    ),
                  ],
                );
                final minWidth = Playbar.minimumControlsWidth(scale);
                if (constraints.maxWidth >= minWidth) return controls;
                return SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(width: minWidth, child: controls),
                );
              },
            ),
          ],
        );
      },
    );
  }
}

// 竖屏模式下的底部播放控制栏
class PortraitPlaybar extends StatefulWidget {
  const PortraitPlaybar({super.key});

  @override
  State<PortraitPlaybar> createState() => _PortraitPlaybarState();
}

class _PortraitPlaybarState extends State<PortraitPlaybar> {
  double _currentSliderValue = 0.0;
  bool _isDraggingSlider = false; // 判断用户是否正在拖动滑块
  int _dragSessionId = 0;

  @override
  void initState() {
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
  }

  @override
  void dispose() {
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final Color onBarColor = colorScheme.onSurface;
    final Color accentColor = colorScheme.primary;

    // 与播放页共用同一缩放系数：按窗口面积平滑缩放 + 反向补偿 Android/TV
    // 全局 UI 缩放，保证控件栏的字号 / 进度条 / 图标与桌面端比例一致。
    final double scale = playPageScale(context);

    // 顶级 Consumer，确保 Playbar 整体能响应 PlaylistContentNotifier 的变化
    return Consumer<PlaylistContentNotifier>(
      builder: (context, playlistNotifier, child) {
        final Player player = playlistNotifier.mediaPlayer;

        return Padding(
          padding: EdgeInsets.fromLTRB(24 * scale, 0, 24 * scale, 12 * scale),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 播放时间显示
              StreamBuilder<Duration?>(
                stream: player.stream.position.throttleTime(
                  const Duration(milliseconds: 200),
                ), // 监听当前位置
                initialData:
                    playlistNotifier.currentPosition, // 使用 Notifier 中的同步数据
                builder: (contextEntertainment, positionSnapshot) {
                  final currentPosition =
                      positionSnapshot.data ?? Duration.zero;
                  return StreamBuilder<Duration?>(
                    stream: player.stream.duration, // 监听总时长
                    initialData:
                        playlistNotifier.totalDuration, // 使用 Notifier 中的同步数据
                    builder: (context, totalDurationSnapshot) {
                      final totalDuration =
                          totalDurationSnapshot.data ?? Duration.zero;
                      return RepaintBoundary(
                        child: Text(
                          '${_formatDuration(currentPosition)} / ${_formatDuration(totalDuration)}',
                          style: TextStyle(
                            color: onBarColor.withValues(alpha: 0.7),
                            fontSize: 12 * scale,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
              SizedBox(height: 8 * scale),
              // 进度条
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 2.0 * scale,
                  thumbShape: RoundSliderThumbShape(
                    enabledThumbRadius: 6.0 * scale,
                  ),
                  overlayShape: SliderComponentShape.noOverlay,
                  activeTrackColor: accentColor,
                  inactiveTrackColor: onBarColor.withValues(alpha: 0.7),
                  thumbColor: accentColor,
                  showValueIndicator: ShowValueIndicator.onDrag,
                ),
                child: StreamBuilder<Duration?>(
                  stream: player.stream.position.throttleTime(
                    const Duration(milliseconds: 200),
                  ),
                  initialData: player.state.position,
                  builder: (context, snapshot) {
                    final currentPosition = snapshot.data ?? Duration.zero;
                    final totalDuration = player.state.duration;
                    double sliderValue = 0.0;

                    if (_isDraggingSlider) {
                      sliderValue = _currentSliderValue;
                    } else {
                      sliderValue = totalDuration.inMilliseconds == 0
                          ? 0.0
                          : currentPosition.inMilliseconds /
                                totalDuration.inMilliseconds;
                    }

                    // TV 上进度条不参与键盘焦点遍历，避免 Slider 吞掉方向键。
                    return TvPointerOnlySlider(
                      child: Slider(
                        value: sliderValue.clamp(0.0, 1.0),
                        min: 0.0,
                        max: 1.0,
                        label: _isDraggingSlider
                            ? _formatDuration(
                                Duration(
                                  milliseconds:
                                      (player.state.duration.inMilliseconds *
                                              sliderValue)
                                          .round(),
                                ),
                              )
                            : null,
                        onChanged: (double newValue) {
                          setState(() {
                            _isDraggingSlider = true;
                            _currentSliderValue = newValue;
                          });
                        },
                        onChangeStart: (double startValue) {
                          _dragSessionId++;
                          _isDraggingSlider = true; // 开始拖动
                        },
                        onChangeEnd: (double endValue) async {
                          final currentSessionId = _dragSessionId;
                          final totalDuration = player.state.duration;
                          final seekPosition = Duration(
                            milliseconds:
                                (totalDuration.inMilliseconds * endValue)
                                    .round(),
                          );
                          player.seek(seekPosition); // 拖动结束后才实际 seek
                          await Future.delayed(
                            const Duration(milliseconds: 200),
                          );
                          if (mounted && _dragSessionId == currentSessionId) {
                            setState(() {
                              _isDraggingSlider = false; // 结束拖动
                              _currentSliderValue =
                                  totalDuration.inMilliseconds == 0
                                  ? 0.0
                                  : seekPosition.inMilliseconds /
                                        totalDuration.inMilliseconds;
                            });
                          }
                        },
                      ),
                    );
                  },
                ),
              ),
              SizedBox(height: 4 * scale),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  // 上一首
                  IconButton(
                    icon: Icon(
                      Icons.skip_previous,
                      color: onBarColor,
                      size: 28 * scale,
                    ),
                    onPressed: () => playlistNotifier.playPrevious(),
                  ),
                  SizedBox(width: 16 * scale),
                  // 播放/暂停
                  StreamBuilder<bool>(
                    stream: player.stream.playing,
                    initialData: playlistNotifier.isPlaying,
                    builder: (context, snapshot) {
                      final isPlaying = snapshot.data ?? false;
                      return PlayPauseButton(
                        isPlaying: isPlaying,
                        color: accentColor,
                        size: 36.0 * scale,
                        onPressed: isPlaying
                            ? playlistNotifier.pause
                            : playlistNotifier.play,
                      );
                    },
                  ),
                  SizedBox(width: 16 * scale),
                  // 下一首
                  IconButton(
                    icon: Icon(
                      Icons.skip_next,
                      color: onBarColor,
                      size: 28 * scale,
                    ),
                    onPressed: () => playlistNotifier.playNext(),
                  ),
                  SizedBox(width: 16 * scale),
                  // 歌词显示设置（竖屏分支同样补齐入口）
                  buildLyricsSettingsButton(
                    context,
                    color: onBarColor,
                    size: 23 * scale,
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
