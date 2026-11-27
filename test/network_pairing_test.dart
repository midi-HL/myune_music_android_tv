import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:myune_music/page/network/google_drive_pairing.dart';

class _FakeDrivePairingServer implements DrivePairingServer {
  _FakeDrivePairingServer(this.onSubmit);

  @override
  final Future<String?> Function(DrivePairingResult) onSubmit;
  bool stopped = false;

  @override
  String get pair => 'FIXTURE';

  @override
  String get url => 'http://127.0.0.1:18780/?pair=$pair';

  @override
  Future<void> start({InternetAddress? bindAddress, int? port}) async {}

  @override
  Future<void> stop() async {
    stopped = true;
  }

  Future<void> submit(DrivePairingResult result) async {
    final error = await onSubmit(result);
    if (error != null) throw StateError(error);
  }
}

void main() {
  testWidgets(
    'system Back after successful pairing returns the paired source',
    (tester) async {
      _FakeDrivePairingServer? fakeServer;
      DrivePairingResult? returned;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              return TextButton(
                onPressed: () async {
                  returned = await showDrivePairingDialog(
                    context,
                    serverFactory: (onSubmit) =>
                        fakeServer = _FakeDrivePairingServer(onSubmit),
                    accountLabel: (_) async => 'fixture-account',
                  );
                },
                child: const Text('open pairing'),
              );
            },
          ),
        ),
      );
      await tester.tap(find.text('open pairing'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      await fakeServer!.submit(
        const DrivePairingResult(
          name: 'fixture drive',
          clientId: 'fixture-client',
          clientSecret: '',
          refreshToken: 'fixture-refresh',
          rootFolderId: '',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('配对成功'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(returned?.name, 'fixture drive');
      expect(returned?.refreshToken, 'fixture-refresh');
      expect(fakeServer!.stopped, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'system Back while credential validation is pending cancels cleanly',
    (tester) async {
      _FakeDrivePairingServer? fakeServer;
      final probe = Completer<String>();
      DrivePairingResult? returned;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              return TextButton(
                onPressed: () async {
                  returned = await showDrivePairingDialog(
                    context,
                    serverFactory: (onSubmit) =>
                        fakeServer = _FakeDrivePairingServer(onSubmit),
                    accountLabel: (_) => probe.future,
                  );
                },
                child: const Text('open pairing'),
              );
            },
          ),
        ),
      );
      await tester.tap(find.text('open pairing'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      final pending = fakeServer!.submit(
        const DrivePairingResult(
          name: 'fixture drive',
          clientId: 'fixture-client',
          clientSecret: '',
          refreshToken: 'fixture-refresh',
          rootFolderId: '',
        ),
      );
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(returned, isNull);
      expect(fakeServer!.stopped, isTrue);

      probe.complete('fixture-account');
      await expectLater(pending, throwsA(isA<StateError>()));
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('system Back before pairing success remains a clean cancel', (
    tester,
  ) async {
    _FakeDrivePairingServer? fakeServer;
    DrivePairingResult? returned;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            return TextButton(
              onPressed: () async {
                returned = await showDrivePairingDialog(
                  context,
                  serverFactory: (onSubmit) =>
                      fakeServer = _FakeDrivePairingServer(onSubmit),
                  accountLabel: (_) async => 'fixture-account',
                );
              },
              child: const Text('open pairing'),
            );
          },
        ),
      ),
    );
    await tester.tap(find.text('open pairing'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(returned, isNull);
    expect(fakeServer!.stopped, isTrue);
    expect(tester.takeException(), isNull);
  });
}
