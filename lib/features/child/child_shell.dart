import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/theme.dart';
import '../../core/utils.dart';
import '../../data/cloud/push_service.dart';
import '../../data/cloud/sync_service.dart';
import '../../data/repository.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../state/study_timer.dart';
import '../../widgets/common.dart';
import '../../widgets/responsive_scaffold.dart';
import '../shared/homework_detail_page.dart';
import 'child_calendar_page.dart';
import 'child_me_page.dart';
import 'child_today_page.dart';

/// 孩子端外壳：今日 / 日历 / 我的。
///
/// 同时承担 FCM 新作业推送的统一落点调度：
/// - 点击系统推送（冷启动 / 后台唤醒）：强制同步最新作业，再直接打开那条新作业的详情页；
/// - 前台收到推送：静默刷新列表，并在底部给出「查看」提示条，不粗暴打断孩子当前阅读。
class ChildShell extends StatefulWidget {
  const ChildShell({super.key});

  @override
  State<ChildShell> createState() => _ChildShellState();
}

class _ChildShellState extends State<ChildShell> {
  int _index = 0;
  final List<bool> _visited = [true, false, false];
  DateTime? _calendarFocusDate;
  int _calendarFocusVersion = 0;

  AppState? _state;
  int _lastHandledOpenSeq = 0;
  int _lastHandledForegroundSeq = 0;
  bool _openingPush = false;
  int _pushEpoch = 0;

  static const _items = [
    NavItem(
      icon: Icons.today_outlined,
      activeIcon: Icons.today_rounded,
      label: '今日',
    ),
    NavItem(
      icon: Icons.calendar_month_outlined,
      activeIcon: Icons.calendar_month_rounded,
      label: '日历',
    ),
    NavItem(
      icon: Icons.person_outline,
      activeIcon: Icons.person_rounded,
      label: '我的',
    ),
  ];

  static const _titles = ['今日作业', '作业日历', '我的'];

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
    if (!mounted) return;
    final label = target.title.isNotEmpty
        ? target.title
        : (target.subject.isNotEmpty
            ? '收到新作业 · ${target.subject}'
            : '收到新作业');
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
    final child = state?.loggedChild;
    if (state == null || child == null || state.role != Role.child) return;

    final target = pending.target;
    if (target.isDoneNotice) return;
    if (target.childId.isNotEmpty && target.childId != child.id) return;

    _openingPush = true;
    final epoch = ++_pushEpoch;
    final messenger = ScaffoldMessenger.maybeOf(context);
    var loadingBannerShown = false;
    try {
      // 先回到根壳层，避免孩子原本停在另一条详情页时叠出两层详情
      Navigator.of(context).popUntil((route) => route.isFirst);

      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('正在同步新作业…'),
          duration: Duration(seconds: 8),
        ),
      );
      loadingBannerShown = true;

      // 冷启动时 AppState.init() 刚发起过一轮同步，先等它结束，
      // 拿到目标作业就不再重复跑一遍；后台点进则始终强制拉取，绕过 5 秒节流。
      if (pending.fromColdStart) {
        await SyncService.instance.whenIdle();
        final existing =
            await Repository.instance.homeworkById(target.homeworkId);
        if (existing == null) {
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
      _alignUnderlyingTab(dateStr);

      if (hw == null || hw.isDeleted) {
        messenger?.showSnackBar(
          const SnackBar(
            content: Text('作业列表已刷新'),
            duration: Duration(seconds: 2),
          ),
        );
        return;
      }

      // 放开锁再进入详情页：用户在详情页停留期间如果又有新推送，仍可响应
      _openingPush = false;
      final isToday = hw.date == todayKey();
      final preview = state.isParentPreview;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => HomeworkDetailPage(
            homework: hw,
            onToggleDone: preview ? null : (done) => state.setHomeworkDone(hw, done),
            trackTime: isToday && !preview,
          ),
        ),
      );

      if (!mounted || preview) return;
      await StudyTimer.instance.idle;
      final pendingSessions =
          await Repository.instance.pendingSessions(childId: child.id);
      if (pendingSessions.isNotEmpty) {
        unawaited(state.syncNow(pull: false));
      }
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

  /// 把底下的 Tab 对齐到新作业所在日期，孩子从详情页点返回时正好看到对应那天的列表。
  void _alignUnderlyingTab(String dateStr) {
    if (!mounted) return;
    if (dateStr.isEmpty || dateStr == todayKey()) {
      if (_index != 0) setState(() => _index = 0);
      return;
    }
    try {
      final parsed = parseDateKey(dateStr);
      setState(() {
        _calendarFocusDate = parsed;
        _calendarFocusVersion++;
        _visited[1] = true;
        _index = 1;
      });
    } catch (_) {
      if (_index != 0) setState(() => _index = 0);
    }
  }

  void _selectTab(int i) {
    if (_index == i) return;
    setState(() {
      _visited[i] = true;
      _index = i;
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = AppStateScope.of(context);
    final child = state.loggedChild;
    if (child == null) {
      return const Scaffold(body: EmptyState(title: '登录状态失效，请重新进入'));
    }

    return ResponsiveScaffold(
      title: _titles[_index],
      items: _items,
      index: _index,
      onChanged: _selectTab,
      animateTabSwitch: false,
      actions: [
        if (state.isParentPreview)
          TextButton.icon(
            onPressed: () => state.logoutChild(),
            icon: const Icon(Icons.undo_rounded, size: 16),
            label: const Text('退出预览'),
          ),
        Padding(
          padding: const EdgeInsets.only(right: 16),
          child: ChildAvatar(child: child, size: 30),
        ),
      ],
      railLeading: Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ChildAvatar(child: child, size: 34),
            if (state.isParentPreview) ...[
              const SizedBox(height: 8),
              IconButton(
                tooltip: '退出预览，返回家长端',
                onPressed: () => state.logoutChild(),
                icon: Icon(Icons.undo_rounded, size: 18, color: AppColors.primaryInk),
              ),
            ],
          ],
        ),
      ),
      builder: (context, device) => IndexedStack(
        index: _index,
        children: [
          _visited[0]
              ? ChildTodayPage(device: device, child: child)
              : const SizedBox.shrink(),
          _visited[1]
              ? ChildCalendarPage(
                  device: device,
                  child: child,
                  focusDate: _calendarFocusDate,
                  focusVersion: _calendarFocusVersion,
                )
              : const SizedBox.shrink(),
          _visited[2] ? ChildMePage(child: child) : const SizedBox.shrink(),
        ],
      ),
    );
  }
}
