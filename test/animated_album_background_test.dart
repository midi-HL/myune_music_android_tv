import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_gradient/mesh_gradient.dart';
import 'package:myune_music/widgets/song_detail_page/animated_album_background.dart';
import 'package:myune_music/widgets/song_detail_page/artwork_palette_cache.dart';

const _colors = [
  Color(0xFFDC5078),
  Color(0xFF50B4E6),
  Color(0xFFB482DC),
  Color(0xFF78C896),
];

Future<Uint8List> _pixels(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(AnimatedAlbumBackground.compositeKey),
  );
  final image = (await tester.runAsync(() => boundary.toImage()))!;
  final data = (await tester.runAsync(
    () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
  ))!;
  final pixels = Uint8List.fromList(data.buffer.asUint8List());
  image.dispose();
  return pixels;
}

Future<Uint8List> _artwork(WidgetTester tester) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const size = Size(96, 96);
  for (var i = 0; i < _colors.length; i++) {
    canvas.drawRect(
      Rect.fromLTWH((i % 2) * 48, (i ~/ 2) * 48, 48, 48),
      Paint()..color = _colors[i],
    );
  }
  final picture = recorder.endRecording();
  final image = (await tester.runAsync(
    () => picture.toImage(size.width.toInt(), size.height.toInt()),
  ))!;
  final data = (await tester.runAsync(
    () => image.toByteData(format: ui.ImageByteFormat.png),
  ))!;
  final bytes = Uint8List.fromList(data.buffer.asUint8List());
  image.dispose();
  picture.dispose();
  return bytes;
}

Future<void> _decodeArtwork(WidgetTester tester, Uint8List artwork) async {
  await tester.runAsync(
    () =>
        precacheImage(MemoryImage(artwork), tester.element(find.byType(Image))),
  );
  await tester.pump();
}

Widget _background(
  Animation<double> animation, {
  bool dark = false,
  List<Color> colors = _colors,
  Uint8List? artwork,
  Size size = const Size(320, 180),
  Color? surface,
}) {
  return Center(
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: SizedBox(
        width: size.width,
        height: size.height,
        child: AnimatedAlbumBackground(
          animation: animation,
          colors: colors,
          // A translucent input still needs an opaque underpaint.
          backgroundColor:
              surface ??
              (dark ? const Color(0x80121620) : const Color(0x80E6E2E8)),
          isDarkTheme: dark,
          artwork: artwork,
          textureBlurSigma: 16,
        ),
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
      final artwork = await _artwork(tester);

      for (final size in [const Size(320, 180), const Size(96, 240)]) {
        await tester.pumpWidget(
          _background(controller, dark: dark, artwork: artwork, size: size),
        );
        await _decodeArtwork(tester, artwork);
        for (final phase in [0.0, 0.125, 0.25, 0.5, 0.75, 0.999]) {
          controller.value = phase;
          await tester.pump();
          final pixels = await _pixels(tester);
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
    final artwork = await _artwork(tester);
    await tester.pumpWidget(
      _background(controller, artwork: artwork, size: const Size(160, 90)),
    );
    await _decodeArtwork(tester, artwork);
    final first = await _pixels(tester);
    controller.value = 0.25;
    await tester.pump();
    final moved = await _pixels(tester);
    expect(moved, isNot(orderedEquals(first)));

    controller.value = 1;
    await tester.pump();
    final last = await _pixels(tester);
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
    final artwork = await _artwork(tester);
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
              artwork: artwork,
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
    await _decodeArtwork(tester, artwork);
    final initialPaints = foreground.paints;
    final initialPixels = await _pixels(tester);
    final texture = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(AnimatedAlbumBackground.textureKey),
    );
    final colourField = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(AnimatedAlbumBackground.colorFieldKey),
    );
    texture.debugResetMetrics();
    colourField.debugResetMetrics();
    controller.repeat();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(controller.value, greaterThan(0));
    expect(await _pixels(tester), isNot(orderedEquals(initialPixels)));
    expect(foregroundBuilds, 1);
    expect(foreground.paints, initialPaints);
    expect(find.byType(ImageFiltered), findsOneWidget);
    expect(
      texture.debugSymmetricPaintCount + texture.debugAsymmetricPaintCount,
      0,
    );
    expect(
      colourField.debugSymmetricPaintCount +
          colourField.debugAsymmetricPaintCount,
      greaterThan(0),
    );
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.byType(AnimatedBuilder), findsNothing);
    controller.stop();
  });

  for (final dark in [false, true]) {
    testWidgets(
      'composite keeps album colour and foreground contrast (dark: $dark)',
      (tester) async {
        final artwork = await _artwork(tester);
        final cache = ArtworkPaletteCache(extract: (_) async => _colors);
        addTearDown(cache.dispose);
        await cache.update(
          songPath: '/cover',
          artwork: artwork,
          isDarkTheme: dark,
        );
        await tester.pumpWidget(
          _background(
            const AlwaysStoppedAnimation(0.25),
            dark: dark,
            colors: cache.colors!,
            artwork: artwork,
            surface: dark ? const Color(0xFF121620) : const Color(0xFFE6E2E8),
          ),
        );
        await _decodeArtwork(tester, artwork);
        final pixels = await _pixels(tester);
        var totalSaturation = 0.0;
        var totalLightness = 0.0;
        var minimumContrast = double.infinity;
        final foreground = dark ? Colors.white : const Color(0xFF16141C);
        final foregroundLuminance = foreground.computeLuminance();
        final count = pixels.length ~/ 4;
        for (var offset = 0; offset < pixels.length; offset += 4) {
          final color = Color.fromARGB(
            pixels[offset + 3],
            pixels[offset],
            pixels[offset + 1],
            pixels[offset + 2],
          );
          final hsl = HSLColor.fromColor(color);
          totalSaturation += hsl.saturation;
          totalLightness += hsl.lightness;
          final luminance = color.computeLuminance();
          final contrast = dark
              ? (foregroundLuminance + 0.05) / (luminance + 0.05)
              : (luminance + 0.05) / (foregroundLuminance + 0.05);
          if (contrast < minimumContrast) minimumContrast = contrast;
        }
        expect(totalSaturation / count, greaterThan(dark ? 0.15 : 0.06));
        expect(
          totalLightness / count,
          dark ? inInclusiveRange(0.12, 0.32) : inInclusiveRange(0.6, 0.86),
        );
        expect(minimumContrast, greaterThanOrEqualTo(4.5));
      },
    );
  }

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

  testWidgets('advanced mode restores the animated mesh shader', (
    tester,
  ) async {
    final controller = AnimationController(
      vsync: tester,
      duration: const Duration(seconds: 10),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: 320,
            height: 180,
            child: AnimatedAlbumBackground(
              animation: controller,
              colors: _colors,
              backgroundColor: const Color(0xFF121620),
              isDarkTheme: true,
              compatibilityMode: false,
            ),
          ),
        ),
      ),
    );
    expect(find.byType(MeshGradient), findsOneWidget);
    expect(find.byType(ImageFiltered), findsNothing);
    expect(find.byKey(AnimatedAlbumBackground.textureKey), findsNothing);
    controller.repeat(reverse: true);
    await tester.pump(const Duration(seconds: 1));
    controller.stop();
    expect(tester.takeException(), isNull);
  });
}
