import 'dart:async';

import 'package:flutter/material.dart';
import 'package:table_calendar/table_calendar.dart';

import '../../core/breakpoints.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../core/utils.dart';
import '../../data/repository.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../../widgets/homework_card.dart';
import '../shared/homework_detail_page.dart';

/// 孩子端日历：有作业的日期打点，点某天看那天的作业。
class ChildCalendarPage extends StatefulWidget {
  const ChildCalendarPage({
    super.key,
    required this.device,
    required this.child,
    this.focusDate,
    this.focusVersion = 0,
  });

  final DeviceType device;
  final Child child;

  /// 由外部（如点击推送打开非今日作业）指定要定位的日期。
  final DateTime? focusDate;
  final int focusVersion;

  @override
  State<ChildCalendarPage> createState() => _ChildCalendarPageState();
}

class _ChildCalendarPageState extends State<ChildCalendarPage> {
  static final DateTime _firstDay = DateTime(2020);

  final _repo = Repository.instance;
  late DateTime _focused = _clampDate(widget.focusDate ?? DateTime.now());
  late DateTime _selected = _clampDate(widget.focusDate ?? DateTime.now());
  Set<String> _marked = {};
  List<Homework> _dayItems = [];
  bool _loading = true;
  int _lastSyncStamp = -1;

  static DateTime get _lastDay => DateTime.now().add(const Duration(days: 365));

  static DateTime _clampDate(DateTime d) {
    final last = _lastDay;
    if (d.isBefore(_firstDay)) return _firstDay;
    if (d.isAfter(last)) return last;
    return d;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final stamp = AppStateScope.of(context).syncStamp;
    if (_lastSyncStamp != -1 && stamp != _lastSyncStamp) {
      unawaited(_loadMarks(_focused.year, _focused.month));
      unawaited(_loadDay(_selected));
    }
    _lastSyncStamp = stamp;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadMarks(_focused.year, _focused.month));
    unawaited(_loadDay(_selected));
  }

  @override
  void didUpdateWidget(covariant ChildCalendarPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.child.id != widget.child.id) {
      unawaited(_loadMarks(_focused.year, _focused.month));
      unawaited(_loadDay(_selected));
    }
    if (widget.focusVersion != oldWidget.focusVersion &&
        widget.focusDate != null) {
      final target = _clampDate(widget.focusDate!);
      setState(() {
        _focused = target;
        _selected = target;
      });
      unawaited(_loadMarks(target.year, target.month));
      unawaited(_loadDay(target));
    }
  }

  Future<void> _loadMarks(int year, int month) async {
    final set = await _repo.datesWithHomework(widget.child.id, year, month);
    if (!mounted) return;
    if (_focused.year != year || _focused.month != month) return;
    setState(() => _marked = set);
  }

  Future<void> _loadDay(DateTime day) async {
    final key = dateKey(day);
    final rows = await _repo.homeworkByDate(widget.child.id, key);
    if (!mounted || dateKey(_selected) != key) return;
    setState(() {
      _dayItems = rows;
      _loading = false;
    });
  }

  Future<void> _onRefresh() async {
    await AppStateScope.read(context).syncNow();
    if (!mounted) return;
    await Future.wait([
      _loadMarks(_focused.year, _focused.month),
      _loadDay(_selected),
    ]);
  }

  /// 点卡片 → 整页详情。
  ///
  /// 不传 trackTime：日历是**回看**场景，翻前几天的作业不该产生学习时长，
  /// 否则家长统计里会凭空多出几分钟。计时只在「今日」页做。
  Future<void> _openDetail(Homework hw) async {
    final day = _selected;
    final preview = AppStateScope.read(context).isParentPreview;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => HomeworkDetailPage(
          homework: hw,
          onToggleDone: preview ? null : (done) => _setDone(hw, done),
          trackTime: false,
        ),
      ),
    );
    if (!mounted) return;
    await _loadDay(day);
  }

  /// 在详情页里补打勾/撤销。
  Future<void> _setDone(Homework hw, bool next) async {
    final state = AppStateScope.read(context);
    if (state.isParentPreview) return;
    setState(() {
      final i = _dayItems.indexWhere((e) => e.id == hw.id);
      if (i != -1) {
        _dayItems[i] = _dayItems[i].copyWith(
          isDone: next,
          doneAt: next ? DateTime.now().millisecondsSinceEpoch : null,
          clearDoneAt: !next,
        );
      }
    });
    await state.setHomeworkDone(hw, next);
  }

  Widget _calendarCard() {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: AppColors.border),
      ),
      child: TableCalendar(
        locale: 'zh_CN',
        firstDay: _firstDay,
        lastDay: _lastDay,
        focusedDay: _focused,
        currentDay: DateTime.now(),
        rowHeight: 44,
        daysOfWeekHeight: 28,
        availableCalendarFormats: const {CalendarFormat.month: '月'},
        headerStyle: HeaderStyle(
          formatButtonVisible: false,
          titleCentered: true,
          titleTextStyle: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: AppColors.textPrimary,
          ),
          leftChevronIcon: Icon(Icons.chevron_left,
              size: 22, color: AppColors.textSecondary),
          rightChevronIcon: Icon(Icons.chevron_right,
              size: 22, color: AppColors.textSecondary),
        ),
        daysOfWeekStyle: DaysOfWeekStyle(
          weekdayStyle: TextStyle(fontSize: 11, color: AppColors.textTertiary),
          weekendStyle: TextStyle(fontSize: 11, color: AppColors.textTertiary),
        ),
        calendarStyle: CalendarStyle(
          outsideDaysVisible: false,
          defaultTextStyle: const TextStyle(fontSize: 13),
          weekendTextStyle: const TextStyle(fontSize: 13),
          todayDecoration: BoxDecoration(
            color: AppColors.seed.withValues(alpha: 0.15),
            shape: BoxShape.circle,
          ),
          todayTextStyle: TextStyle(
            color: AppColors.seed,
            fontWeight: FontWeight.w600,
            fontSize: 13,
          ),
          selectedDecoration: BoxDecoration(
            color: AppColors.seed,
            shape: BoxShape.circle,
          ),
          selectedTextStyle: TextStyle(
            color: AppColors.onAccent,
            fontWeight: FontWeight.w600,
            fontSize: 13,
          ),
        ),
        selectedDayPredicate: (d) => isSameDay(d, _selected),
        eventLoader: (day) =>
            _marked.contains(dateKey(day)) ? const [true] : const [],
        calendarBuilders: CalendarBuilders(
          markerBuilder: (context, day, events) {
            if (events.isEmpty) return null;
            final isSelected = isSameDay(day, _selected);
            return Positioned(
              bottom: 4,
              child: Container(
                width: 4,
                height: 4,
                decoration: BoxDecoration(
                  color: isSelected
                      ? AppColors.onAccent
                      : AppColors.seed.withValues(alpha: 0.7),
                  shape: BoxShape.circle,
                ),
              ),
            );
          },
        ),
        onDaySelected: (selected, focused) {
          setState(() {
            _selected = selected;
            _focused = focused;
          });
          _loadDay(selected);
        },
        onPageChanged: (focused) {
          setState(() => _focused = focused);
          _loadMarks(focused.year, focused.month);
        },
      ),
    );
  }

  Widget _dayList() {
    final doneCount = _dayItems.where((e) => e.isDone).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
          child: Row(
            children: [
              Text(
                relativeDate(dateKey(_selected)),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(width: 8),
              if (_dayItems.isNotEmpty)
                Text(
                  '已完成 $doneCount/${_dayItems.length}',
                  style: TextStyle(
                    fontSize: 11,
                    color: AppColors.textTertiary,
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _onRefresh,
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _dayItems.isEmpty
                    ? ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        children: const [
                          SizedBox(height: 36),
                          EmptyState(
                            title: '这天没有作业',
                            hint: '有作业的日子日历上会有小圆点',
                            icon: Icons.event_available_outlined,
                          ),
                        ],
                      )
                    // key 挂日期：换一天才重播入场。
                    // 在这一天里补个勾只改 _dayItems，key 不变，不会整屏闪一次。
                    : EntranceGroup(
                        key: ValueKey(dateKey(_selected)),
                        child: ListView.separated(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                          itemCount: _dayItems.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 10),
                          itemBuilder: (context, i) => Entrance(
                            index: i,
                            child: HomeworkCard(
                              key: ValueKey(_dayItems[i].id),
                              homework: _dayItems[i],
                              onTap: () => _openDetail(_dayItems[i]),
                            ),
                          ),
                        ),
                      ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final sideBySide = widget.device == DeviceType.expanded ||
        (size.width > size.height && size.width >= 600);
    if (sideBySide) {
      return SafeArea(
        top: widget.device == DeviceType.expanded,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: widget.device == DeviceType.expanded ? 420 : 340,
              child: SingleChildScrollView(child: _calendarCard()),
            ),
            const VerticalDivider(width: 1),
            Expanded(child: _dayList()),
          ],
        ),
      );
    }

    return SafeArea(
      top: false,
      child: Column(
        children: [
          _calendarCard(),
          Expanded(child: _dayList()),
        ],
      ),
    );
  }
}
