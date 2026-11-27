import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/services/audio/audio_service.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:myune_music/theme/theme_provider.dart';

// Native audio is outside this seam. Every extraction and commit below runs
// PlaylistContentNotifier's actual production method, not a copy of its guard.
class _UnusedAudioService implements AudioService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('theme-only tests must not start native audio');
}

class _ThemeNotifier extends PlaylistContentNotifier {
  _ThemeNotifier(
    SettingsProvider settings,
    ThemeProvider theme,
    Future<Color?> Function(Uint8List) extract,
  ) : super.forThemeTesting(
        settings,
        theme,
        NotificationService(),
        audioService: _UnusedAudioService(),
        extractArtworkColor: extract,
      );

  Song? selectedSong;
  @override
  Song? get currentSong => selectedSong;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SettingsProvider settings;
  late ThemeProvider theme;
  late _ThemeNotifier notifier;
  late Map<Uint8List, Completer<Color?>> extractions;

  Song song(String path, int cover) => Song(
    title: path,
    artist: 'artist',
    filePath: path,
    albumArt: Uint8List.fromList([cover]),
  );

  Future<void> extract(Song selected) {
    notifier.selectedSong = selected;
    return notifier.extractAndApplyDynamicColor(selected.albumArt);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({'useDynamicColor': true});
    settings = SettingsProvider();
    await settings.initializationFuture;
    theme = ThemeProvider();
    await theme.initialize();
    extractions = <Uint8List, Completer<Color?>>{};
    notifier = _ThemeNotifier(settings, theme, (art) {
      final pending = Completer<Color?>();
      extractions[art] = pending;
      return pending.future;
    });
  });

  tearDown(() {
    notifier.dispose();
    theme.dispose();
    settings.dispose();
  });

  test(
    'latest song wins when the previous extraction completes last',
    () async {
      final a = song('/a.mp3', 1);
      final b = song('/b.mp3', 2);
      final first = extract(a);
      final second = extract(b);
      extractions[b.albumArt!]!.complete(Colors.green);
      await second;
      extractions[a.albumArt!]!.complete(Colors.red);
      await first;
      expect(theme.currentSeedColor, Colors.green);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('user_seed_color'), Colors.green.toARGB32());
    },
  );

  test(
    'a replaced cover for the same song path supersedes the old cover',
    () async {
      final oldCover = song('/same.mp3', 1);
      final newCover = song('/same.mp3', 2);
      final first = extract(oldCover);
      final second = extract(newCover);
      extractions[newCover.albumArt!]!.complete(Colors.purple);
      await second;
      extractions[oldCover.albumArt!]!.complete(Colors.orange);
      await first;
      expect(theme.currentSeedColor, Colors.purple);
    },
  );

  test(
    'a song change invalidates old art even before its extraction starts',
    () async {
      final a = song('/a.mp3', 1);
      final pending = extract(a);
      notifier.selectedSong = song('/b.mp3', 2);
      final before = theme.currentSeedColor;
      extractions[a.albumArt!]!.complete(Colors.red);
      await pending;
      expect(theme.currentSeedColor, before);
    },
  );

  test(
    'metadata refresh with the same artwork keeps the valid extraction',
    () async {
      final a = song('/a.mp3', 1);
      final pending = extract(a);
      notifier.selectedSong = Song(
        title: 'refreshed title',
        artist: a.artist,
        filePath: a.filePath,
        albumArt: a.albumArt,
      );
      extractions[a.albumArt!]!.complete(Colors.green);
      await pending;
      expect(theme.currentSeedColor, Colors.green);
    },
  );

  test('an empty-cover update cancels a previous pending extraction', () async {
    final a = song('/a.mp3', 1);
    final pending = extract(a);
    notifier.selectedSong = Song(
      title: 'none',
      artist: 'artist',
      filePath: '/none.mp3',
    );
    await notifier.extractAndApplyDynamicColor(null);
    final before = theme.currentSeedColor;
    extractions[a.albumArt!]!.complete(Colors.red);
    await pending;
    expect(theme.currentSeedColor, before);
  });

  test(
    'turning dynamic color off and on invalidates an already running request',
    () async {
      final a = song('/a.mp3', 1);
      final pending = extract(a);
      settings.setUseDynamicColor(false);
      settings.setUseDynamicColor(true);
      final before = theme.currentSeedColor;
      extractions[a.albumArt!]!.complete(Colors.red);
      await pending;
      expect(theme.currentSeedColor, before);
      // A fresh request after reenabling still applies normally.
      final fresh = extract(a);
      extractions[a.albumArt!]!.complete(Colors.green);
      await fresh;
      expect(theme.currentSeedColor, Colors.green);
    },
  );

  test(
    'manually choosing the current color still invalidates old artwork',
    () async {
      final a = song('/a.mp3', 1);
      final pending = extract(a);
      final manual = theme.currentSeedColor;
      await theme.setSeedColor(manual, isManual: true);
      extractions[a.albumArt!]!.complete(Colors.red);
      await pending;
      expect(theme.currentSeedColor, manual);
      expect(theme.lastManualSeedColor, manual);
    },
  );

  test(
    'restoring the manual color cancels an old result even if no repaint is needed',
    () async {
      final a = song('/a.mp3', 1);
      final pending = extract(a);
      await theme.restoreLastManualColor();
      final manual = theme.lastManualSeedColor;
      extractions[a.albumArt!]!.complete(Colors.red);
      await pending;
      expect(theme.currentSeedColor, manual);
    },
  );

  test(
    'dispose suppresses a pending theme update and releases the settings listener',
    () async {
      final a = song('/a.mp3', 1);
      final pending = extract(a);
      var changes = 0;
      theme.addListener(() => changes++);
      notifier.dispose();
      // Replace the disposed fixture so tearDown owns one live notifier.
      notifier = _ThemeNotifier(settings, theme, (_) async => Colors.green);
      settings.setUseDynamicColor(false);
      extractions[a.albumArt!]!.complete(Colors.red);
      await pending;
      expect(changes, 0);
    },
  );

  test(
    'a failed extraction does not prevent a later successful request',
    () async {
      final a = song('/a.mp3', 1);
      final failed = extract(a);
      extractions[a.albumArt!]!.completeError(StateError('invalid artwork'));
      await failed;
      final fresh = extract(a);
      extractions[a.albumArt!]!.complete(Colors.green);
      await fresh;
      expect(theme.currentSeedColor, Colors.green);
    },
  );
}
