import 'package:flutter/material.dart';

class NavigationNotifier extends ChangeNotifier {
  final List<String> _routeHistory = ['/playlist'];
  String get currentRoute => _routeHistory.last;

  bool get canPop => _routeHistory.length > 1;
  int _revision = 0;
  int get revision => _revision;
  bool Function()? _menuFocusHandler;
  VoidCallback? _rootResetHandler;

  void registerMenuFocusHandler(
    bool Function() handler, {
    VoidCallback? resetRoot,
  }) {
    _menuFocusHandler = handler;
    _rootResetHandler = resetRoot;
  }

  void unregisterMenuFocusHandler(bool Function() handler) {
    if (identical(_menuFocusHandler, handler)) {
      _menuFocusHandler = null;
      _rootResetHandler = null;
    }
  }

  bool returnToMenu() => _menuFocusHandler?.call() ?? false;

  void returnToRoot() {
    _rootResetHandler?.call();
    navigateTo('/playlist');
  }

  final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  void navigateTo(String routeName) {
    if (currentRoute == routeName) return;
    _routeHistory.clear();
    _routeHistory.add(routeName);
    _revision++;
    notifyListeners();
    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      routeName,
      (route) => false,
    );
  }

  void pushRoute(String routeName) {
    if (currentRoute == routeName) return;
    _routeHistory.add(routeName);
    _revision++;
    notifyListeners();
    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      routeName,
      (route) => false,
    );
  }

  void popRoute() {
    if (canPop) {
      _routeHistory.removeLast();
      _revision++;
      notifyListeners();
      navigatorKey.currentState?.pushNamedAndRemoveUntil(
        currentRoute,
        (route) => false,
      );
    }
  }
}
