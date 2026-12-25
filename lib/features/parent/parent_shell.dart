import 'package:flutter/material.dart';

import '../../core/breakpoints.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../../widgets/responsive_scaffold.dart';
import 'history_page.dart';
import 'parent_home_page.dart';
import 'parent_stats_page.dart';
import 'settings_page.dart';

/// 家长端外壳：布置 / 历史 / 统计 / 设置。
class ParentShell extends StatefulWidget {
  const ParentShell({super.key});

  @override
  State<ParentShell> createState() => _ParentShellState();
}

class _ParentShellState extends State<ParentShell> {
  int _index = 0;

  /// 懒加载保活已访问过的页签，避免切回布置/历史/统计时销毁状态并反复重拉网络数据。
  final List<bool> _visited = [true, false, false, false];

  static const _items = [
    NavItem(
      icon: Icons.edit_note_outlined,
      activeIcon: Icons.edit_note_rounded,
      label: '布置',
    ),
    NavItem(
      icon: Icons.history_outlined,
      activeIcon: Icons.history_rounded,
      label: '历史',
    ),
    NavItem(
      icon: Icons.insights_outlined,
      activeIcon: Icons.insights_rounded,
      label: '统计',
    ),
    NavItem(
      icon: Icons.settings_outlined,
      activeIcon: Icons.settings_rounded,
      label: '设置',
    ),
  ];

  static const _titles = ['布置作业', '历史作业', '统计', '设置'];

  void _selectTab(int i) {
    if (_index == i) return;
    setState(() {
      _visited[i] = true;
      _index = i;
    });
  }

  Widget _childSwitcher(AppState state, Child active) {
    return PopupMenuButton<String>(
      tooltip: '切换孩子',
      initialValue: active.id,
      onSelected: (id) => state.selectChild(id),
      itemBuilder: (_) => [
        for (final c in state.children)
          PopupMenuItem<String>(
            value: c.id,
            child: Row(
              children: [
                ChildAvatar(child: c, size: 24),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    c.name,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight:
                          c.id == active.id ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
                if (c.id == active.id)
                  Icon(Icons.check_rounded, size: 16, color: AppColors.primary),
              ],
            ),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Container(
          padding: const EdgeInsets.fromLTRB(4, 3, 8, 3),
          decoration: BoxDecoration(
            color: AppColors.surface2,
            borderRadius: BorderRadius.circular(AppRadius.full),
            border: Border.all(color: AppColors.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ChildAvatar(child: active, size: 22),
              const SizedBox(width: 5),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 72),
                child: Text(
                  active.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppText.caption,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
              ),
              Icon(
                Icons.arrow_drop_down_rounded,
                size: 16,
                color: AppColors.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = AppStateScope.of(context);
    final child = state.activeChild;

    // 一个孩子都没有时，先引导去加孩子，避免出现空壳页面
    if (child == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('先添加孩子')),
        body: SettingsPage(
          device: deviceTypeOf(MediaQuery.sizeOf(context).width),
        ),
      );
    }

    // 历史与统计页在多孩家庭顶部提供快捷切换孩子入口，不必跳回「布置」页切人
    final showSwitcher =
        state.children.length > 1 && (_index == 1 || _index == 2);

    return ResponsiveScaffold(
      title: _titles[_index],
      items: _items,
      index: _index,
      onChanged: _selectTab,
      animateTabSwitch: false,
      actions: showSwitcher ? [_childSwitcher(state, child)] : null,
      railLeading: Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Text(
          _titles[_index],
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: AppColors.textSecondary,
          ),
        ),
      ),
      builder: (context, device) => IndexedStack(
        index: _index,
        children: [
          _visited[0]
              ? ParentHomePage(device: device)
              : const SizedBox.shrink(),
          _visited[1] ? HistoryPage(device: device) : const SizedBox.shrink(),
          _visited[2]
              ? ParentStatsPage(device: device)
              : const SizedBox.shrink(),
          _visited[3] ? SettingsPage(device: device) : const SizedBox.shrink(),
        ],
      ),
    );
  }
}
