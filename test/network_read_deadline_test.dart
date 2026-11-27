import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:myune_music/services/network/ftp_client.dart';
import 'package:myune_music/services/network/network_tag_reader.dart';
import 'package:myune_music/services/network/remote_source.dart';

// Real socket cases stay in this non-widget suite so HTTP is never intercepted.
class _ControlledClient extends http.BaseClient {
  _ControlledClient(this.onSend);

  final Future<http.StreamedResponse> Function(http.BaseRequest) onSend;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      onSend(request);

  @override
  void close() => closed = true;
}

List<int> _titleTag(String title) {
  final text = <int>[3, ...utf8.encode(title)];
  final frame = <int>[
    ...ascii.encode('TIT2'),
    0,
    0,
    0,
    text.length,
    0,
    0,
    ...text,
  ];
  return <int>[
    ...ascii.encode('ID3'),
    3,
    0,
    0,
    0,
    0,
    0,
    frame.length,
    ...frame,
  ];
}

enum _FtpMode {
  stalledData,
  tricklingData,
  noGreeting,
  noCompletion,
  completed,
}

class _FtpFixture {
  _FtpFixture(this.mode, this.controlServer, this.dataServer);

  final _FtpMode mode;
  final ServerSocket controlServer;
  final ServerSocket dataServer;
  final List<Socket> sockets = [];
  final List<Completer<void>> controlClosed = [];
  final List<Completer<void>> dataClosed = [];
  final Completer<Socket> dataReady = Completer<Socket>();
  final List<Timer> timers = [];
  late final StreamSubscription<Socket> controls;
  late final StreamSubscription<Socket> data;
  bool listRequested = false;
  int chunksWritten = 0;

  static Future<_FtpFixture> start(_FtpMode mode) async {
    final control = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final passive = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final fixture = _FtpFixture(mode, control, passive);
    fixture.controls = control.listen(fixture._acceptControl);
    fixture.data = passive.listen(fixture._acceptData);
    return fixture;
  }

  RemoteSource get source => RemoteSource(
    id: 'deadline-fixture',
    name: 'fixture',
    type: RemoteSourceType.ftp,
    host: InternetAddress.loopbackIPv4.address,
    port: controlServer.port,
    rootPath: '/',
  );

  void _acceptControl(Socket socket) {
    sockets.add(socket);
    final closed = Completer<void>();
    controlClosed.add(closed);
    socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) => unawaited(_command(socket, line)),
          onError: (Object _) {},
          onDone: () => closed.complete(),
        );
    if (mode != _FtpMode.noGreeting) socket.write('220 fixture\r\n');
  }

  void _acceptData(Socket socket) {
    sockets.add(socket);
    final closed = Completer<void>();
    dataClosed.add(closed);
    socket.listen(
      (_) {},
      onError: (Object _) {},
      onDone: () => closed.complete(),
    );
    dataReady.complete(socket);
  }

  Future<void> _command(Socket socket, String line) async {
    if (line.startsWith('USER ')) {
      socket.write('230 logged in\r\n');
    } else if (line == 'TYPE I') {
      socket.write('200 binary mode\r\n');
    } else if (line == 'PASV') {
      final port = dataServer.port;
      socket.write('227 passive (127,0,0,1,${port ~/ 256},${port % 256})\r\n');
    } else if (line.startsWith('LIST ')) {
      listRequested = true;
      socket.write('150 data follows\r\n');
      final listing = await dataReady.future;
      const entry = '-rw-r--r-- 1 owner group 123 Jan 01 2026 track.mp3\r\n';
      listing.write(entry);
      chunksWritten++;
      if (mode == _FtpMode.tricklingData) {
        timers.add(
          Timer.periodic(const Duration(milliseconds: 20), (timer) {
            if (dataClosed.single.isCompleted) {
              timer.cancel();
            } else {
              listing.write(entry);
              chunksWritten++;
            }
          }),
        );
      } else if (mode == _FtpMode.completed || mode == _FtpMode.noCompletion) {
        await listing.close();
        if (mode == _FtpMode.completed) socket.write('226 complete\r\n');
      }
    }
  }

  Future<void> close() async {
    for (final timer in timers) {
      timer.cancel();
    }
    for (final socket in sockets) {
      socket.destroy();
    }
    await controls.cancel();
    await data.cancel();
    await controlServer.close();
    await dataServer.close();
  }
}

void main() {
  const requestTimeout = Duration(milliseconds: 120);
  const guardTimeout = Duration(seconds: 3);

  setUp(() {
    NetworkTagReader.clear();
    NetworkTagReader.enabled = true;
  });

  test(
    'stalled tag body finishes prefetch and releases inflight for retry',
    () async {
      var cancelled = false;
      final stalled = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      addTearDown(stalled.close);
      final clients = <_ControlledClient>[];
      const stalledUrl = 'http://127.0.0.1:1/starnote/stalled';
      const readyUrl = 'http://127.0.0.1:1/starnote/ready';
      final progress = <int>[];
      var requests = 0;

      await http.runWithClient(
        () async {
          expect(
            await NetworkTagReader.prefetchAll(
              [stalledUrl, readyUrl],
              concurrency: 1,
              requestTimeout: requestTimeout,
              onProgress: (done, _) => progress.add(done),
            ).timeout(guardTimeout),
            1,
          );
          expect(progress, [1, 2]);
          expect(cancelled, isTrue);
          expect(clients.every((client) => client.closed), isTrue);
          final retry = await NetworkTagReader.read(
            stalledUrl,
            requestTimeout: requestTimeout,
          );
          expect(retry?.title, 'fixture title');
          expect(requests, 3);
          final cached = await NetworkTagReader.read(
            stalledUrl,
          ).timeout(guardTimeout);
          expect(cached?.title, 'fixture title');
          expect(requests, 3);
        },
        () {
          final client = _ControlledClient((request) async {
            expect(request.headers['Range'], 'bytes=0-2097151');
            requests++;
            return http.StreamedResponse(
              requests == 1
                  ? stalled.stream
                  : Stream.value(_titleTag('fixture title')),
              206,
            );
          });
          clients.add(client);
          return client;
        },
      );
    },
  );

  test(
    'tag deadline does not reset for continuously arriving body chunks',
    () async {
      var cancelled = false;
      var chunks = 0;
      Timer? ticker;
      final body = StreamController<List<int>>(
        onCancel: () {
          cancelled = true;
          ticker?.cancel();
        },
      );
      final client = _ControlledClient((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        ticker = Timer.periodic(const Duration(milliseconds: 20), (_) {
          chunks++;
          body.add([0]);
        });
        return http.StreamedResponse(body.stream, 200);
      });
      Object? result = Object();
      var completed = false;
      http.runWithClient(
        () =>
            NetworkTagReader.read(
                  'http://127.0.0.1:1/starnote/trickle',
                  requestTimeout: const Duration(milliseconds: 800),
                )
                .then((value) {
                  result = value;
                  completed = true;
                })
                .timeout(guardTimeout),
        () => client,
      );
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(result, isNull);
      expect(completed, isTrue);
      expect(chunks, greaterThan(1));
      expect(cancelled, isTrue);
      expect(client.closed, isTrue);
      unawaited(body.close());
    },
  );

  test(
    'tag headers and body share one deadline instead of separate budgets',
    () async {
      Timer? endBody;
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () {
          cancelled = true;
          endBody?.cancel();
        },
      );
      addTearDown(body.close);
      final client = _ControlledClient((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        body.add(_titleTag('must not finish after the total deadline'));
        endBody = Timer(const Duration(milliseconds: 80), () {
          unawaited(body.close());
        });
        return http.StreamedResponse(body.stream, 206);
      });
      final result = await http.runWithClient(
        () => NetworkTagReader.read(
          'http://127.0.0.1:1/starnote/shared-budget',
          requestTimeout: requestTimeout,
        ).timeout(guardTimeout),
        () => client,
      );
      expect(result, isNull);
      expect(cancelled, isTrue);
      expect(client.closed, isTrue);
    },
  );

  test(
    'tag timeout closes client and cancels a response arriving afterward',
    () async {
      final response = Completer<http.StreamedResponse>();
      final client = _ControlledClient((_) => response.future);
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      addTearDown(body.close);
      final result = await http.runWithClient(
        () => NetworkTagReader.read(
          'http://127.0.0.1:1/starnote/late-headers',
          requestTimeout: requestTimeout,
        ).timeout(guardTimeout),
        () => client,
      );
      expect(result, isNull);
      expect(client.closed, isTrue);
      response.complete(http.StreamedResponse(body.stream, 200));
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
    },
  );

  test('error tag response cancels body without waiting for its end', () async {
    var cancelled = false;
    final body = StreamController<List<int>>(onCancel: () => cancelled = true);
    addTearDown(body.close);
    final client = _ControlledClient(
      (_) async => http.StreamedResponse(body.stream, 503),
    );
    expect(
      await http.runWithClient(
        () => NetworkTagReader.read(
          'http://127.0.0.1:1/starnote/error-body',
          requestTimeout: requestTimeout,
        ).timeout(guardTimeout),
        () => client,
      ),
      isNull,
    );
    expect(cancelled, isTrue);
    expect(client.closed, isTrue);
  });

  test(
    'tag read cancels a still-open body at exactly the head byte limit',
    () async {
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      addTearDown(body.close);
      final bytes = List<int>.filled(2 * 1024 * 1024, 0);
      final tag = _titleTag('bounded title');
      bytes.setRange(0, tag.length, tag);
      body.add(bytes);
      final client = _ControlledClient(
        (_) async => http.StreamedResponse(body.stream, 206),
      );
      final result = await http.runWithClient(
        () => NetworkTagReader.read(
          'http://127.0.0.1:1/starnote/head-limit',
          requestTimeout: requestTimeout,
        ).timeout(guardTimeout),
        () => client,
      );
      expect(result?.title, 'bounded title');
      expect(cancelled, isTrue);
      expect(client.closed, isTrue);
    },
  );

  for (final mode in [
    _FtpMode.stalledData,
    _FtpMode.tricklingData,
    _FtpMode.noCompletion,
  ]) {
    test('FTP total deadline closes both sockets for ${mode.name}', () async {
      final server = await _FtpFixture.start(mode);
      addTearDown(server.close);
      final client = FtpClient(
        server.source,
        listTimeout: const Duration(milliseconds: 400),
      );
      await expectLater(
        client.list('/').timeout(guardTimeout),
        throwsA(isA<TimeoutException>()),
      );
      expect(server.listRequested, isTrue);
      await server.controlClosed.single.future.timeout(guardTimeout);
      await server.dataClosed.single.future.timeout(guardTimeout);
      if (mode == _FtpMode.tricklingData)
        expect(server.chunksWritten, greaterThan(1));
    });
  }

  test(
    'FTP deadline includes login and closes a silent control connection',
    () async {
      final server = await _FtpFixture.start(_FtpMode.noGreeting);
      addTearDown(server.close);
      final client = FtpClient(server.source, listTimeout: requestTimeout);
      await expectLater(
        client.list('/').timeout(guardTimeout),
        throwsA(isA<TimeoutException>()),
      );
      await server.controlClosed.single.future.timeout(guardTimeout);
      expect(server.listRequested, isFalse);
      expect(server.dataClosed, isEmpty);
    },
  );

  test(
    'FTP completed listing retains parsed entries and closes both sockets',
    () async {
      final server = await _FtpFixture.start(_FtpMode.completed);
      addTearDown(server.close);
      final entries = await FtpClient(
        server.source,
      ).list('/music').timeout(guardTimeout);
      expect(entries.single.name, 'track.mp3');
      expect(entries.single.path, '/music/track.mp3');
      expect(entries.single.size, 123);
      await server.controlClosed.single.future.timeout(guardTimeout);
      await server.dataClosed.single.future.timeout(guardTimeout);
    },
  );
}
