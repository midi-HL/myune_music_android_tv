import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mesh_gradient/mesh_gradient.dart';

/// Soft, moving album colours using the engine's standard radial gradients.
///
/// Keeps the playback background off the custom mesh shader path on TV GPUs.
/// The album texture is blurred inside its own retained repaint boundary.
/// Only the standard gradients repaint on animation ticks; the image filter
/// and foreground stay static. An opaque underpaint covers every edge.
class AnimatedAlbumBackground extends StatelessWidget {
  const AnimatedAlbumBackground({
    super.key,
    required this.animation,
    required this.colors,
    required this.backgroundColor,
    required this.isDarkTheme,
    this.artwork,
    this.textureBlurSigma = 40,
    this.compatibilityMode = true,
  });

  final Animation<double> animation;
  final List<Color> colors;
  final Color backgroundColor;
  final bool isDarkTheme;
  final Uint8List? artwork;
  final double textureBlurSigma;
  final bool compatibilityMode;

  static const compositeKey = ValueKey('album-background-composite');
  static const textureKey = ValueKey('album-background-texture');
  static const colorFieldKey = ValueKey('album-background-colour-field');

  @override
  Widget build(BuildContext context) {
    assert(colors.length >= 4);
    return IgnorePointer(
      child: RepaintBoundary(
        key: compositeKey,
        child: ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: backgroundColor.withAlpha(255)),
              if (compatibilityMode && artwork != null)
                RepaintBoundary(
                  key: textureKey,
                  child: Opacity(
                    opacity: isDarkTheme ? 0.68 : 0.58,
                    child: ImageFiltered(
                      imageFilter: ui.ImageFilter.blur(
                        sigmaX: textureBlurSigma,
                        sigmaY: textureBlurSigma,
                        tileMode: TileMode.clamp,
                      ),
                      child: Image.memory(
                        artwork!,
                        fit: BoxFit.cover,
                        filterQuality: FilterQuality.medium,
                        gaplessPlayback: true,
                        errorBuilder: (context, error, stackTrace) =>
                            ColoredBox(color: backgroundColor.withAlpha(255)),
                      ),
                    ),
                  ),
                ),
              if (compatibilityMode)
                RepaintBoundary(
                  key: colorFieldKey,
                  child: CustomPaint(
                    painter: _AlbumBackgroundPainter(
                      animation: animation,
                      colors: colors,
                      isDarkTheme: isDarkTheme,
                    ),
                    child: const SizedBox.expand(),
                  ),
                )
              else
                _AdvancedMeshBackground(
                  animation: animation,
                  colors: colors,
                  isDarkTheme: isDarkTheme,
                ),
              ColoredBox(
                color: backgroundColor.withValues(
                  alpha: compatibilityMode
                      ? (isDarkTheme ? 0.4 : 0.3)
                      : (isDarkTheme ? 0.4 : 0.6),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AdvancedMeshBackground extends StatelessWidget {
  const _AdvancedMeshBackground({
    required this.animation,
    required this.colors,
    required this.isDarkTheme,
  });

  final Animation<double> animation;
  final List<Color> colors;
  final bool isDarkTheme;

  static const _gridPositions = [
    Offset(0.15, 0.2),
    Offset(0.85, 0.15),
    Offset(0.2, 0.85),
    Offset(0.8, 0.8),
  ];

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final time = animation.value * 2 * math.pi;
        final points = List<MeshGradientPoint>.generate(_gridPositions.length, (
          i,
        ) {
          final phase = switch (i) {
            0 => (math.sin(time), math.cos(time * 1.2)),
            1 => (math.cos(time * 0.9), math.sin(time * 1.1)),
            2 => (math.sin(time * 1.3), math.sin(time * 0.8)),
            _ => (math.cos(time * 1.1), math.cos(time * 1.4)),
          };
          const amplitude = 0.35;
          final position = _gridPositions[i];
          return MeshGradientPoint(
            position: Offset(
              (position.dx + amplitude * phase.$1).clamp(0.0, 1.0),
              (position.dy + amplitude * phase.$2).clamp(0.0, 1.0),
            ),
            color: colors[i].withValues(alpha: isDarkTheme ? 0.28 : 1.0),
          );
        });
        return MeshGradient(
          points: points,
          options: MeshGradientOptions(blend: 4, noiseIntensity: 0.1),
        );
      },
    );
  }
}

class _AlbumBackgroundPainter extends CustomPainter {
  _AlbumBackgroundPainter({
    required this.animation,
    required this.colors,
    required this.isDarkTheme,
  }) : _gradients = [
         for (final color in colors.take(4))
           RadialGradient(
             colors: [
               color.withValues(alpha: isDarkTheme ? 0.58 : 1.0),
               color.withValues(alpha: isDarkTheme ? 0.32 : 0.55),
               color.withValues(alpha: 0),
             ],
             stops: const [0, 0.45, 1],
           ),
       ],
       super(repaint: animation);

  final Animation<double> animation;
  final List<Color> colors;
  final bool isDarkTheme;
  final List<RadialGradient> _gradients;
  final Paint _paint = Paint();

  static const _centres = [
    Offset(0.20, 0.22),
    Offset(0.78, 0.22),
    Offset(0.23, 0.78),
    Offset(0.77, 0.76),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final bounds = Offset.zero & size;
    final time = animation.value * 2 * math.pi;
    final radius = size.shortestSide * 0.95;
    for (var i = 0; i < _centres.length; i++) {
      final origin = _centres[i];
      final phase = i * math.pi / 2;
      // Integer frequencies close the loop with continuous position/velocity.
      // The bounded orbits need no clamp, so they never stick/jump at an edge.
      final centre = Offset(
        (origin.dx + 0.14 * math.sin(time + phase)) * size.width,
        (origin.dy + 0.16 * math.cos(2 * time + phase)) * size.height,
      );
      _paint.shader = _gradients[i].createShader(
        Rect.fromCircle(center: centre, radius: radius),
      );
      canvas.drawRect(bounds, _paint);
    }
  }

  @override
  bool shouldRepaint(covariant _AlbumBackgroundPainter oldDelegate) {
    return oldDelegate.animation != animation ||
        oldDelegate.isDarkTheme != isDarkTheme ||
        !listEquals(oldDelegate.colors, colors);
  }
}
