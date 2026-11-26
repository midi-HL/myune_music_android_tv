import 'dart:io';

import 'package:flutter/material.dart';

import '../../tv/tv_settings_tab.dart';
import 'tabs/general_tab.dart';
import 'tabs/personalization_tab.dart';
import 'tabs/playback_page_tab.dart';
import 'tabs/playback_settings_tab.dart';
import 'tabs/hotkeys_tab.dart';
import 'tabs/advanced_tab.dart';

// 定义应用版本号常量
const String appVersion = '0.9.5';

class SettingPage extends StatefulWidget {
  const SettingPage({super.key});

  @override
  State<SettingPage> createState() => _SettingPageState();
}

class _SettingPageState extends State<SettingPage> {
  int _selectedIndex = 0;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        // 左侧导航栏
        Container(
          width: 150,
          color: Colors.transparent,
          child: SettingsCategoryNavigation(
            selectedIndex: _selectedIndex,
            isAndroid: Platform.isAndroid,
            onSelected: (index) => setState(() => _selectedIndex = index),
          ),
        ),
        // 垂直分割线
        VerticalDivider(
          width: 1,
          thickness: 1,
          color: Theme.of(context).colorScheme.outlineVariant,
        ),
        // 右侧实际设置项
        Expanded(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 80),
            transitionBuilder: (Widget child, Animation<double> animation) {
              return FadeTransition(opacity: animation, child: child);
            },
            child: () {
              switch (_selectedIndex) {
                case 0:
                  return const GeneralTab(key: ValueKey('general'));
                case 1:
                  return const PersonalizationTab(
                    key: ValueKey('personalization'),
                  );
                case 2:
                  return const PlaybackPageTab(key: ValueKey('playback'));
                case 3:
                  return const PlaybackSettingsTab(
                    key: ValueKey('playback_settings'),
                  );
                case 4:
                  // Android 上该导航入口已隐藏，兜底返回空白页。
                  if (Platform.isAndroid) {
                    return const SizedBox.shrink(key: ValueKey('hotkeys'));
                  }
                  return const HotkeysTab(key: ValueKey('hotkeys'));
                case 5:
                  return const AdvancedTab(key: ValueKey('advanced'));
                case 6:
                  return const TvSettingsTab(key: ValueKey('tv_settings'));
                default:
                  return const SizedBox.shrink();
              }
            }(),
          ),
        ),
      ],
    );
  }
}

/// The category column must remain reachable on short screens and large UI scales.
class SettingsCategoryNavigation extends StatelessWidget {
  const SettingsCategoryNavigation({
    super.key,
    required this.selectedIndex,
    required this.isAndroid,
    required this.onSelected,
  });

  final int selectedIndex;
  final bool isAndroid;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    Widget item(int index, String title, IconData icon) => _SettingNavItem(
      index: index,
      title: title,
      icon: icon,
      isSelected: selectedIndex == index,
      onTap: () => onSelected(index),
    );

    return SizedBox(
      height: double.infinity,
      child: SingleChildScrollView(
        child: Column(
          children: [
            item(0, '常规', Icons.settings_outlined),
            item(1, '个性化', Icons.palette_outlined),
            item(2, '播放页', Icons.play_circle_outline),
            item(3, '播放设置', Icons.volume_up_outlined),
            // Android 没有全局快捷键；保留原来的平台入口。
            if (!isAndroid) item(4, '快捷键', Icons.keyboard_outlined),
            item(5, '高级', Icons.construction_outlined),
            if (isAndroid) item(6, '电视与输入', Icons.gamepad_outlined),
          ],
        ),
      ),
    );
  }
}

class _SettingNavItem extends StatefulWidget {
  final int index;
  final String title;
  final IconData icon;
  final bool isSelected;
  final VoidCallback onTap;

  const _SettingNavItem({
    required this.index,
    required this.title,
    required this.icon,
    required this.isSelected,
    required this.onTap,
  });

  @override
  State<_SettingNavItem> createState() => _SettingNavItemState();
}

class _SettingNavItemState extends State<_SettingNavItem> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      cursor: SystemMouseCursors.click,
      child: Material(
        color: widget.isSelected
            ? colorScheme.primary.withValues(alpha: 0.1)
            : _isHovered
            ? Colors.grey.withValues(alpha: 0.1)
            : Colors.transparent,
        child: InkWell(
          onTap: widget.onTap,
          child: ListTile(
            horizontalTitleGap: 8,
            contentPadding: const EdgeInsets.symmetric(horizontal: 12),
            leading: Icon(
              widget.icon,
              size: 20,
              color: widget.isSelected
                  ? colorScheme.primary
                  : colorScheme.onSurfaceVariant,
            ),
            title: AnimatedScale(
              duration: const Duration(milliseconds: 200),
              scale: widget.isSelected ? 1.05 : 1.0,
              alignment: Alignment.centerLeft,
              child: Text(
                widget.title,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  color: widget.isSelected ? colorScheme.primary : null,
                ),
              ),
            ),
            selected: widget.isSelected,
          ),
        ),
      ),
    );
  }
}
