import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/breakpoints.dart';
import '../../core/theme.dart';
import '../../core/utils.dart';
import '../../data/cloud/push_service.dart';
import '../../data/cloud/sync_service.dart';
import '../../data/repository.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../../widgets/responsive_scaffold.dart';
import '../shared/homework_detail_page.dart';
import 'history_page.dart';
import 'homework_edit_page.dart';
import 'parent_home_page.dart';
import 'parent_stats_page.dart';
import 'settings_page.dart';

/// 家长端外壳：布置 / 历史 / 统计 / 设置。
///
/// 同时承接孩子标记作业完成后的 FCM 反向通知调度：
/// - 点击系统推送（冷启动 / 后台唤醒）：自动切到对应孩子、强制同步并直达该作业详情页；
/// - 前台收到通知：静默刷新完成状态，并在底部弹出「查看」提示条。
class ParentShell extends StatefulWidget {
  const ParentShell({super.key});

  @override
  State<ParentShell> createState() => _ParentShellState();
}

class _ParentShellState extends State<ParentShell> {
  int _index = 0;

  /// 懒加载保活已访问过的页签，避免切回布置/历史/统计时销毁状态并反复重拉网络数据。
  final List<bool> _visited = [true, false, false, false];

  AppState? _state;
  int _lastHandledOpenSeq = 0;
  int _lastHandledForegroundSeq = 0;
  bool _openingPush = false;
  int _pushEpoch = 0;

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

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = AppStateScope.of(context);
    if (!identical(next, _state)) {
      _state?.removeListener(_onStateChanged);
      _state = next;
      _state!.addListener(_onStateChanged);
      WidgetsBinding.instance.addPostFrameCallback((_) => _onStateChanged());
    }
  }

  @override
  void dispose() {
    _state?.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    final state = _state;
    if (state == null) return;

    final pendingOpen = state.pendingPushOpen;
    if (!_openingPush &&
        pendingOpen != null &&
        pendingOpen.seq != _lastHandledOpenSeq) {
      _lastHandledOpenSeq = pendingOpen.seq;
      state.consumePendingPushOpen(pendingOpen.seq);
      unawaited(_openHomeworkFromPush(pendingOpen));
    }

    final fg = state.foregroundPushNotice;
    if (fg != null && fg.seq != _lastHandledForegroundSeq) {
      _lastHandledForegroundSeq = fg.seq;
      state.consumeForegroundPushNotice(fg.seq);
      _showForegroundBanner(fg.target);
    }
  }

  void _showForegroundBanner(PushHomeworkTarget target) {
    if (!mounted || !target.isDoneNotice) return;
    final who = target.childName.isNotEmpty ? target.childName : '孩子';
    final label = target.title.isNotEmpty
        ? target.title
        : (target.subject.isNotEmpty
            ? '$who完成了 · ${target.subject}'
            : '$who完成了作业');
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(label),
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: '查看',
          onPressed: () {
            _state?.queuePushOpen(target, fromColdStart: false);
          },
        ),
      ),
    );
  }

  Future<void> _openHomeworkFromPush(PendingPushOpen pending) async {
    if (_openingPush) return;
    final state = _state;
    if (state == null || state.role != Role.parent) return;

    final target = pending.target;
    if (!target.isDoneNotice) return;

    _openingPush = true;
    final epoch = ++_pushEpoch;
    final messenger = ScaffoldMessenger.maybeOf(context);
    var loadingBannerShown = false;
    try {
      Navigator.of(context).popUntil((route) => route.isFirst);

      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('正在同步作业完成状态…'),
          duration: Duration(seconds: 8),
        ),
      );
      loadingBannerShown = true;

      // 多孩家庭：先切到完成作业的那个孩子，确保同步和底页列表都对准同一人
      if (target.childId.isNotEmpty &&
          state.activeChild?.id != target.childId &&
          state.children.any((c) => c.id == target.childId)) {
        await state.selectChild(target.childId);
      }
      if (!mounted || epoch != _pushEpoch) return;

      if (pending.fromColdStart) {
        await SyncService.instance.whenIdle();
        final existing =
            await Repository.instance.homeworkById(target.homeworkId);
        if (existing == null || !existing.isDone) {
          await state.syncNow();
        }
      } else {
        await state.syncNow();
      }
      if (!mounted || epoch != _pushEpoch) return;

      final hw = await Repository.instance.homeworkById(target.homeworkId);
      if (!mounted || epoch != _pushEpoch) return;
      messenger?.hideCurrentSnackBar();
      loadingBannerShown = false;

      final dateStr =
          (hw != null && hw.date.isNotEmpty) ? hw.date : target.date;
      if (dateStr.isEmpty || dateStr == todayKey()) {
        if (_index != 0) setState(() => _index = 0);
      } else {
        setState(() {
          _visited[1] = true;
          _index = 1;
        });
      }

      if (hw == null || hw.isDeleted) {
        messenger?.showSnackBar(
          const SnackBar(
            content: Text('作业状态已刷新'),
            duration: Duration(seconds: 2),
          ),
        );
        return;
      }

      _openingPush = false;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => HomeworkDetailPage(
            homework: hw,
            showDoneState: true,
            onEdit: (current) async {
              final changed = await Navigator.of(context).push<bool>(
                MaterialPageRoute(
                  builder: (_) => HomeworkEditPage(
                    childId: current.childId,
                    date: parseDateKey(current.date),
                    existing: current,
                  ),
                ),
              );
              if (changed != true) return null;
              return Repository.instance.homeworkById(current.id);
            },
          ),
        ),
      );
    } catch (_) {
      if (loadingBannerShown) messenger?.hideCurrentSnackBar();
    } finally {
      if (epoch == _pushEpoch) {
        _openingPush = false;
      }
      if (mounted && _state?.pendingPushOpen != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _onStateChanged());
      }
    }
  }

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
