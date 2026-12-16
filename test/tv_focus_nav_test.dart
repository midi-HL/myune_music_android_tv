import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myune_music/tv/tv_focus_nav.dart';

FocusNode _node() {
  final node = FocusNode();
  addTearDown(node.dispose);
  return node;
}

Widget _button(
  FocusNode node,
  double bottom, {
  double left = 120,
  double width = 80,
  double height = 24,
  bool enabled = true,
}) {
  return Positioned(
    left: left,
    bottom: bottom,
    child: Focus(
      focusNode: node,
      canRequestFocus: enabled,
      child: SizedBox(width: width, height: height),
    ),
  );
}

Future<void> _press(WidgetTester tester, TraversalDirection direction) async {
  TvDirectionalFocusAction().invoke(TvDirectionalFocusIntent(direction));
  await tester.pump();
}

void main() {
  for (final layer in ['drawer', 'dialog', 'scope']) {
    testWidgets('up and down reach both bottom buttons in one $layer', (
      tester,
    ) async {
      final upper = _node();
      final lower = _node();
      final buttons = Stack(children: [_button(upper, 34), _button(lower, 4)]);
      if (layer == 'dialog') {
        await tester.pumpWidget(const MaterialApp(home: Scaffold()));
        showDialog<void>(
          context: tester.element(find.byType(Scaffold)),
          builder: (_) => Dialog.fullscreen(child: buttons),
        );
        await tester.pumpAndSettle();
      } else {
        await tester.pumpWidget(
          MaterialApp(
            home: layer == 'drawer'
                ? Drawer(child: buttons)
                : FocusScope(child: buttons),
          ),
        );
      }
      upper.requestFocus();
      await tester.pump();
      await _press(tester, TraversalDirection.down);
      expect(lower.hasPrimaryFocus, isTrue);
      await _press(tester, TraversalDirection.up);
      expect(upper.hasPrimaryFocus, isTrue);
    });
  }

  testWidgets('up leaves the playbar and down never jumps across it', (
    tester,
  ) async {
    final play = _node();
    final content = _node();
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            _button(content, 120),
            _button(play, 20),
            _button(_node(), 38, left: 10),
            _button(_node(), 14, left: 250),
            FocusScope(
              child: Stack(
                children: [_button(_node(), 4), _button(_node(), 40)],
              ),
            ),
          ],
        ),
      ),
    );
    play.requestFocus();
    await tester.pump();
    await _press(tester, TraversalDirection.down);
    expect(play.hasPrimaryFocus, isTrue);
    await _press(tester, TraversalDirection.up);
    expect(content.hasPrimaryFocus, isTrue);
  });

  testWidgets('bottom row left and right still cross focus scopes', (
    tester,
  ) async {
    final left = _node();
    final right = _node();
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            _button(left, 20),
            FocusScope(child: Stack(children: [_button(right, 20, left: 220)])),
          ],
        ),
      ),
    );
    left.requestFocus();
    await tester.pump();
    await _press(tester, TraversalDirection.right);
    expect(right.hasPrimaryFocus, isTrue);
    await _press(tester, TraversalDirection.left);
    expect(left.hasPrimaryFocus, isTrue);
  });

  testWidgets('short bottom moves stay in scope and in the same column', (
    tester,
  ) async {
    final upper = _node();
    final lower = _node();
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            _button(upper, 28, height: 8),
            _button(lower, 16, height: 8),
            _button(_node(), 2, left: 161, height: 8),
            FocusScope(
              child: Stack(children: [_button(_node(), 6, height: 8)]),
            ),
          ],
        ),
      ),
    );
    upper.requestFocus();
    await tester.pump();
    await _press(tester, TraversalDirection.down);
    expect(lower.hasPrimaryFocus, isTrue);
    await _press(tester, TraversalDirection.down);
    expect(lower.hasPrimaryFocus, isTrue);
    await _press(tester, TraversalDirection.up);
    expect(upper.hasPrimaryFocus, isTrue);
  });

  testWidgets('short horizontal retry requires row overlap', (tester) async {
    final left = _node();
    final right = _node();
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            _button(left, 200, width: 1),
            _button(right, 200, left: 121, width: 1),
            _button(_node(), 150, left: 122, width: 1),
          ],
        ),
      ),
    );
    left.requestFocus();
    await tester.pump();
    expect(
      TvFocusController.instance.moveFocus(
        TraversalDirection.right,
        left,
        lockZone: true,
      ),
      isFalse,
    );
    await _press(tester, TraversalDirection.right);
    expect(right.hasPrimaryFocus, isTrue);
    await _press(tester, TraversalDirection.right);
    expect(right.hasPrimaryFocus, isTrue);
    await _press(tester, TraversalDirection.left);
    expect(left.hasPrimaryFocus, isTrue);
  });

  testWidgets('remote retries a short move that strict traversal rejects', (
    tester,
  ) async {
    final upper = _node();
    final lower = _node();
    await tester.pumpWidget(
      MaterialApp(
        home: TvFocusScope(
          child: Stack(
            children: [
              _button(upper, 210, height: 8),
              _button(lower, 200, height: 8),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));
    upper.requestFocus();
    await tester.pump();
    expect(
      TvFocusController.instance.moveFocus(
        TraversalDirection.down,
        upper,
        lockZone: true,
      ),
      isFalse,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(lower.hasPrimaryFocus, isTrue);
  });

  testWidgets('retry skips hidden, disabled, sideways and opposite targets', (
    tester,
  ) async {
    final start = _node();
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            _button(start, 200),
            _button(_node(), 200),
            _button(_node(), 240),
            _button(_node(), 200, left: 250),
            _button(_node(), 192, left: 350),
            _button(_node(), 190, enabled: false),
            Offstage(child: Stack(children: [_button(_node(), 192)])),
          ],
        ),
      ),
    );
    start.requestFocus();
    await tester.pump();
    await _press(tester, TraversalDirection.down);
    expect(start.hasPrimaryFocus, isTrue);
  });
}
