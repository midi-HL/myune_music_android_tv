import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myune_music/page/setting/page_visibility_settings.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/page/setting/theme_selection_screen.dart';
import 'package:myune_music/theme/theme_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> pumpSettings(
  WidgetTester tester,
  SettingsProvider settings,
  Widget child, {
  required double textScale,
  ThemeProvider? theme,
}) async {
  tester.view.physicalSize = const Size(640, 360);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final themeProvider = theme ?? ThemeProvider();
  if (theme == null) addTearDown(themeProvider.dispose);
  await tester.pumpWidget(
    ChangeNotifierProvider<SettingsProvider>.value(
      value: settings,
      child: ChangeNotifierProvider<ThemeProvider>.value(
        value: themeProvider,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: Scaffold(body: child),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final textScale in [1.0, 1.3]) {
    testWidgets(
      'page visibility scrolls to the last option and saves at $textScale scale',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'hiddenPages': ['音频分析'],
        });
        final settings = SettingsProvider();
        await settings.initializationFuture;
        addTearDown(settings.dispose);
        await pumpSettings(
          tester,
          settings,
          const PageVisibilitySettings(),
          textScale: textScale,
        );

        await tester.tap(find.text('配置页面'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('音频分析').hitTestable(), findsNothing);
        expect(find.text('确定').hitTestable(), findsOneWidget);

        await tester.ensureVisible(find.text('音频分析'));
        await tester.pumpAndSettle();
        expect(find.text('音频分析').hitTestable(), findsOneWidget);
        await tester.tap(find.text('音频分析'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsNothing);
        expect(settings.hiddenPages, isEmpty);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getStringList('hiddenPages'), isEmpty);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('theme hue remains reachable and applies at $textScale scale', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({'useDynamicColor': true});
      final settings = SettingsProvider();
      await settings.initializationFuture;
      final theme = ThemeProvider();
      await theme.initialize();
      addTearDown(settings.dispose);
      addTearDown(theme.dispose);
      await pumpSettings(
        tester,
        settings,
        const ThemeSelectionScreen(),
        textScale: textScale,
        theme: theme,
      );

      await tester.tap(find.text('选择颜色'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(Slider).hitTestable(), findsNothing);
      expect(find.text('应用主题').hitTestable(), findsOneWidget);

      await tester.ensureVisible(find.byType(Slider));
      await tester.pumpAndSettle();
      expect(find.byType(Slider).hitTestable(), findsOneWidget);
      final initialHue = tester.widget<Slider>(find.byType(Slider)).value;
      final sliderRect = tester.getRect(find.byType(Slider));
      await tester.tapAt(
        Offset(sliderRect.left + sliderRect.width * 0.25, sliderRect.center.dy),
      );
      await tester.pumpAndSettle();
      final selectedHue = tester.widget<Slider>(find.byType(Slider)).value;
      expect(selectedHue, isNot(initialHue));
      final selectedColor = HSVColor.fromAHSV(
        1,
        selectedHue,
        0.7,
        0.85,
      ).toColor();
      await tester.tap(find.text('应用主题'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(settings.useDynamicColor, isFalse);
      expect(theme.currentSeedColor, selectedColor);
      expect(theme.lastManualSeedColor, selectedColor);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('useDynamicColor'), isFalse);
      expect(prefs.getInt('user_seed_color'), selectedColor.toARGB32());
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('cancelling the scrolled page dialog preserves hidden pages', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'hiddenPages': ['音频分析'],
    });
    final settings = SettingsProvider();
    await settings.initializationFuture;
    addTearDown(settings.dispose);
    await pumpSettings(
      tester,
      settings,
      const PageVisibilitySettings(),
      textScale: 1.3,
    );
    await tester.tap(find.text('配置页面'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('音频分析'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('音频分析'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(settings.hiddenPages, ['音频分析']);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('hiddenPages'), ['音频分析']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cancelling the scrolled theme dialog preserves dynamic color', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'useDynamicColor': true});
    final settings = SettingsProvider();
    await settings.initializationFuture;
    final theme = ThemeProvider();
    await theme.initialize();
    addTearDown(settings.dispose);
    addTearDown(theme.dispose);
    final originalColor = theme.currentSeedColor;
    await pumpSettings(
      tester,
      settings,
      const ThemeSelectionScreen(),
      textScale: 1.3,
      theme: theme,
    );
    await tester.tap(find.text('选择颜色'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byType(Slider));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Slider));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(settings.useDynamicColor, isTrue);
    expect(theme.currentSeedColor, originalColor);
    expect(theme.lastManualSeedColor, originalColor);
    expect(tester.takeException(), isNull);
  });
}
