import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:myune_music/services/network/google_drive_auth.dart';
import 'package:myune_music/services/network/remote_source.dart';

RemoteSource _source(String id) => RemoteSource(
  id: id,
  name: 'fixture',
  type: RemoteSourceType.googleDrive,
  host: '',
  port: 443,
  rootPath: '/',
  clientId: 'fixture-client',
  refreshToken: 'fixture-refresh',
);

void main() {
  const guard = Duration(seconds: 3);

  test(
    'token refresh completes shared callers and caches its result',
    () async {
      final source = _source('auth-completion-success');
      final entered = Completer<void>();
      final response = Completer<http.Response>();
      var requests = 0;
      final client = MockClient((request) {
        requests++;
        expect(request.url.path, '/token');
        entered.complete();
        return response.future;
      });
      addTearDown(() => GoogleDriveAuth.invalidate(source.id));

      await http.runWithClient(() async {
        final first = GoogleDriveAuth.accessToken(source);
        final second = GoogleDriveAuth.accessToken(source);
        await entered.future.timeout(guard);
        response.complete(
          http.Response(
            '{"access_token":"fixture-access","expires_in":3600}',
            200,
          ),
        );
        expect(await Future.wait([first, second]).timeout(guard), [
          'fixture-access',
          'fixture-access',
        ]);
        expect(await GoogleDriveAuth.accessToken(source), 'fixture-access');
        expect(requests, 1);
      }, () => client);
    },
  );

  test('failed token refresh reports its error and releases a retry', () async {
    final source = _source('auth-completion-retry');
    var requests = 0;
    final client = MockClient((_) async {
      requests++;
      return requests == 1
          ? http.Response('{"error":"invalid_grant"}', 400)
          : http.Response('{"access_token":"retry-access"}', 200);
    });
    addTearDown(() => GoogleDriveAuth.invalidate(source.id));

    await http.runWithClient(() async {
      await expectLater(
        GoogleDriveAuth.accessToken(source).timeout(guard),
        throwsA(isA<StateError>()),
      );
      expect(
        await GoogleDriveAuth.accessToken(source).timeout(guard),
        'retry-access',
      );
      expect(requests, 2);
    }, () => client);
  });
}
