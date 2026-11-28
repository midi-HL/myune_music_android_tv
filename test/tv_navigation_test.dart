import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:myune_music/layout/navigation_notifier.dart';
import 'package:myune_music/layout/main_view.dart';
import 'package:myune_music/tv/tv_focus_nav.dart';
import 'package:myune_music/tv/tv_navigation.dart';
import 'package:myune_music/tv/tv_device.dart';
import 'package:myune_music/widgets/hover_overlay_control.dart';
import 'package:myune_music/page/song_list/album_detail_view.dart';
import 'package:myune_music/page/song_list/album_list.dart';
import 'package:myune_music/page/playlist/playlist_content_notifier.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/services/audio/audio_service.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:myune_music/theme/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _UnusedAudioService implements AudioService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('navigation test must not start native audio');
}

Future<void> back(WidgetTester tester) async {
  // The production handler deliberately coalesces duplicate native / Flutter Back events.
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 350)),
  );
  await TvBackHandler.handle();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('root Back requires a second press before exiting', (
    tester,
  ) async {
    final navigation = NavigationNotifier();
    addTearDown(navigation.dispose);
    var exits = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemNavigator.pop') exits++;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: navigation,
        child: MaterialApp(
          navigatorKey: tvRootNavigatorKey,
          navigatorObservers: [TvFocusNavigatorObserver()],
          home: Scaffold(key: tvScaffoldKey, body: const Text('home')),
        ),
      ),
    );
    await back(tester);
    expect(exits, 0);
    await back(tester);
    expect(exits, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('content Back selects its menu before returning to the root', (
    tester,
  ) async {
    final navigation = NavigationNotifier()..navigateTo('/statistics');
    final menu = FocusNode();
    final content = FocusNode();
    addTearDown(navigation.dispose);
    addTearDown(menu.dispose);
    addTearDown(content.dispose);
    bool returnToMenu() {
      if (menu.hasFocus) return false;
      menu.requestFocus();
      return true;
    }

    navigation.registerMenuFocusHandler(returnToMenu);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: navigation,
        child: MaterialApp(
          navigatorKey: tvRootNavigatorKey,
          navigatorObservers: [TvFocusNavigatorObserver()],
          home: Scaffold(
            body: Row(
              children: [
                Focus(
                  focusNode: menu,
                  child: const SizedBox(width: 80, height: 40),
                ),
                Focus(
                  focusNode: content,
                  child: const SizedBox(width: 80, height: 40),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    content.requestFocus();
    await tester.pump();
    expect(content.hasPrimaryFocus, isTrue);
    await back(tester);
    expect(menu.hasPrimaryFocus, isTrue);
    expect(navigation.currentRoute, '/statistics');
    await back(tester);
    expect(navigation.currentRoute, '/playlist');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Back scrolls a clipped current menu into view', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = SettingsProvider();
    await settings.initializationFuture;
    final theme = ThemeProvider();
    await theme.initialize();
    final notifications = NotificationService();
    final playlist = PlaylistContentNotifier.forThemeTesting(
      settings,
      theme,
      notifications,
      audioService: _UnusedAudioService(),
      extractArtworkColor: (_) async => Colors.blue,
    );
    final navigation = NavigationNotifier();
    final wasTv = TvDevice.isTv;
    TvDevice.isTv = true;
    tester.view.physicalSize = const Size(1000, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      TvDevice.isTv = wasTv;
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      playlist.dispose();
      navigation.dispose();
      notifications.dispose();
      settings.dispose();
      theme.dispose();
    });
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: navigation),
          ChangeNotifierProvider.value(value: playlist),
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider.value(value: notifications),
          ChangeNotifierProvider.value(value: theme),
        ],
        child: MaterialApp(
          navigatorKey: tvRootNavigatorKey,
          navigatorObservers: [TvFocusNavigatorObserver()],
          home: const Scaffold(body: MainView()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // The settings shortcut changes pages without scrolling the main rail.
    navigation.navigateTo('/settings');
    await tester.pumpAndSettle();
    final menu = find.byWidgetPredicate(
      (widget) =>
          widget is AndroidRailButton && widget.entry.routeName == '/settings',
    );
    expect(menu, findsOneWidget);
    expect(menu.hitTestable(), findsNothing);
    await back(tester);
    expect(navigation.currentRoute, '/settings');
    expect(menu.hitTestable(), findsOneWidget);
    expect(
      tester.widget<AndroidRailButton>(menu).focusNode!.hasPrimaryFocus,
      isTrue,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant(<TargetPlatform>{TargetPlatform.android}));

  testWidgets('a root route round trip cancels a pending double Back exit', (
    tester,
  ) async {
    final navigation = NavigationNotifier();
    addTearDown(navigation.dispose);
    var exits = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemNavigator.pop') exits++;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: navigation,
        child: MaterialApp(
          navigatorKey: tvRootNavigatorKey,
          navigatorObservers: [TvFocusNavigatorObserver()],
          home: Scaffold(key: tvScaffoldKey, body: const Text('home')),
        ),
      ),
    );
    await back(tester);
    tvRootNavigatorKey.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('player')),
      ),
    );
    await tester.pumpAndSettle();
    tvRootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    await back(tester);
    expect(exits, 0);
    await back(tester);
    expect(exits, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('closing an overlay cancels a pending root exit', (tester) async {
    final navigation = NavigationNotifier();
    addTearDown(navigation.dispose);
    var exits = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemNavigator.pop') exits++;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: navigation,
        child: MaterialApp(
          navigatorKey: tvRootNavigatorKey,
          navigatorObservers: [TvFocusNavigatorObserver()],
          home: Scaffold(key: tvScaffoldKey, body: const Text('home')),
        ),
      ),
    );
    await back(tester);
    var closed = false;
    TvOverlayRegistry.instance.add(() => closed = true);
    await back(tester);
    expect(closed, isTrue);
    expect(exits, 0);
    await back(tester);
    expect(exits, 0);
    await back(tester);
    expect(exits, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final pushed in [false, true]) {
    for (final source in ['tv', 'system', 'button']) {
      testWidgets(
        'album Back returns to its grid before its origin (push=$pushed, source=$source)',
        (tester) async {
          SharedPreferences.setMockInitialValues({});
          final settings = SettingsProvider();
          await settings.initializationFuture;
          final theme = ThemeProvider();
          await theme.initialize();
          final notifications = NotificationService();
          final playlist = PlaylistContentNotifier.forThemeTesting(
            settings,
            theme,
            notifications,
            audioService: _UnusedAudioService(),
            extractArtworkColor: (_) async => Colors.blue,
          );
          final navigation = NavigationNotifier();
          if (pushed) {
            navigation.pushRoute('/albums');
          } else {
            navigation.navigateTo('/albums');
          }
          playlist.setActiveAlbumView('fixture album');
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: navigation),
                ChangeNotifierProvider.value(value: playlist),
                ChangeNotifierProvider.value(value: settings),
                ChangeNotifierProvider.value(value: notifications),
              ],
              child: MaterialApp(
                navigatorKey: tvRootNavigatorKey,
                navigatorObservers: [TvFocusNavigatorObserver()],
                home: PopScope(
                  canPop: false,
                  onPopInvokedWithResult: (didPop, _) {
                    if (!didPop) TvBackHandler.handle();
                  },
                  child: Scaffold(key: tvScaffoldKey, body: const AlbumList()),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(AlbumDetailView), findsOneWidget);
          playlist.startSearch();
          await tester.pumpAndSettle();
          if (source == 'button') {
            tester
                .widget<AlbumDetailView>(find.byType(AlbumDetailView))
                .onBack();
            await tester.pumpAndSettle();
          } else if (source == 'system') {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 350)),
            );
            await tester.binding.handlePopRoute();
            await tester.pumpAndSettle();
          } else {
            await back(tester);
          }
          expect(playlist.currentDetailViewContext, DetailViewContext.playlist);
          expect(playlist.isSearching, isFalse);
          expect(navigation.currentRoute, '/albums');
          expect(find.byType(AlbumDetailView), findsNothing);
          if (pushed) {
            await back(tester);
            expect(navigation.currentRoute, '/playlist');
          }
          await tester.pumpWidget(const SizedBox.shrink());
          playlist.dispose();
          navigation.dispose();
          notifications.dispose();
          settings.dispose();
          theme.dispose();
        },
      );
    }
  }

  testWidgets('opening queue dismisses the old persistent volume overlay', (
    tester,
  ) async {
    final navigation = NavigationNotifier();
    addTearDown(navigation.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: navigation,
        child: MaterialApp(
          navigatorKey: tvRootNavigatorKey,
          navigatorObservers: [TvFocusNavigatorObserver()],
          home: Scaffold(
            key: tvScaffoldKey,
            endDrawer: const Drawer(child: Text('queue')),
            body: HoverOverlayControl(
              icon: Icons.volume_up,
              iconColor: Colors.blue,
              overlayOffset: const Offset(0, 50),
              overlayContentBuilder: (_) => TextButton(
                onPressed: () {},
                child: const Text('volume overlay'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.volume_up));
    await tester.pumpAndSettle();
    expect(TvOverlayRegistry.instance.hasOverlay, isTrue);
    TvBackHandler.openQueue();
    await tester.pumpAndSettle();
    expect(tvScaffoldKey.currentState!.isEndDrawerOpen, isTrue);
    expect(TvOverlayRegistry.instance.hasOverlay, isFalse);
    expect(find.text('volume overlay'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Back closes popup in nested Navigator instead of exiting app', (
    tester,
  ) async {
    final navigation = NavigationNotifier();
    addTearDown(navigation.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: navigation,
        child: MaterialApp(
          navigatorKey: tvRootNavigatorKey,
          navigatorObservers: [TvFocusNavigatorObserver()],
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('inner page')),
            ),
          ),
        ),
      ),
    );
    final menu = showMenu<String>(
      context: tester.element(find.text('inner page')),
      position: const RelativeRect.fromLTRB(20, 20, 100, 100),
      items: const [PopupMenuItem(value: 'item', child: Text('song action'))],
    );
    await tester.pumpAndSettle();
    await back(tester);
    await menu;
    expect(find.text('song action'), findsNothing);
    expect(find.text('inner page'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Back closes dialog above drawer before closing the drawer', (
    tester,
  ) async {
    final navigation = NavigationNotifier();
    addTearDown(navigation.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: navigation,
        child: MaterialApp(
          navigatorKey: tvRootNavigatorKey,
          navigatorObservers: [TvFocusNavigatorObserver()],
          home: Scaffold(
            key: tvScaffoldKey,
            endDrawer: const Drawer(
              child: TextButton(onPressed: null, child: Text('queue')),
            ),
            body: const Text('home'),
          ),
        ),
      ),
    );
    tvScaffoldKey.currentState!.openEndDrawer();
    await tester.pumpAndSettle();
    final dialog = showDialog<void>(
      context: tvScaffoldKey.currentContext!,
      builder: (_) => const AlertDialog(title: Text('save queue')),
    );
    await tester.pumpAndSettle();
    await back(tester);
    await dialog;
    expect(find.text('save queue'), findsNothing);
    expect(tvScaffoldKey.currentState!.isEndDrawerOpen, isTrue);
    await back(tester);
    expect(tvScaffoldKey.currentState!.isEndDrawerOpen, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'active page gets Back and stale callback cannot remove replacement',
    (tester) async {
      final navigation = NavigationNotifier();
      addTearDown(navigation.dispose);
      var calls = 0;
      var exits = 0;
      bool stale() => false;
      bool active() {
        calls++;
        return true;
      }

      TvBackHandler.registerPageHandler('/playlist', stale);
      TvBackHandler.registerPageHandler('/playlist', active);
      TvBackHandler.unregisterPageHandler('/playlist', stale);
      addTearDown(
        () => TvBackHandler.unregisterPageHandler('/playlist', active),
      );
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'SystemNavigator.pop') exits++;
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: navigation,
          child: MaterialApp(
            navigatorKey: tvRootNavigatorKey,
            navigatorObservers: [TvFocusNavigatorObserver()],
            home: const Scaffold(body: Text('network content')),
          ),
        ),
      );
      await back(tester);
      expect(calls, 1);
      expect(exits, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
