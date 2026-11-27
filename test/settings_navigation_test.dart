import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myune_music/page/setting/setting_page.dart';
import 'package:myune_music/tv/tv_focus.dart';
import 'package:myune_music/tv/tv_focus_nav.dart';

void main() {
  testWidgets(
    'TV categories remain reachable on a short screen at 130% scale',
    (tester) async {
      var selected = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 220,
                height: 300,
                child: TvUiScaler(
                  scale: 1.3,
                  child: TvFocusScope(
                    child: SettingsCategoryNavigation(
                      selectedIndex: selected,
                      isAndroid: true,
                      onSelected: (index) => selected = index,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('快捷键'), findsNothing);
      final last = find.text('电视与输入');
      expect(last, findsOneWidget);
      expect(last.hitTestable(), findsNothing);

      final firstTile = find.ancestor(
        of: find.text('常规'),
        matching: find.byType(ListTile),
      );
      Focus.of(tester.element(firstTile)).requestFocus();
      await tester.pump();
      for (var step = 0; step < 5; step++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(last.hitTestable(), findsOneWidget);
      // ListTile owns a disabled inner InkWell; the actionable focus is the
      // surrounding category InkWell, found above the ListTile itself.
      final tile = find.ancestor(of: last, matching: find.byType(ListTile));
      final focus = Focus.of(tester.element(tile));
      expect(focus.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, 6);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('desktop categories retain their original order and selection', (
    tester,
  ) async {
    var selected = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              SizedBox(
                width: 150,
                child: SettingsCategoryNavigation(
                  selectedIndex: 2,
                  isAndroid: false,
                  onSelected: (index) => selected = index,
                ),
              ),
              const Expanded(child: SizedBox()),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('电视与输入'), findsNothing);
    expect(tester.getTopLeft(find.byType(ListTile).first).dy, 0);
    expect(
      find
          .byType(ListTile)
          .evaluate()
          .map((element) {
            return ((element.widget as ListTile).title as AnimatedScale).child;
          })
          .whereType<Text>()
          .map((text) => text.data),
      ['常规', '个性化', '播放页', '播放设置', '快捷键', '高级'],
    );
    final playbackTile = tester.widget<ListTile>(
      find.ancestor(of: find.text('播放页'), matching: find.byType(ListTile)),
    );
    expect(playbackTile.selected, isTrue);
    await tester.tap(find.text('高级'));
    expect(selected, 5);
    expect(tester.takeException(), isNull);
  });
}
