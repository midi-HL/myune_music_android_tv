// Real loopback HTTP stays outside widget suites, whose binding mocks HttpClient.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:myune_music/services/network/local_stream_proxy.dart';
import 'package:myune_music/services/network/remote_source.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _payload = <int>[0, 1, 2, 3, 4, 5, 6, 7, 8, 9];

class _ProxyResponse {
  const _ProxyResponse(
    this.status,
    this.contentRange,
    this.acceptRanges,
    this.bytes,
  );

  final int status;
  final String? contentRange;
  final String? acceptRanges;
  final List<int> bytes;
}

void main() {
  late HttpServer upstream;
  late HttpClient client;
  final upstreamRanges = <String?>[];
  final proxy = LocalStreamProxy.instance;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      upstreamRanges.add(range);
      final response = request.response;
      final payload = request.uri.path == '/empty' ? <int>[] : _payload;
      final rangeUnknown = request.uri.path == '/range-unknown';
      final unknown =
          request.uri.path == '/unknown' || (rangeUnknown && range != null);
      final honor = request.uri.path == '/honored' || unknown;
      var bytes = payload;
      if (honor && range != null) {
        final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range)!;
        final start = int.parse(match.group(1)!);
        final requestedEnd = int.tryParse(match.group(2)!);
        final end = requestedEnd == null || requestedEnd >= payload.length
            ? payload.length - 1
            : requestedEnd;
        if (start >= payload.length && !rangeUnknown) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          response.headers.set('Content-Range', 'bytes */${payload.length}');
          response.contentLength = 0;
          await response.close();
          return;
        }
        response.statusCode = HttpStatus.partialContent;
        if (!unknown) {
          response.headers.set(
            'Content-Range',
            'bytes $start-$end/${payload.length}',
          );
        }
        bytes = start >= payload.length
            ? <int>[]
            : payload.sublist(start, end + 1);
      }
      if (!unknown) response.contentLength = bytes.length;
      response.add(bytes);
      await response.close();
    });
    await RemoteSourceStore.instance.upsert(
      RemoteSource(
        id: 'range-fixture',
        name: 'range fixture',
        type: RemoteSourceType.webdav,
        host: InternetAddress.loopbackIPv4.address,
        port: upstream.port,
        rootPath: '/',
      ),
    );
    await proxy.start();
    client = HttpClient();
  });

  setUp(upstreamRanges.clear);

  tearDownAll(() async {
    client.close(force: true);
    await upstream.close(force: true);
    await RemoteSourceStore.instance.remove('range-fixture');
  });

  Future<_ProxyResponse> fetch(
    String path, {
    String? range,
    String method = 'GET',
  }) async {
    final url = proxy.urlForNas('range-fixture', path);
    final request = await client.openUrl(method, Uri.parse(url));
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    final bytes = await response.fold<List<int>>(<int>[], (all, chunk) {
      all.addAll(chunk);
      return all;
    });
    return _ProxyResponse(
      response.statusCode,
      response.headers.value(HttpHeaders.contentRangeHeader),
      response.headers.value(HttpHeaders.acceptRangesHeader),
      bytes,
    );
  }

  for (final path in <String>['/honored', '/ignored']) {
    test('$path suffix range returns the final requested bytes', () async {
      final response = await fetch(path, range: 'bytes=-3');
      expect(response.status, HttpStatus.partialContent);
      expect(response.contentRange, 'bytes 7-9/10');
      expect(response.bytes, <int>[7, 8, 9]);
    });

    test('$path oversized suffix returns the entire resource', () async {
      final response = await fetch(path, range: 'bytes=-20');
      expect(response.status, HttpStatus.partialContent);
      expect(response.contentRange, 'bytes 0-9/10');
      expect(response.bytes, _payload);
    });

    for (final start in <int>[10, 11]) {
      test('$path start $start is unsatisfiable', () async {
        final response = await fetch(path, range: 'bytes=$start-');
        expect(response.status, HttpStatus.requestedRangeNotSatisfiable);
        expect(response.contentRange, 'bytes */10');
        expect(response.bytes, isEmpty);
      });
    }

    test('$path keeps bounded and open-ended seek bytes aligned', () async {
      final bounded = await fetch(path, range: 'bytes=4-6');
      expect(bounded.status, HttpStatus.partialContent);
      expect(bounded.contentRange, 'bytes 4-6/10');
      expect(bounded.bytes, <int>[4, 5, 6]);
      final openEnded = await fetch(path, range: 'bytes=7-');
      expect(openEnded.status, HttpStatus.partialContent);
      expect(openEnded.contentRange, 'bytes 7-9/10');
      expect(openEnded.bytes, <int>[7, 8, 9]);
      final clamped = await fetch(path, range: 'bytes=7-99');
      expect(clamped.status, HttpStatus.partialContent);
      expect(clamped.contentRange, 'bytes 7-9/10');
      expect(clamped.bytes, <int>[7, 8, 9]);
    });
  }

  test('zero-length suffix is unsatisfiable', () async {
    final response = await fetch('/ignored', range: 'bytes=-0');
    expect(response.status, HttpStatus.requestedRangeNotSatisfiable);
    expect(response.contentRange, 'bytes */10');
    expect(response.bytes, isEmpty);
  });

  test('empty resource has no satisfiable range', () async {
    for (final range in <String>['bytes=0-', 'bytes=-3']) {
      final response = await fetch('/empty', range: range);
      expect(response.status, HttpStatus.requestedRangeNotSatisfiable);
      expect(response.contentRange, 'bytes */0');
      expect(response.bytes, isEmpty);
    }
  });

  test(
    'unknown-length seek falls back to a complete sequential response',
    () async {
      final response = await fetch('/unknown', range: 'bytes=4-6');
      expect(response.status, HttpStatus.ok);
      expect(response.contentRange, isNull);
      expect(response.acceptRanges, 'none');
      expect(response.bytes, _payload);
      expect(upstreamRanges, <String?>['bytes=4-6', null]);
    },
  );

  test(
    'unknown-length suffix falls back to a complete sequential response',
    () async {
      final response = await fetch('/unknown', range: 'bytes=-3');
      expect(response.status, HttpStatus.ok);
      expect(response.contentRange, isNull);
      expect(response.acceptRanges, 'none');
      expect(response.bytes, _payload);
    },
  );

  test(
    'a length discovered on fallback still rejects an out-of-bounds range',
    () async {
      final response = await fetch('/range-unknown', range: 'bytes=11-');
      expect(response.status, HttpStatus.requestedRangeNotSatisfiable);
      expect(response.contentRange, 'bytes */10');
      expect(response.bytes, isEmpty);
      expect(upstreamRanges, <String?>['bytes=11-', null]);
    },
  );

  test(
    'HEAD includes suffix and unsatisfiable headers without a body',
    () async {
      final suffix = await fetch('/ignored', range: 'bytes=-3', method: 'HEAD');
      expect(suffix.status, HttpStatus.partialContent);
      expect(suffix.contentRange, 'bytes 7-9/10');
      expect(suffix.bytes, isEmpty);
      final pastEnd = await fetch(
        '/ignored',
        range: 'bytes=10-',
        method: 'HEAD',
      );
      expect(pastEnd.status, HttpStatus.requestedRangeNotSatisfiable);
      expect(pastEnd.contentRange, 'bytes */10');
      expect(pastEnd.bytes, isEmpty);
    },
  );

  test(
    'invalid or unsupported ranges are ignored as a full response',
    () async {
      for (final range in <String>['bytes=8-3', 'bytes=-', 'bytes=0-1,4-5']) {
        final response = await fetch('/ignored', range: range);
        expect(response.status, HttpStatus.ok, reason: range);
        expect(response.contentRange, isNull, reason: range);
        expect(response.bytes, _payload, reason: range);
      }
    },
  );
}
