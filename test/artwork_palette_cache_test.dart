import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myune_music/widgets/song_detail_page/artwork_palette_cache.dart';

const _red = Color(0xFFB05060);
const _blue = Color(0xFF5070C0);

class _ControlledExtractor {
  final artworks = <Uint8List>[];
  final requests = <Completer<List<Color>>>[];

  Future<List<Color>> call(Uint8List artwork) {
    artworks.add(artwork);
    final request = Completer<List<Color>>();
    requests.add(request);
    return request.future;
  }
}

void main() {
  late _ControlledExtractor extract;
  late ArtworkPaletteCache cache;
  late Uint8List artworkA;
  late Uint8List artworkB;

  setUp(() {
    extract = _ControlledExtractor();
    cache = ArtworkPaletteCache(extract: extract.call);
    artworkA = Uint8List.fromList([1]);
    artworkB = Uint8List.fromList([2]);
  });
  tearDown(() => cache.dispose());

  Future<bool>? update(String? path, Uint8List? artwork, {bool dark = false}) {
    return cache.update(songPath: path, artwork: artwork, isDarkTheme: dark);
  }

  test(
    'unchanged request is shared while pending and after completion',
    () async {
      final pending = update('/A', artworkA)!;
      expect(update('/A', artworkA), isNull);
      expect(extract.requests, hasLength(1));
      extract.requests.single.complete([_red]);
      expect(await pending, isTrue);
      expect(cache.colors, hasLength(4));
      expect(cache.colors!.toSet(), hasLength(1));
      expect(update('/A', artworkA), isNull);
      expect(extract.requests, hasLength(1));
    },
  );

  test('A artwork returns after visiting a song without artwork', () async {
    final first = update('/A', artworkA)!;
    extract.requests[0].complete([_red]);
    expect(await first, isTrue);
    final original = cache.colors;

    expect(update('/B', null), isNull);
    expect(cache.colors, isNull);
    final restored = update('/A', artworkA)!;
    expect(extract.requests, hasLength(2));
    extract.requests[1].complete([_red]);
    expect(await restored, isTrue);
    expect(cache.colors, orderedEquals(original!));
  });

  test(
    'same song and artwork get new colours when the theme changes',
    () async {
      final lightRequest = update('/A', artworkA)!;
      extract.requests[0].complete([_red]);
      expect(await lightRequest, isTrue);
      final light = cache.colors!.first;

      final darkRequest = update('/A', artworkA, dark: true)!;
      expect(cache.colors, isNull);
      extract.requests[1].complete([_red]);
      expect(await darkRequest, isTrue);
      final dark = cache.colors!.first;
      expect(dark, isNot(light));
      expect(
        HSLColor.fromColor(light).lightness,
        inInclusiveRange(0.346, 0.554),
      );
      expect(
        HSLColor.fromColor(dark).lightness,
        inInclusiveRange(0.216, 0.344),
      );
      expect(
        HSLColor.fromColor(light).saturation,
        inInclusiveRange(0.276, 0.504),
      );
      expect(
        HSLColor.fromColor(dark).saturation,
        inInclusiveRange(0.316, 0.584),
      );

      final lightAgain = update('/A', artworkA)!;
      extract.requests[2].complete([_red]);
      expect(await lightAgain, isTrue);
      expect(cache.colors!.first, light);
    },
  );

  test('mesh mode restores the original palette limits', () async {
    final compatible = update('/A', artworkA, dark: true)!;
    extract.requests[0].complete([_red]);
    expect(await compatible, isTrue);
    final compatibleColor = cache.colors!.first;

    final meshMode = cache.update(
      songPath: '/A',
      artwork: artworkA,
      isDarkTheme: true,
      legacyMeshPalette: true,
    )!;
    expect(extract.requests, hasLength(2));
    extract.requests[1].complete([_red]);
    expect(await meshMode, isTrue);
    final meshColor = cache.colors!.first;
    expect(meshColor, isNot(compatibleColor));
    expect(
      HSLColor.fromColor(meshColor).lightness,
      inInclusiveRange(0.078, 0.182),
    );
    expect(
      HSLColor.fromColor(meshColor).saturation,
      inInclusiveRange(0.176, 0.354),
    );
  });

  test(
    'new artwork at the same path supersedes an in-flight extraction',
    () async {
      final oldRequest = update('/A', artworkA)!;
      final newRequest = update('/A', artworkB)!;
      expect(extract.artworks, [same(artworkA), same(artworkB)]);
      expect(extract.requests, hasLength(2));
      extract.requests[1].complete([_blue]);
      expect(await newRequest, isTrue);
      final current = cache.colors;
      extract.requests[0].complete([_red]);
      expect(await oldRequest, isFalse);
      expect(cache.colors, same(current));
    },
  );

  test(
    'song path changes supersede older results even for shared artwork',
    () async {
      final oldRequest = update('/A', artworkA)!;
      final newRequest = update('/B', artworkA)!;
      extract.requests[1].complete([_blue]);
      expect(await newRequest, isTrue);
      final current = cache.colors;
      extract.requests[0].complete([_red]);
      expect(await oldRequest, isFalse);
      expect(cache.colors, same(current));
    },
  );

  test(
    'returning to A cannot revive its request from before missing artwork',
    () async {
      final oldRequest = update('/A', artworkA)!;
      expect(update('/B', null), isNull);
      final restored = update('/A', artworkA)!;
      extract.requests[0].complete([_red]);
      expect(await oldRequest, isFalse);
      expect(cache.colors, isNull);
      extract.requests[1].complete([_blue]);
      expect(await restored, isTrue);
      expect(cache.colors, isNotNull);
    },
  );

  test('no current song invalidates pending extraction', () async {
    final pending = update('/A', artworkA)!;
    expect(update(null, null), isNull);
    extract.requests.single.complete([_red]);
    expect(await pending, isFalse);
    expect(cache.colors, isNull);
  });

  test('dispose prevents pending results and further extraction', () async {
    final pending = update('/A', artworkA)!;
    cache.dispose();
    extract.requests.single.complete([_red]);
    expect(await pending, isFalse);
    expect(cache.colors, isNull);
    expect(update('/B', artworkB), isNull);
    expect(extract.requests, hasLength(1));
  });

  test('failed extraction does not block the next artwork', () async {
    final failed = update('/A', artworkA)!;
    extract.requests[0].completeError(StateError('test decode failure'));
    expect(await failed, isFalse);
    expect(cache.colors, isNull);
    final recovered = update('/A', artworkB)!;
    extract.requests[1].complete([_blue]);
    expect(await recovered, isTrue);
    expect(cache.colors, hasLength(4));
  });

  test('empty extraction still supplies four fallback colours', () async {
    final pending = update('/A', artworkA)!;
    extract.requests.single.complete([]);
    expect(await pending, isTrue);
    expect(cache.colors, List<Color>.filled(4, Colors.blueGrey));
  });
}
