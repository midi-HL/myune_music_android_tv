import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/tv/tv_focus.dart';
import 'package:myune_music/widgets/lyric_blur.dart';
import 'package:myune_music/widgets/lyrics_widget.dart';

const _mainText = 'Agypj 海岸';
const _translationText = 'gypj 译文';

int _lastPaintedRow(ByteData pixels, int imageWidth, Rect bounds) {
  final left = math.max(0, bounds.left.floor());
  final right = math.min(imageWidth, bounds.right.ceil());
  for (int y = bounds.bottom.floor() - 1; y >= bounds.top.ceil(); y--) {
    for (int x = left; x < right; x++) {
      final offset = (y * imageWidth + x) * 4;
      // The fixture is white text on black; include antialiased edge pixels.
      if (pixels.getUint8(offset) > 8 ||
          pixels.getUint8(offset + 1) > 8 ||
          pixels.getUint8(offset + 2) > 8) {
        return y;
      }
    }
  }
  throw TestFailure('No lyric pixels inside $bounds');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // Ahem hides real-font descent clipping. Use the font shipped in the app.
    final loader = FontLoader('misans')
      ..addFont(rootBundle.load('assets/fonts/MiSansVF.ttf'));
    await loader.load();
  });

  test('blurred and clear lyric styles reserve identical line metrics', () {
    final clear = buildLyricTextStyle(
      lineColor: Colors.white,
      fontSize: 30,
      fontWeight: const FontWeight(550),
      blurSigma: 0,
    );
    final blurred = buildLyricTextStyle(
      lineColor: Colors.white,
      fontSize: 30,
      fontWeight: const FontWeight(550),
      blurSigma: 3,
    );
    expect(clear.leadingDistribution, TextLeadingDistribution.even);
    expect(blurred.height, clear.height);
    expect(blurred.leadingDistribution, clear.leadingDistribution);
    expect(blurred.fontSize, clear.fontSize);
    expect(blurred.fontWeight, clear.fontWeight);
  });

  final surfaces = <({Size size, double scale})>[
    (size: const Size(640, 360), scale: 1),
    (size: const Size(1280, 720), scale: .8),
    (size: const Size(1280, 720), scale: 1),
    (size: const Size(1280, 720), scale: 1.3),
  ];
  for (final surface in surfaces) {
    for (final elastic in [false, true]) {
      for (final lineCount in [1, 2]) {
        testWidgets(
          '${surface.size.width.toInt()}x${surface.size.height.toInt()} '
          'TV scale ${surface.scale} elastic=$elastic $lineCount lyric lines '
          'keep descenders inside their paragraph',
          (tester) async {
            tester.view.physicalSize = surface.size;
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            SharedPreferences.setMockInitialValues({
              'autoAdjustLyricLayout': false,
              'enableLyricElasticScroll': elastic,
              'enableLyricBlur': false,
              'enableLyricFloatingAnimation': false,
              'addLyricPadding': false,
              'fontSize': 30.0,
              'lyricVerticalSpacing': 6.0,
              'lyricFontWeight': 550,
            });
            final settings = SettingsProvider();
            await settings.initializationFuture;
            addTearDown(settings.dispose);
            final captureKey = GlobalKey();
            final texts = [_mainText, if (lineCount == 2) _translationText];
            await tester.pumpWidget(
              ChangeNotifierProvider<SettingsProvider>.value(
                value: settings,
                child: MaterialApp(
                  theme: ThemeData(
                    fontFamily: 'misans',
                    colorScheme: const ColorScheme.dark(
                      primary: Colors.white,
                      onSurfaceVariant: Colors.white,
                    ),
                  ),
                  home: Scaffold(
                    backgroundColor: Colors.black,
                    body: RepaintBoundary(
                      key: captureKey,
                      child: TvUiScaler(
                        scale: surface.scale,
                        child: LyricsWidget(
                          lyrics: [
                            LyricLine(timestamp: Duration.zero, texts: texts),
                          ],
                          currentIndex: 0,
                          maxLinesPerLyric: lineCount,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            final boundary =
                captureKey.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final image = (await tester.runAsync(() => boundary.toImage()))!;
            try {
              final pixels = (await tester.runAsync(
                () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
              ))!;
              for (int i = 0; i < texts.length; i++) {
                final textFinder = find.text(texts[i]);
                expect(textFinder, findsOneWidget);
                final text = tester.widget<Text>(textFinder);
                final fontSize = text.style!.fontSize!;
                // Preserve the selected 30px main / 0.88 translation sizing.
                expect(
                  fontSize * surface.scale,
                  closeTo(i == 0 ? 30 : 26.4, .001),
                );
                expect(text.style!.fontWeight, const FontWeight(550));
                final paragraph = tester.renderObject<RenderParagraph>(
                  find.descendant(
                    of: textFinder,
                    matching: find.byType(RichText),
                  ),
                );
                final naturalMetrics = TextPainter(
                  text: TextSpan(
                    text: texts[i],
                    style: TextStyle(
                      fontFamily: 'misans',
                      fontSize: fontSize,
                      fontWeight: text.style!.fontWeight,
                    ),
                  ),
                  textDirection: TextDirection.ltr,
                )..layout(maxWidth: paragraph.size.width);
                try {
                  expect(
                    paragraph.size.height,
                    greaterThanOrEqualTo(naturalMetrics.height),
                    reason: 'Do not compress the shipped font ascent/descent',
                  );
                } finally {
                  naturalMetrics.dispose();
                }
                final bounds = Rect.fromPoints(
                  paragraph.localToGlobal(Offset.zero, ancestor: boundary),
                  paragraph.localToGlobal(
                    Offset(paragraph.size.width, paragraph.size.height),
                    ancestor: boundary,
                  ),
                );
                expect(bounds.top, greaterThanOrEqualTo(0));
                expect(bounds.bottom, lessThanOrEqualTo(image.height));
                final lastPaintedRow = _lastPaintedRow(
                  pixels,
                  image.width,
                  bounds,
                );
                expect(
                  bounds.bottom - (lastPaintedRow + 1),
                  greaterThanOrEqualTo(1),
                  reason: '${texts[i]} needs raster space below descenders',
                );
              }
            } finally {
              image.dispose();
            }
            await tester.pumpWidget(const SizedBox.shrink());
          },
          variant: TargetPlatformVariant({TargetPlatform.android}),
        );
      }
    }
  }
}
