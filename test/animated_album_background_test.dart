import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myune_music/widgets/song_detail_page/animated_album_background.dart';

const _colors = [
  Color(0xFFDC5078),
  Color(0xFF50B4E6),
  Color(0xFFB482DC),
  Color(0xFF78C896),
];

Future<Uint8List> _pixels(WidgetTester tester, [Size? size]) async {
  ui.Picture? picture;
  final ui.Image image;
  if (size == null) {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.descendant(
        of: find.byType(AnimatedAlbumBackground),
        matching: find.byType(RepaintBoundary),
      ),
    );
    image = (await tester.runAsync(() => boundary.toImage()))!;
  } else {
    final paint = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byType(AnimatedAlbumBackground),
        matching: find.byType(CustomPaint),
      ),
    );
    final recorder = ui.PictureRecorder();
    paint.painter!.paint(Canvas(recorder), size);
    final recordedPicture = recorder.endRecording();
    picture = recordedPicture;
    image = (await tester.runAsync(
      () => recordedPicture.toImage(size.width.toInt(), size.height.toInt()),
    ))!;
  }
  final data = (await tester.runAsync(
    () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
  ))!;
  final pixels = Uint8List.fromList(data.buffer.asUint8List());
  image.dispose();
  picture?.dispose();
  return pixels;
}

Widget _background(
  Animation<double> animation, {
  bool dark = false,
  List<Color> colors = _colors,
}) {
  return Directionality(
    textDirection: TextDirection.ltr,
    child: SizedBox(
      width: 320,
      height: 180,
      child: AnimatedAlbumBackground(
        animation: animation,
        colors: colors,
        // A translucent input still needs an opaque underpaint.
        backgroundColor: dark
            ? const Color(0x80121620)
            : const Color(0x80E6E2E8),
        isDarkTheme: dark,
      ),
    ),
  );
}

class _ForegroundPainter extends CustomPainter {
  int paints = 0;

  @override
  void paint(Canvas canvas, Size size) {
    paints++;
    canvas.drawRect(
      const Rect.fromLTWH(20, 20, 40, 40),
      Paint()..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(covariant _ForegroundPainter oldDelegate) => false;
}

void main() {
  for (final dark in [false, true]) {
    testWidgets('frames fully cover wide and tall viewports (dark: $dark)', (
      tester,
    ) async {
      final controller = AnimationController(vsync: tester);
      addTearDown(controller.dispose);
      await tester.pumpWidget(_background(controller, dark: dark));

      for (final size in [const Size(320, 180), const Size(96, 240)]) {
        for (final phase in [0.0, 0.125, 0.25, 0.5, 0.75, 0.999]) {
          controller.value = phase;
          await tester.pump();
          final pixels = await _pixels(tester, size);
          final minima = [255, 255, 255, 255];
          var maxAlpha = 0;
          for (var offset = 0; offset < pixels.length; offset += 4) {
            for (var channel = 0; channel < 4; channel++) {
              if (pixels[offset + channel] < minima[channel]) {
                minima[channel] = pixels[offset + channel];
              }
            }
            if (pixels[offset + 3] > maxAlpha) {
              maxAlpha = pixels[offset + 3];
            }
          }
          expect(minima[3], 255, reason: '$size, phase $phase');
          expect(maxAlpha, 255, reason: '$size, phase $phase');
          // All input channels exceed this bound. An unpainted/black tile
          // would violate it even if it happened to be fully opaque.
          expect(minima[0], greaterThanOrEqualTo(dark ? 18 : 80));
          expect(minima[1], greaterThanOrEqualTo(dark ? 22 : 80));
          expect(minima[2], greaterThanOrEqualTo(dark ? 32 : 80));
        }
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('colours move and join at the loop without a visual jump', (
    tester,
  ) async {
    final controller = AnimationController(vsync: tester);
    addTearDown(controller.dispose);
    await tester.pumpWidget(_background(controller));
    const size = Size(160, 90);
    final first = await _pixels(tester, size);
    controller.value = 0.25;
    await tester.pump();
    final moved = await _pixels(tester, size);
    expect(moved, isNot(orderedEquals(first)));

    controller.value = 1;
    await tester.pump();
    final last = await _pixels(tester, size);
    var maxDifference = 0;
    for (var i = 0; i < first.length; i++) {
      final difference = (first[i] - last[i]).abs();
      if (difference > maxDifference) maxDifference = difference;
    }
    expect(maxDifference, lessThanOrEqualTo(1));
  });

  testWidgets('animation repaints the background without repainting content', (
    tester,
  ) async {
    final controller = AnimationController(
      vsync: tester,
      duration: const Duration(seconds: 20),
    );
    addTearDown(controller.dispose);
    final foreground = _ForegroundPainter();
    var foregroundBuilds = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedAlbumBackground(
              animation: controller,
              colors: _colors,
              backgroundColor: Colors.white,
              isDarkTheme: false,
            ),
            Builder(
              builder: (_) {
                foregroundBuilds++;
                return CustomPaint(painter: foreground);
              },
            ),
          ],
        ),
      ),
    );
    final initialPaints = foreground.paints;
    final initialPixels = await _pixels(tester);
    controller.repeat();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(controller.value, greaterThan(0));
    expect(await _pixels(tester), isNot(orderedEquals(initialPixels)));
    expect(foregroundBuilds, 1);
    expect(foreground.paints, initialPaints);
    expect(find.byType(ImageFiltered), findsNothing);
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.byType(AnimatedBuilder), findsNothing);
    controller.stop();
  });

  testWidgets('new album colours and theme repaint at a stopped phase', (
    tester,
  ) async {
    const animation = AlwaysStoppedAnimation(0.25);
    await tester.pumpWidget(_background(animation));
    final light = await _pixels(tester);
    await tester.pumpWidget(
      _background(animation, colors: _colors.reversed.toList()),
    );
    final changedAlbum = await _pixels(tester);
    expect(changedAlbum, isNot(orderedEquals(light)));
    await tester.pumpWidget(_background(animation, dark: true));
    final dark = await _pixels(tester);
    expect(dark, isNot(orderedEquals(light)));
  });
}
