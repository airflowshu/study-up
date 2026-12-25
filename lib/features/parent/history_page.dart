import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/breakpoints.dart';
import '../../core/theme.dart';
import '../../core/utils.dart';
import '../../data/repository.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../../widgets/homework_card.dart';
import '../shared/homework_detail_page.dart';
import 'homework_edit_page.dart';

class _HistoryDateHeader {
  const _HistoryDateHeader(this.date, this.doneCount, this.totalCount);
  final String date;
  final int doneCount;
  final int totalCount;
}

/// 家长端历史：按日期倒序看所有布置过的作业。
/// 平板横屏下左侧是日期索引，右侧是当日各科。
class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, required this.device});

  final DeviceType device;

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  final _repo = Repository.instance;
  List<Homework> _all = [];
  bool _loading = true;
  String _subjectFilter = '全部';
  String? _selectedDate;

  // 缓存派生结果，避免每次 build() 重复筛选、分组、排序与整表实例化
  List<String> _subjects = const ['全部'];
  Map<String, List<Homework>> _grouped = const {};
  List<String> _dates = const [];
  List<Object> _flatEntries = const [];

  int _lastStamp = -1;
  String? _lastChildId;
  int _loadSeq = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final state = AppStateScope.of(context);
    final stamp = state.syncStamp;
    final childId = state.activeChild?.id;
    if (stamp != _lastStamp || childId != _lastChildId) {
      final childChanged = _lastChildId != null && childId != _lastChildId;
      _lastStamp = stamp;
      _lastChildId = childId;
      if (childChanged) {
        _selectedDate = null;
        _subjectFilter = '全部';
        _loading = true;
      }
      unawaited(_load());
    }
  }

  void _rebuildDerived() {
    final subjectSet = <String>{};
    for (final hw in _all) {
      subjectSet.add(hw.subject);
    }
    final sortedSubjects = subjectSet.toList()..sort();
    _subjects = ['全部', ...sortedSubjects];
    // 删掉当前筛选学科的最后一条作业后自动回到「全部」，避免停在空筛选卡出白屏
    if (!_subjects.contains(_subjectFilter)) {
      _subjectFilter = '全部';
    }

    final filtered = _subjectFilter == '全部'
        ? _all
        : _all.where((e) => e.subject == _subjectFilter).toList();
    final map = <String, List<Homework>>{};
    for (final hw in filtered) {
      map.putIfAbsent(hw.date, () => []).add(hw);
    }
    final dates = map.keys.toList()..sort((a, b) => b.compareTo(a));
    _dates = dates;
    _grouped = {for (final k in dates) k: map[k]!};

    final flat = <Object>[];
    for (final d in dates) {
      final list = _grouped[d]!;
      final done = list.where((e) => e.isDone).length;
      flat.add(_HistoryDateHeader(d, done, list.length));
      flat.addAll(list);
    }
    _flatEntries = flat;
    if (_selectedDate == null || !_grouped.containsKey(_selectedDate)) {
      _selectedDate = dates.isEmpty ? null : dates.first;
    }
  }

  Future<void> _load() async {
    if (!mounted) return;
    final seq = ++_loadSeq;
    final child = AppStateScope.read(context).activeChild;
    if (child == null) {
      setState(() {
        _all = [];
        _rebuildDerived();
        _loading = false;
      });
      return;
    }
    final rows = await _repo.homeworkAll(child.id);
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _all = rows;
      _rebuildDerived();
      _loading = false;
    });
  }

  Future<void> _onRefresh() async {
    await AppStateScope.read(context).syncNow();
    if (!mounted) return;
    await _load();
  }

  Future<void> _openEdit(Homework hw) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => HomeworkEditPage(
          childId: hw.childId,
          date: parseDateKey(hw.date),
          existing: hw,
        ),
      ),
    );
    if (!mounted) return;
    await _load();
  }

  Future<void> _openDetail(Homework hw) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => HomeworkDetailPage(
          homework: hw,
          onEdit: (current) async {
            await _openEdit(current);
            return _repo.homeworkById(current.id);
          },
        ),
      ),
    );
    if (!mounted) return;
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_all.isEmpty) {
      return RefreshIndicator(
        onRefresh: _onRefresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.only(top: 60),
          children: const [
            EmptyState(
              title: '还没有历史记录',
              hint: '布置过的作业会按日期存在这里',
              icon: Icons.history_rounded,
            ),
          ],
        ),
      );
    }

    final filterBar = _buildFilterBar();

    if (widget.device == DeviceType.expanded) {
      final activeDate =
          _selectedDate != null && _grouped.containsKey(_selectedDate)
              ? _selectedDate!
              : (_dates.isEmpty ? null : _dates.first);
      final dayItems =
          activeDate == null ? const <Homework>[] : _grouped[activeDate]!;

      return SafeArea(
        child: Column(
          children: [
            filterBar,
            Expanded(
              child: Row(
                children: [
                  SizedBox(
                    width: 240,
                    child: ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: _dates.length,
                      itemBuilder: (context, i) {
                        final d = _dates[i];
                        final selected = d == activeDate;
                        return InkWell(
                          onTap: () => setState(() => _selectedDate = d),
                          child: Container(
                            margin: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 3),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 10),
                            decoration: BoxDecoration(
                              color: selected
                                  ? AppColors.seed.withValues(alpha: 0.1)
                                  : Colors.transparent,
                              borderRadius:
                                  BorderRadius.circular(AppRadius.sm),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        relativeDate(d),
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: selected
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                          color: selected
                                              ? AppColors.seed
                                              : AppColors.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        '${_grouped[d]!.length} 科',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: AppColors.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (selected)
                                  Icon(Icons.chevron_right,
                                      size: 16, color: AppColors.seed),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  const VerticalDivider(width: 1),
                  Expanded(
                    child: RefreshIndicator(
                      onRefresh: _onRefresh,
                      child: ListView.separated(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.all(16),
                        itemCount: dayItems.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 10),
                        itemBuilder: (context, i) {
                          final hw = dayItems[i];
                          return HomeworkCard(
                            key: ValueKey(hw.id),
                            homework: hw,
                            onTap: () => _openDetail(hw),
                            onEdit: () => _openEdit(hw),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    // 手机竖屏：扁平化 ListView.builder 懒加载日期分组标题 + 卡片，支持长学期流畅滚动
    return SafeArea(
      top: false,
      child: Column(
        children: [
          filterBar,
          Expanded(
            child: RefreshIndicator(
              onRefresh: _onRefresh,
              child: ListView.builder(
                key: const PageStorageKey('history_list'),
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                itemCount: _flatEntries.length,
                itemBuilder: (context, i) {
                  final item = _flatEntries[i];
                  if (item is _HistoryDateHeader) {
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(4, 14, 4, 8),
                      child: Row(
                        children: [
                          Text(
                            relativeDate(item.date),
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '已完成 ${item.doneCount}/${item.totalCount}',
                            style: TextStyle(
                              fontSize: 11,
                              color: AppColors.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    );
                  }
                  final hw = item as Homework;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: HomeworkCard(
                      key: ValueKey(hw.id),
                      homework: hw,
                      onTap: () => _openDetail(hw),
                      onEdit: () => _openEdit(hw),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilterBar() {
    return Container(
      height: 46,
      color: AppColors.pageBg,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        children: [
          for (final s in _subjects)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GestureDetector(
                onTap: () => setState(() {
                  _subjectFilter = s;
                  _rebuildDerived();
                }),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: _subjectFilter == s
                        ? AppColors.seed.withValues(alpha: 0.12)
                        : AppColors.surface2,
                    borderRadius: BorderRadius.circular(AppRadius.full),
                    border: Border.all(
                      color: _subjectFilter == s
                          ? AppColors.seed.withValues(alpha: 0.4)
                          : AppColors.border,
                    ),
                  ),
                  child: Text(
                    s,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: _subjectFilter == s
                          ? FontWeight.w600
                          : FontWeight.w400,
                      color: _subjectFilter == s
                          ? AppColors.seed
                          : AppColors.textSecondary,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
