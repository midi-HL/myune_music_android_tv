import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Soft, moving album colours using the engine's standard radial gradients.
///
/// Keeps the playback background off the custom mesh shader path on TV GPUs.
/// These broad, overlapping gradients need neither a per-frame blur nor
/// saveLayer. The opaque underpaint also covers every viewport edge.
class AnimatedAlbumBackground extends StatelessWidget {
  const AnimatedAlbumBackground({
    super.key,
    required this.animation,
    required this.colors,
    required this.backgroundColor,
    required this.isDarkTheme,
  });

  final Animation<double> animation;
  final List<Color> colors;
  final Color backgroundColor;
  final bool isDarkTheme;

  @override
  Widget build(BuildContext context) {
    assert(colors.length >= 4);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _AlbumBackgroundPainter(
            animation: animation,
            colors: colors,
            backgroundColor: backgroundColor,
            isDarkTheme: isDarkTheme,
          ),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

class _AlbumBackgroundPainter extends CustomPainter {
  _AlbumBackgroundPainter({
    required this.animation,
    required this.colors,
    required this.backgroundColor,
    required this.isDarkTheme,
  }) : _gradients = [
         for (final color in colors.take(4))
           RadialGradient(
             colors: [
               color.withValues(alpha: isDarkTheme ? 0.28 : 1.0),
               color.withValues(alpha: isDarkTheme ? 0.154 : 0.55),
               color.withValues(alpha: 0),
             ],
             stops: const [0, 0.45, 1],
           ),
       ],
       super(repaint: animation);

  final Animation<double> animation;
  final List<Color> colors;
  final Color backgroundColor;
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
    _paint
      ..shader = null
      ..color = backgroundColor.withAlpha(255);
    canvas.drawRect(bounds, _paint);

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
        oldDelegate.backgroundColor != backgroundColor ||
        oldDelegate.isDarkTheme != isDarkTheme ||
        !listEquals(oldDelegate.colors, colors);
  }
}
