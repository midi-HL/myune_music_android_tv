import 'dart:typed_data';

import 'package:flutter/material.dart';

typedef ArtworkColorExtractor = Future<List<Color>> Function(Uint8List artwork);

/// Keeps only the palette for the current artwork/theme request.
///
/// [update] invalidates old colours immediately without notifying widgets, so
/// it may be called during build. A new request returns an asynchronous result
/// indicating whether a current palette was published; unchanged/empty inputs
/// return null. Failed requests keep the fallback until their inputs change.
class ArtworkPaletteCache {
  ArtworkPaletteCache({required ArtworkColorExtractor extract})
    : _extract = extract;

  final ArtworkColorExtractor _extract;
  _PaletteRequest? _request;
  List<Color>? _colors;
  int _generation = 0;
  bool _disposed = false;

  List<Color>? get colors => _colors;

  Future<bool>? update({
    required String? songPath,
    required Uint8List? artwork,
    required bool isDarkTheme,
    bool legacyMeshPalette = false,
  }) {
    if (_disposed) return null;

    if (songPath == null || artwork == null) {
      if (_request != null) {
        _request = null;
        _colors = null;
        _generation++;
      }
      return null;
    }

    final next = _PaletteRequest(
      songPath,
      artwork,
      isDarkTheme,
      legacyMeshPalette,
    );
    if (_request?.matches(next) ?? false) return null;

    _request = next;
    _colors = null;
    final generation = ++_generation;
    return _load(next, generation);
  }

  Future<bool> _load(_PaletteRequest request, int generation) async {
    try {
      final rawColors = await _extract(request.artwork);
      if (_disposed || generation != _generation) return false;

      final adjusted = rawColors.take(4).map((color) {
        final hsl = HSLColor.fromColor(color);
        final lightness = request.legacyMeshPalette
            ? (request.isDarkTheme
                  ? hsl.lightness.clamp(0.08, 0.18)
                  : hsl.lightness.clamp(0.35, 0.55))
            : (request.isDarkTheme
                  ? hsl.lightness.clamp(0.22, 0.34)
                  : hsl.lightness.clamp(0.35, 0.55));
        final saturation = request.legacyMeshPalette
            ? (request.isDarkTheme
                  ? hsl.saturation.clamp(0.18, 0.35)
                  : hsl.saturation.clamp(0.18, 0.38))
            : (request.isDarkTheme
                  ? hsl.saturation.clamp(0.32, 0.58)
                  : hsl.saturation.clamp(0.28, 0.50));
        return hsl
            .withLightness(lightness)
            .withSaturation(saturation)
            .toColor();
      }).toList();
      while (adjusted.length < 4) {
        adjusted.add(adjusted.isEmpty ? Colors.blueGrey : adjusted.first);
      }
      _colors = List<Color>.unmodifiable(adjusted);
      return true;
    } catch (_) {
      return false;
    }
  }

  void dispose() {
    _disposed = true;
    _generation++;
    _request = null;
    _colors = null;
  }
}

class _PaletteRequest {
  const _PaletteRequest(
    this.songPath,
    this.artwork,
    this.isDarkTheme,
    this.legacyMeshPalette,
  );

  final String songPath;
  final Uint8List artwork;
  final bool isDarkTheme;
  final bool legacyMeshPalette;

  bool matches(_PaletteRequest other) {
    return songPath == other.songPath &&
        identical(artwork, other.artwork) &&
        isDarkTheme == other.isDarkTheme &&
        legacyMeshPalette == other.legacyMeshPalette;
  }
}
