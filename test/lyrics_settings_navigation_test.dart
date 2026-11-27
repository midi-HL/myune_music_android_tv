import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/tv/tv_device.dart';
import 'package:myune_music/tv/tv_focus_nav.dart';
import 'package:myune_music/widgets/lyrics_settings_drawer.dart';

Finder sliderAt(int index) => find.byType(TvAdjustableSlider).at(index);

FocusNode sliderFocus(WidgetTester tester, int index) => Focus.of(
  tester.element(
    find.descendant(of: sliderAt(index), matching: find.byType(Slider)),
  ),
);

Future<void> pumpDrawer(WidgetTester tester, SettingsProvider settings) async {
  // Give the real drawer enough height so this test concerns keyboard disabled
  // state, rather than a scroll position or a small-screen layout constraint.
  tester.view.physicalSize = const Size(1280, 1600);
  tester.view.devicePixelRatio = 1;
  final wasTv = TvDevice.isTv;
  TvDevice.isTv = true;
  addTearDown(() {
    tester.view.reset();
    TvDevice.isTv = wasTv;
    settings.dispose();
  });
  await tester.pumpWidget(
    ChangeNotifierProvider<SettingsProvider>.value(
      value: settings,
      child: const MaterialApp(
        home: Scaffold(body: TvFocusScope(child: LyricsSettingsDrawer())),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.pump(const Duration(milliseconds: 700));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'disabled lyric settings leave the remote focus chain and re-enable',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'autoAdjustLyricLayout': true,
        'enableLyricBlur': false,
        'fontSize': 20.0,
        'lyricVerticalSpacing': 6.0,
        'lyricBlurStrength': 2.0,
      });
      final settings = SettingsProvider();
      await settings.initializationFuture;
      await pumpDrawer(tester, settings);
      expect(tester.takeException(), isNull);

      for (final index in [0, 2, 3]) {
        final node = sliderFocus(tester, index);
        expect(
          tester.widget<TvAdjustableSlider>(sliderAt(index)).enabled,
          isFalse,
        );
        expect(node.canRequestFocus, isFalse);
        expect(
          tester
              .widget<Slider>(
                find.descendant(
                  of: sliderAt(index),
                  matching: find.byType(Slider),
                ),
              )
              .onChanged,
          isNull,
        );
        node.requestFocus();
        await tester.pump();
        expect(node.hasPrimaryFocus, isFalse);
      }
      // The still-enabled font-weight setting remains operable. Moving through
      // the drawer with DOWN must skip both disabled controls below it.
      sliderFocus(tester, 1).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      for (final index in [0, 2, 3]) {
        expect(sliderFocus(tester, index).hasPrimaryFocus, isFalse);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(settings.fontSize, 20);
      expect(settings.lyricVerticalSpacing, 6);
      expect(settings.lyricBlurStrength, 2);

      settings.setAutoAdjustLyricLayout(false);
      settings.setEnableLyricBlur(true);
      await tester.pumpAndSettle();
      for (final index in [0, 2, 3]) {
        final node = sliderFocus(tester, index);
        expect(
          tester.widget<TvAdjustableSlider>(sliderAt(index)).enabled,
          isTrue,
        );
        expect(node.canRequestFocus, isTrue);
        node.requestFocus();
        await tester.pump();
        expect(node.hasPrimaryFocus, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
      }
      expect(settings.fontSize, 21);
      expect(settings.lyricVerticalSpacing, 7);
      expect(settings.lyricBlurStrength, 2.25);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant(<TargetPlatform>{TargetPlatform.android}),
  );

  testWidgets('disabling a focused setting invalidates old input callbacks', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'autoAdjustLyricLayout': false,
      'enableLyricBlur': true,
      'fontSize': 20.0,
      'lyricVerticalSpacing': 6.0,
      'lyricBlurStrength': 2.0,
    });
    final settings = SettingsProvider();
    await settings.initializationFuture;
    await pumpDrawer(tester, settings);
    final oldFont = tester.widget<TvAdjustableSlider>(sliderAt(0));
    final oldSpacing = tester.widget<TvAdjustableSlider>(sliderAt(2));
    final oldBlur = tester.widget<TvAdjustableSlider>(sliderAt(3));
    final fontNode = sliderFocus(tester, 0);
    fontNode.requestFocus();
    await tester.pump();
    expect(fontNode.hasPrimaryFocus, isTrue);

    settings.setAutoAdjustLyricLayout(true);
    settings.setEnableLyricBlur(false);
    // Model an input callback already captured before the next widget rebuild.
    oldFont.onChanged(25);
    oldSpacing.onChanged(10);
    oldBlur.onChanged(3);
    await tester.pumpAndSettle();
    // Tooltip can replace its subtree when its message changes. Check the
    // current node's eligibility as well as the old node losing primary focus.
    final disabledFontNode = sliderFocus(tester, 0);
    expect(disabledFontNode.canRequestFocus, isFalse);
    expect(disabledFontNode.hasPrimaryFocus, isFalse);
    expect(fontNode.hasPrimaryFocus, isFalse);
    expect(
      TvFocusController.instance.handleSliderKey(
        TraversalDirection.right,
        disabledFontNode,
      ),
      isFalse,
      reason: 'a disabled slider must unregister its directional input handler',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(settings.fontSize, 20);
    expect(settings.lyricVerticalSpacing, 6);
    expect(settings.lyricBlurStrength, 2);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant(<TargetPlatform>{TargetPlatform.android}));

  testWidgets(
    'a retained slider node disables and restores directional input',
    (tester) async {
      var enabled = true;
      var value = 20.0;
      late StateSetter updateSlider;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TvFocusScope(
              child: StatefulBuilder(
                builder: (context, setState) {
                  updateSlider = setState;
                  void change(double next) => setState(() => value = next);
                  return Column(
                    children: [
                      TextButton(onPressed: () {}, child: const Text('other')),
                      TvAdjustableSlider(
                        enabled: enabled,
                        value: value,
                        min: 12,
                        max: 32,
                        divisions: 20,
                        onChanged: change,
                        child: Slider(
                          value: value,
                          min: 12,
                          max: 32,
                          divisions: 20,
                          onChanged: enabled ? change : null,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final node = sliderFocus(tester, 0);
      node.requestFocus();
      await tester.pump();
      expect(node.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(value, 21);

      updateSlider(() => enabled = false);
      await tester.pumpAndSettle();
      expect(sliderFocus(tester, 0), same(node));
      expect(node.canRequestFocus, isFalse);
      expect(node.skipTraversal, isTrue);
      expect(node.hasPrimaryFocus, isFalse);
      expect(
        TvFocusController.instance.handleSliderKey(
          TraversalDirection.right,
          node,
        ),
        isFalse,
      );
      expect(value, 21);

      updateSlider(() => enabled = true);
      await tester.pumpAndSettle();
      expect(sliderFocus(tester, 0), same(node));
      expect(node.canRequestFocus, isTrue);
      expect(node.skipTraversal, isFalse);
      node.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(value, 22);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant(<TargetPlatform>{TargetPlatform.android}),
  );
}
