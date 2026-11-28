import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/services/network/network_tag_reader.dart';

List<int> _littleEndian32(int value) => <int>[
  value & 0xff,
  (value >> 8) & 0xff,
  (value >> 16) & 0xff,
  (value >> 24) & 0xff,
];

Uint8List _flac({Map<String, String> comments = const {}, int? durationMs}) {
  final streamInfo = List<int>.filled(34, 0);
  if (durationMs != null) {
    const sampleRate = 48000;
    final samples = durationMs * sampleRate ~/ 1000;
    streamInfo[10] = sampleRate >> 12;
    streamInfo[11] = (sampleRate >> 4) & 0xff;
    streamInfo[12] = (sampleRate & 0xf) << 4;
    streamInfo[13] = (samples >> 32) & 0xf;
    streamInfo[14] = (samples >> 24) & 0xff;
    streamInfo[15] = (samples >> 16) & 0xff;
    streamInfo[16] = (samples >> 8) & 0xff;
    streamInfo[17] = samples & 0xff;
  }
  final vorbis = <int>[
    ..._littleEndian32(0),
    ..._littleEndian32(comments.length),
  ];
  for (final entry in comments.entries) {
    final bytes = utf8.encode('${entry.key}=${entry.value}');
    vorbis.addAll(<int>[..._littleEndian32(bytes.length), ...bytes]);
  }
  return Uint8List.fromList(<int>[
    ...ascii.encode('fLaC'),
    0,
    0,
    0,
    streamInfo.length,
    ...streamInfo,
    0x84,
    (vorbis.length >> 16) & 0xff,
    (vorbis.length >> 8) & 0xff,
    vorbis.length & 0xff,
    ...vorbis,
  ]);
}

void main() {
  setUp(() {
    NetworkTagReader.clear();
    NetworkTagReader.enabled = true;
  });

  final validFields = <String, Object>{
    'artist': 'Alice',
    'album': 'Record',
    'genre': 'Jazz',
    'durationMs': 123000,
    'trackNumber': 4,
  };

  for (final field in validFields.entries) {
    test('JSON retains ${field.key} without title cover or lyrics', () {
      final info = NetworkTagInfo.fromJson(<String, dynamic>{
        field.key: field.value,
      });
      expect(info, isNotNull);
      expect(info!.hasAny, isTrue);
      expect(info.hasTitle, isFalse);
      expect(info.hasCover, isFalse);
      expect(info.hasLyrics, isFalse);
      final restored = NetworkTagInfo.fromJson(info.toJson());
      expect(restored, isNotNull);
      expect(restored!.toJson()[field.key], field.value);
    });
  }

  test('empty whitespace and nonpositive-only metadata remain empty', () {
    for (final json in <Map<String, dynamic>>[
      {},
      {
        'title': ' ',
        'artist': '\t',
        'album': '\n',
        'genre': ' ',
        'lyrics': ' ',
      },
      {'durationMs': 0, 'trackNumber': 0},
      {'durationMs': -1, 'trackNumber': -1},
      {'partial': true},
    ]) {
      expect(NetworkTagInfo.fromJson(json), isNull, reason: '$json');
    }
    expect(const NetworkTagInfo().hasAny, isFalse);
    expect(
      const NetworkTagInfo(
        artist: ' ',
        album: ' ',
        genre: ' ',
        durationMs: 0,
        trackNumber: 0,
      ).hasAny,
      isFalse,
    );
  });

  for (final variant in <String>[
    'artist',
    'album',
    'duration',
    'track',
    'combined',
  ]) {
    test(
      '$variant FLAC metadata survives reading caching and Song merge',
      () async {
        final comments = <String, String>{
          if (variant == 'artist' || variant == 'combined') 'ARTIST': 'Alice',
          if (variant == 'album' || variant == 'combined') 'ALBUM': 'Record',
          if (variant == 'track' || variant == 'combined') 'TRACKNUMBER': '4',
        };
        final durationMs = variant == 'duration' || variant == 'combined'
            ? 123000
            : null;
        final body = _flac(comments: comments, durationMs: durationMs);
        // A network URL with no persisted target keeps this test independent of
        // path_provider and disk cache while exercising the public read path.
        final url = 'http://127.0.0.1:1/starnote/metadata-$variant';
        var requests = 0;
        await http.runWithClient(
          () async {
            final info = await NetworkTagReader.read(url);
            expect(info, isNotNull);
            expect(info!.hasAny, isTrue);
            expect(info.hasTitle || info.hasCover || info.hasLyrics, isFalse);
            expect(NetworkTagReader.cached(url), same(info));
            expect(await NetworkTagReader.read(url), same(info));
            expect(await NetworkTagReader.prefetchAll(<String>[url]), 1);
            expect(requests, 1);
            final restored = NetworkTagInfo.fromJson(info.toJson());
            expect(restored, isNotNull);
            expect(restored!.artist, comments['ARTIST']);
            expect(restored.album, comments['ALBUM']);
            expect(restored.durationMs, durationMs);
            final original = Song(
              title: 'track01.flac',
              artist: 'fallback artist',
              album: 'fallback album',
              filePath: url,
              duration: const Duration(seconds: 1),
              trackNumber: 1,
            );
            final song = NetworkTagReader.applyToSong(url, original);
            expect(song.title, original.title);
            expect(song.artist, comments['ARTIST'] ?? original.artist);
            expect(song.album, comments['ALBUM'] ?? original.album);
            expect(
              song.duration,
              durationMs == null
                  ? original.duration
                  : Duration(milliseconds: durationMs),
            );
            expect(
              song.trackNumber,
              comments.containsKey('TRACKNUMBER') ? 4 : original.trackNumber,
            );
          },
          () => MockClient((request) async {
            requests++;
            expect(request.headers['Range'], 'bytes=0-2097151');
            return http.Response.bytes(body, 206);
          }),
        );
      },
    );
  }

  for (final trackNumber in <int>[0, -1]) {
    test(
      'mixed artist and track $trackNumber preserve an existing positive track',
      () async {
        final url = 'http://127.0.0.1:1/starnote/mixed-track-$trackNumber';
        final body = _flac(
          comments: <String, String>{
            'ARTIST': 'Alice',
            'TRACKNUMBER': '$trackNumber',
          },
        );
        var requests = 0;
        await http.runWithClient(
          () async {
            final info = await NetworkTagReader.read(url);
            expect(info, isNotNull);
            expect(info!.artist, 'Alice');
            expect(info.trackNumber, trackNumber);
            expect(await NetworkTagReader.prefetchAll(<String>[url]), 1);
            expect(requests, 1);
            final original = Song(
              title: 'track01.flac',
              artist: 'fallback artist',
              filePath: url,
              trackNumber: 4,
            );
            final merged = NetworkTagReader.applyToSong(url, original);
            expect(merged.artist, 'Alice');
            expect(merged.trackNumber, 4);
            expect(merged.title, original.title);
          },
          () => MockClient((_) async {
            requests++;
            return http.Response.bytes(body, 206);
          }),
        );
      },
    );
  }

  test(
    'a FLAC header without useful fields is not cached or counted',
    () async {
      const url = 'http://127.0.0.1:1/starnote/metadata-empty';
      var requests = 0;
      await http.runWithClient(
        () async {
          expect(await NetworkTagReader.read(url), isNull);
          expect(NetworkTagReader.cached(url), isNull);
          expect(await NetworkTagReader.prefetchAll(<String>[url]), 0);
          expect(requests, 2);
        },
        () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_flac(), 206);
        }),
      );
    },
  );
}
