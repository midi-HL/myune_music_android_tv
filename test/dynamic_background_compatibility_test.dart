import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_gradient/mesh_gradient.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/page/setting/tabs/playback_page_tab.dart';
import 'package:myune_music/services/audio/audio_service.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:myune_music/theme/theme_provider.dart';
import 'package:myune_music/widgets/song_detail_page/animated_album_background.dart';
import 'package:myune_music/page/song_detail_page.dart';

class _UnusedAudioService implements AudioService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('background integration tests must not start audio');
}

class _BackgroundNotifier extends PlaylistContentNotifier {
  _BackgroundNotifier(SettingsProvider settings, ThemeProvider theme)
    : super.forThemeTesting(
        settings,
        theme,
        NotificationService(),
        audioService: _UnusedAudioService(),
        extractArtworkColor: (_) async => Colors.blue,
      );

  Song? selectedSong;

  @override
  Song? get currentSong => selectedSong;
}

Future<Uint8List> _artwork(WidgetTester tester) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 32, 32),
    Paint()..color = Colors.purple,
  );
  final picture = recorder.endRecording();
  final image = (await tester.runAsync(() => picture.toImage(32, 32)))!;
  final data = (await tester.runAsync(
    () => image.toByteData(format: ui.ImageByteFormat.png),
  ))!;
  final bytes = Uint8List.fromList(data.buffer.asUint8List());
  image.dispose();
  picture.dispose();
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SettingsProvider settings;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = SettingsProvider();
    await settings.initializationFuture;
  });

  tearDown(() => settings.dispose());

  test(
    'compatibility mode defaults on and persists explicit changes',
    () async {
      expect(settings.dynamicBackgroundCompatibilityMode, isTrue);
      await settings.setDynamicBackgroundCompatibilityMode(false);
      expect(settings.dynamicBackgroundCompatibilityMode, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('dynamicBackgroundCompatibilityMode'), isFalse);

      final restored = SettingsProvider();
      await restored.initializationFuture;
      expect(restored.dynamicBackgroundCompatibilityMode, isFalse);
      restored.dispose();
    },
  );

  testWidgets('advanced mode is available only when dynamic background is on', (
    tester,
  ) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: const MaterialApp(home: Scaffold(body: PlaybackPageTab())),
      ),
    );

    final compatibilityFinder = find.byKey(
      const ValueKey('dynamic_background_compatibility_mode'),
    );
    var compatibilityTile = tester.widget<SwitchListTile>(compatibilityFinder);
    expect(compatibilityTile.value, isTrue);
    expect(compatibilityTile.onChanged, isNull);

    await tester.tap(find.text('播放页动态背景'));
    await tester.pump();
    compatibilityTile = tester.widget<SwitchListTile>(compatibilityFinder);
    expect(compatibilityTile.onChanged, isNotNull);
    compatibilityTile.onChanged!(false);
    await tester.pump();
    expect(settings.dynamicBackgroundCompatibilityMode, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('playback background switches renderer with its saved mode', (
    tester,
  ) async {
    final theme = ThemeProvider();
    await theme.initialize();
    addTearDown(theme.dispose);
    final notifier = _BackgroundNotifier(settings, theme)
      ..selectedSong = Song(
        title: 'Test',
        artist: 'Artist',
        filePath: '/test.mp3',
        albumArt: await _artwork(tester),
      );
    addTearDown(notifier.dispose);
    settings.setEnableDynamicBackground(true);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider<PlaylistContentNotifier>.value(
            value: notifier,
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: BackgroundBlurWidget(
              colorExtractor: (_) async => [
                Colors.red,
                Colors.green,
                Colors.blue,
                Colors.purple,
              ],
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    var background = tester.widget<AnimatedAlbumBackground>(
      find.byType(AnimatedAlbumBackground),
    );
    expect(background.compatibilityMode, isTrue);
    expect(find.byType(ImageFiltered), findsOneWidget);

    await settings.setDynamicBackgroundCompatibilityMode(false);
    await tester.pump();
    background = tester.widget<AnimatedAlbumBackground>(
      find.byType(AnimatedAlbumBackground),
    );
    expect(background.compatibilityMode, isFalse);
    expect(find.byType(MeshGradient), findsOneWidget);
    expect(find.byType(ImageFiltered), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
