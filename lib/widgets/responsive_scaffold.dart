import 'package:flutter/material.dart';

import '../core/breakpoints.dart';
import '../core/motion.dart';
import '../core/theme.dart';

class NavItem {
  const NavItem({
    required this.icon,
    required this.activeIcon,
    required this.label,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
}

/// 三档响应式外壳。
/// compact（<600dp）：底部导航 + 单列
/// medium（600–839dp）：底部导航 + 内容 560dp 居中
/// expanded（≥840dp）：左侧 NavigationRail + 内容自行分栏
class ResponsiveScaffold extends StatelessWidget {
  const ResponsiveScaffold({
    super.key,
    required this.title,
    required this.items,
    required this.index,
    required this.onChanged,
    required this.builder,
    this.actions,
    this.railLeading,
    this.railTrailing,
    this.floatingActionButton,
    this.animateTabSwitch = true,
  });

  final String title;
  final List<NavItem> items;
  final int index;
  final ValueChanged<int> onChanged;
  final Widget Function(BuildContext context, DeviceType device) builder;
  final List<Widget>? actions;
  final Widget? railLeading;
  final Widget? railTrailing;
  final Widget? floatingActionButton;

  /// 当外层用 `IndexedStack` 保活 Tab 时设为 false，避免每次切页重新挂 `ValueKey(index)` 销毁子树。
  final bool animateTabSwitch;

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final device = deviceTypeOf(width);

    if (device == DeviceType.expanded) {
      final trailing = railTrailing ??
          (actions != null && actions!.isNotEmpty
              ? Expanded(
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: actions!,
                      ),
                    ),
                  ),
                )
              : null);
      return Scaffold(
        floatingActionButton: floatingActionButton,
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: index,
              onDestinationSelected: onChanged,
              leading: railLeading ??
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
              trailing: trailing,
              destinations: [
                for (final item in items)
                  NavigationRailDestination(
                    icon: Icon(item.icon),
                    selectedIcon: Icon(item.activeIcon),
                    label: Text(item.label),
                  ),
              ],
            ),
            const VerticalDivider(width: 1),
            Expanded(child: _content(context, device)),
          ],
        ),
      );
    }

    return Scaffold(
      floatingActionButton: floatingActionButton,
      appBar: AppBar(title: Text(title), actions: actions),
      body: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: device == DeviceType.medium ? 560 : double.infinity,
          ),
          child: _content(context, device),
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: index,
        onDestinationSelected: onChanged,
        destinations: [
          for (final item in items)
            NavigationDestination(
              icon: Icon(item.icon),
              selectedIcon: Icon(item.activeIcon),
              label: item.label,
            ),
        ],
      ),
    );
  }

  /// 页签切换的过渡。
  Widget _content(BuildContext context, DeviceType device) {
    final page = builder(context, device);
    if (!animateTabSwitch || AppMotion.reduced(context)) return page;
    return KeyedSubtree(
      key: ValueKey<int>(index),
      child: RevealOnMount(
        duration: AppMotion.base,
        offsetY: 10,
        // 整屏缩放会让人以为页面在飞，这里只要位移和透明度。
        scaleFrom: 1,
        child: page,
      ),
    );
  }
}
