import 'dart:convert';
import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../models/models.dart';
import 'local_db.dart';

/// 数据访问层。上层的页面只跟这里打交道，
/// 将来把本地库换成云端只改这一层，界面不动。
class Repository {
  Repository._();
  static final Repository instance = Repository._();

  // ---------------- 家庭与全局状态 ----------------

  Future<String?> readMeta(String key) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query('meta', where: 'key = ?', whereArgs: [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String;
  }

  /// 一次把全部元数据读出来，避免冷启动时串行跑 6 趟单键 SELECT。
  Future<Map<String, String>> readAllMeta() async {
    final db = await LocalDb.instance.db;
    final rows = await db.query('meta');
    return {
      for (final r in rows) r['key'] as String: r['value'] as String,
    };
  }

  Future<void> writeMeta(String key, String value) async {
    final db = await LocalDb.instance.db;
    await db.insert(
      'meta',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteMeta(String key) async {
    final db = await LocalDb.instance.db;
    await db.delete('meta', where: 'key = ?', whereArgs: [key]);
  }

  /// 清空本机全部业务数据与身份信息（保留 schema_epoch 和外观偏好）。
  /// 用于「清空本机数据」以及切换到另一个家庭时杜绝跨家庭数据残留。
  Future<void> clearAllLocalData() async {
    final db = await LocalDb.instance.db;
    await db.transaction((txn) async {
      await txn.delete('homework');
      await txn.delete('children');
      await txn.delete('homework_sessions');
      await txn.delete('deleted_children');
      await txn.delete(
        'meta',
        where: "key NOT IN ('schema_epoch', 'theme_mode')",
      );
    });
  }

  Future<Family?> loadFamily() async {
    final raw = await readMeta('family');
    if (raw == null) return null;
    return Family.fromMap(jsonDecode(raw) as Map<String, Object?>);
  }

  Future<void> saveFamily(Family family) async {
    await writeMeta('family', jsonEncode(family.toMap()));
  }

  // ---------------- 孩子 ----------------

  Future<List<Child>> children({String? familyId}) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query(
      'children',
      where: familyId == null ? null : 'family_id = ?',
      whereArgs: familyId == null ? null : [familyId],
      orderBy: 'created_at ASC',
    );
    return rows.map(Child.fromMap).toList();
  }

  Future<void> upsertChild(Child child) async {
    final db = await LocalDb.instance.db;
    await db.insert(
      'children',
      child.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 删孩子：本地物理删（这台设备上不该再看见），同时留一条墓碑。
  ///
  /// 墓碑是给云端看的：`is_deleted = true` 必须推上去，否则
  /// - 家长换设备用家庭码接入时，这个孩子会被 [SyncService.pullChildren] 拉回来「复活」
  /// - 孩子那台设备仍然能凭姓名登进来，继续看到他名下的作业
  ///
  /// 本地连作业和计时段一起删，是因为这台设备已经不需要它们了；
  /// 云端那两份交给墓碑同步时级联软删。
  Future<void> deleteChild(String id) async {
    final db = await LocalDb.instance.db;
    await db.transaction((txn) async {
      // 先取 family_id：删完 children 行就查不到了
      final rows = await txn.query(
        'children',
        columns: ['family_id'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      final familyId =
          rows.isEmpty ? '' : ((rows.first['family_id'] as String?) ?? '');

      await txn.insert(
        'deleted_children',
        {
          'id': id,
          'family_id': familyId,
          'created_at': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.delete('children', where: 'id = ?', whereArgs: [id]);
      await txn.delete('homework', where: 'child_id = ?', whereArgs: [id]);
      await txn.delete(
        'homework_sessions',
        where: 'child_id = ?',
        whereArgs: [id],
      );
    });
  }

  /// 只清本机缓存，**不写墓碑**。
  ///
  /// 用于「云端已经标记删除，本机还留着」的场景：这时不需要再通知云端，
  /// 写墓碑反而会在同步时重复一次无意义的 UPDATE。
  Future<void> removeLocalChild(String id) async {
    final db = await LocalDb.instance.db;
    await db.transaction((txn) async {
      await txn.delete('children', where: 'id = ?', whereArgs: [id]);
      await txn.delete('homework', where: 'child_id = ?', whereArgs: [id]);
      await txn.delete(
        'homework_sessions',
        where: 'child_id = ?',
        whereArgs: [id],
      );
    });
  }

  /// 还没通知云端的删除。同步成功后由 [clearChildDeletion] 清掉。
  Future<List<({String id, String familyId})>> pendingChildDeletions() async {
    final db = await LocalDb.instance.db;
    final rows = await db.query('deleted_children', orderBy: 'created_at ASC');
    return [
      for (final r in rows)
        (
          id: r['id'] as String,
          familyId: (r['family_id'] as String?) ?? '',
        ),
    ];
  }

  Future<void> clearChildDeletion(String id) async {
    final db = await LocalDb.instance.db;
    await db.delete('deleted_children', where: 'id = ?', whereArgs: [id]);
  }

  /// 孩子端凭姓名登录。同名时返回多条，由界面要求补家庭码消歧。
  Future<List<Child>> findChildrenByName(String name) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query(
      'children',
      where: 'name = ?',
      whereArgs: [name.trim()],
    );
    return rows.map(Child.fromMap).toList();
  }

  Future<bool> childNameExists(
    String name, {
    String? exceptId,
    String? familyId,
  }) async {
    final db = await LocalDb.instance.db;
    final clauses = <String>['name = ?'];
    final args = <Object?>[name.trim()];
    if (exceptId != null) {
      clauses.add('id != ?');
      args.add(exceptId);
    }
    if (familyId != null) {
      clauses.add('family_id = ?');
      args.add(familyId);
    }
    final rows = await db.query(
      'children',
      where: clauses.join(' AND '),
      whereArgs: args,
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  // ---------------- 作业 ----------------

  Future<List<Homework>> homeworkByDate(String childId, String date) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query(
      'homework',
      where: 'child_id = ? AND date = ? AND is_deleted = 0',
      whereArgs: [childId, date],
      orderBy: 'created_at ASC',
    );
    return rows.map(Homework.fromMap).toList();
  }

  Future<List<Homework>> homeworkByRange(
    String childId,
    String from,
    String to,
  ) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query(
      'homework',
      where:
          'child_id = ? AND date >= ? AND date <= ? AND is_deleted = 0',
      whereArgs: [childId, from, to],
      orderBy: 'date DESC, created_at ASC',
    );
    return rows.map(Homework.fromMap).toList();
  }

  Future<List<Homework>> homeworkAll(String childId) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query(
      'homework',
      where: 'child_id = ? AND is_deleted = 0',
      whereArgs: [childId],
      orderBy: 'date DESC, created_at ASC',
    );
    return rows.map(Homework.fromMap).toList();
  }

  Future<void> upsertHomework(Homework hw) async {
    final db = await LocalDb.instance.db;
    await db.insert(
      'homework',
      hw.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> softDeleteHomework(String id) async {
    final db = await LocalDb.instance.db;
    await db.update(
      'homework',
      {
        'is_deleted': 1,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
        'pending_sync': 1,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 只更新完成状态相关的两个字段。
  /// 这是并发安全的要点：家长端写内容、孩子端写完成状态，两端字段不重叠，
  /// 因此永远不要用整条记录覆盖去改 isDone。
  Future<void> setDone(String id, bool done) async {
    final db = await LocalDb.instance.db;
    await db.update(
      'homework',
      {
        'is_done': done ? 1 : 0,
        'done_at': done ? DateTime.now().millisecondsSinceEpoch : null,
        'pending_sync': 1,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 日历打点：某孩子某个月里哪些日期有作业。
  Future<Set<String>> datesWithHomework(
    String childId,
    int year,
    int month,
  ) async {
    final db = await LocalDb.instance.db;
    final from = '$year-${month.toString().padLeft(2, '0')}-01';
    final to = '$year-${month.toString().padLeft(2, '0')}-31';
    final rows = await db.query(
      'homework',
      columns: ['date'],
      where:
          'child_id = ? AND date >= ? AND date <= ? AND is_deleted = 0',
      whereArgs: [childId, from, to],
      groupBy: 'date',
    );
    return rows.map((e) => e['date'] as String).toSet();
  }

  Future<int> pendingSyncCount({
    String? childId,
    bool includeChildDeletions = true,
  }) async {
    final db = await LocalDb.instance.db;
    final hwRows = await db.rawQuery(
      childId == null
          ? 'SELECT COUNT(*) AS c FROM homework WHERE pending_sync = 1'
          : 'SELECT COUNT(*) AS c FROM homework WHERE pending_sync = 1 AND child_id = ?',
      childId == null ? null : [childId],
    );
    final sesRows = await db.rawQuery(
      childId == null
          ? 'SELECT COUNT(*) AS c FROM homework_sessions WHERE pending_sync = 1'
          : 'SELECT COUNT(*) AS c FROM homework_sessions WHERE pending_sync = 1 AND child_id = ?',
      childId == null ? null : [childId],
    );
    var total = ((hwRows.first['c'] as num?)?.toInt() ?? 0) +
        ((sesRows.first['c'] as num?)?.toInt() ?? 0);
    if (includeChildDeletions) {
      final delRows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM deleted_children',
      );
      total += (delRows.first['c'] as num?)?.toInt() ?? 0;
    }
    return total;
  }

  // ---------------- 云端同步支持 ----------------

  Future<Homework?> homeworkById(String id) async {
    final db = await LocalDb.instance.db;
    final rows =
        await db.query('homework', where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return null;
    return Homework.fromMap(rows.first);
  }

  /// 待上传的行。家长端上传正文，孩子端只上传完成状态（仅限当前孩子，防止共享平板跨号串数据）。
  Future<List<Homework>> pendingHomework({String? childId}) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query(
      'homework',
      where: childId == null ? 'pending_sync = 1' : 'pending_sync = 1 AND child_id = ?',
      whereArgs: childId == null ? null : [childId],
    );
    return rows.map(Homework.fromMap).toList();
  }

  /// 上传成功后清标记，同时把云端返回的图片 key / 附件落库。
  ///
  /// 带乐观版本守卫：上传大图/视频耗时长，期间若本地又有新编辑或新打勾，
  /// 条件不匹配就不清 `pending_sync`，避免吞掉较新的本地改动。
  Future<void> markSynced(
    String id, {
    List<String>? imageKeys,
    List<Attachment>? attachments,
    int? expectedUpdatedAt,
    bool? expectedIsDone,
    int? expectedDoneAt,
  }) async {
    final db = await LocalDb.instance.db;
    final clauses = <String>['id = ?'];
    final args = <Object?>[id];
    if (expectedUpdatedAt != null) {
      clauses.add('updated_at = ?');
      args.add(expectedUpdatedAt);
    }
    if (expectedIsDone != null) {
      clauses.add('is_done = ?');
      args.add(expectedIsDone ? 1 : 0);
      if (expectedDoneAt == null) {
        clauses.add('done_at IS NULL');
      } else {
        clauses.add('done_at = ?');
        args.add(expectedDoneAt);
      }
    }
    await db.update(
      'homework',
      {
        'pending_sync': 0,
        if (imageKeys != null) 'image_keys': imageKeys.join('\u0001'),
        // 附件上传后会拿到云端 key，必须写回本地：
        // 不写回的话下一轮同步会认为它还没传，把同一个文件再传一遍。
        if (attachments != null)
          'attachments': Attachment.encodeList(attachments),
      },
      where: clauses.join(' AND '),
      whereArgs: args,
    );
  }

  /// 把云端一条作业合并进本地。
  ///
  /// 合并规则：
  /// - 家长端本地有未上传改动 → 正文以本地为准，只吸收云端完成状态
  /// - 孩子端本地有未上传改动 → 正文/图片/附件以云端为准，**保留本地打勾状态与 pending_sync = 1**
  /// - 本地没有待上传改动 → 云端为准，逐槽位保留本机仍可读的图片原文件
  Future<void> mergeFromCloud(Homework cloud, {bool isParent = true}) =>
      mergeHomeworkBatch([cloud], isParent: isParent);

  /// 批量合并云端作业：一次预读本地旧行 + 异步探测本地原图存在性 + 单事务落盘，
  /// 避免 500 条作业逐条 auto-commit 造成主线程卡顿与磁盘放大。
  Future<void> mergeHomeworkBatch(
    List<Homework> list, {
    required bool isParent,
  }) async {
    if (list.isEmpty) return;
    final db = await LocalDb.instance.db;

    final localById = <String, Homework>{};
    const chunkSize = 200;
    for (var i = 0; i < list.length; i += chunkSize) {
      final chunk = list.skip(i).take(chunkSize).toList();
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.query(
        'homework',
        where: 'id IN ($placeholders)',
        whereArgs: [for (final h in chunk) h.id],
      );
      for (final r in rows) {
        final h = Homework.fromMap(r);
        localById[h.id] = h;
      }
    }

    // 在事务外异步检查本地原图文件是否存在（只对有本地原图的行做），避免阻塞 UI 线程与锁事务
    final resolvedImages = <String, List<ImageSlot>>{};
    for (final cloud in list) {
      final local = localById[cloud.id];
      if (local == null) continue;
      if (local.pendingSync && isParent) continue;
      if (local.images.isEmpty) continue;
      final slots = mergeCloudSlots(local.images, cloud.imageKeys);
      final checked = <ImageSlot>[];
      for (final s in slots) {
        final keep = s.local.isNotEmpty && await _readableFile(s.local);
        checked.add(ImageSlot(keep ? s.local : '', s.key));
      }
      resolvedImages[cloud.id] = dropEmptyTailSlots(checked);
    }

    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final cloud in list) {
        final local = localById[cloud.id];
        if (local == null) {
          batch.insert(
            'homework',
            cloud.toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          continue;
        }
        if (local.pendingSync) {
          if (isParent) {
            batch.update(
              'homework',
              {
                'is_done': cloud.isDone ? 1 : 0,
                'done_at': cloud.doneAt,
              },
              where: 'id = ?',
              whereArgs: [cloud.id],
            );
          } else {
            // 孩子端离线打勾未传上去：正文随云端更新，但保留孩子本地完成态与 pending_sync=1
            final slots = resolvedImages[cloud.id];
            final merged = cloud.copyWith(
              images: slots == null
                  ? const <String>[]
                  : [for (final s in slots) s.local],
              imageKeys: slots == null
                  ? cloud.imageKeys
                  : [for (final s in slots) s.key],
              isDone: local.isDone,
              doneAt: local.doneAt,
              clearDoneAt: local.doneAt == null,
              pendingSync: true,
            );
            batch.insert(
              'homework',
              merged.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          continue;
        }

        final slots = resolvedImages[cloud.id];
        final merged = slots == null
            ? cloud
            : cloud.copyWith(
                images: [for (final s in slots) s.local],
                imageKeys: [for (final s in slots) s.key],
              );
        batch.insert(
          'homework',
          merged.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// 本地路径现在还读得到吗（异步，避免同步 IO 阻塞 UI 帧）。
  Future<bool> _readableFile(String path) async {
    if (path.isEmpty) return false;
    try {
      return await File(path).exists();
    } catch (_) {
      return false;
    }
  }

  Future<void> clearAllHomeworkPending() async {
    final db = await LocalDb.instance.db;
    await db.update('homework', {'pending_sync': 0});
  }

  // ---------------- 作业计时 ----------------

  /// 写一段计时（含暂停中途的多次落库，同一个 id 覆盖）。
  Future<void> upsertSession(HomeworkSession s) async {
    final db = await LocalDb.instance.db;
    await db.insert(
      'homework_sessions',
      s.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<HomeworkSession>> pendingSessions({String? childId}) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query(
      'homework_sessions',
      where: childId == null
          ? 'pending_sync = 1'
          : 'pending_sync = 1 AND child_id = ?',
      whereArgs: childId == null ? null : [childId],
    );
    return rows.map(HomeworkSession.fromMap).toList();
  }

  Future<void> markSessionSynced(String id, {int? expectedUpdatedAt}) async {
    final db = await LocalDb.instance.db;
    await db.update(
      'homework_sessions',
      {'pending_sync': 0},
      where: expectedUpdatedAt == null ? 'id = ?' : 'id = ? AND updated_at = ?',
      whereArgs: expectedUpdatedAt == null ? [id] : [id, expectedUpdatedAt],
    );
  }

  /// 云端拉下来的段落库。
  /// 本地还有没上传的改动时以本地为准——同一段计时本地才是最准的。
  Future<void> mergeSessionFromCloud(HomeworkSession s) =>
      mergeSessionBatch([s]);

  Future<void> mergeSessionBatch(List<HomeworkSession> list) async {
    if (list.isEmpty) return;
    final db = await LocalDb.instance.db;

    final pendingIds = <String>{};
    const chunkSize = 200;
    for (var i = 0; i < list.length; i += chunkSize) {
      final chunk = list.skip(i).take(chunkSize).toList();
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.query(
        'homework_sessions',
        columns: ['id'],
        where: 'pending_sync = 1 AND id IN ($placeholders)',
        whereArgs: [for (final s in chunk) s.id],
      );
      for (final r in rows) {
        pendingIds.add(r['id'] as String);
      }
    }

    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final s in list) {
        if (pendingIds.contains(s.id)) continue;
        batch.insert(
          'homework_sessions',
          s.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// 某天某一科的时长合计（秒）。键是学科名。
  ///
  /// 只返回**有记录**的学科：没有记录就不该出现在界面上，
  /// 写「0 分钟」容易被家长读成「这科没学」。
  Future<Map<String, int>> subjectSecondsOnDate(
    String childId,
    String date,
  ) async {
    final db = await LocalDb.instance.db;
    final rows = await db.rawQuery(
      'SELECT subject, SUM(seconds) AS s FROM homework_sessions '
      'WHERE child_id = ? AND date = ? GROUP BY subject',
      [childId, date],
    );
    return _sumMap(rows, 'subject');
  }

  /// 区间内按学科汇总。
  Future<Map<String, int>> subjectSecondsInRange(
    String childId,
    String from,
    String to,
  ) async {
    final db = await LocalDb.instance.db;
    final rows = await db.rawQuery(
      'SELECT subject, SUM(seconds) AS s FROM homework_sessions '
      'WHERE child_id = ? AND date >= ? AND date <= ? GROUP BY subject',
      [childId, from, to],
    );
    return _sumMap(rows, 'subject');
  }

  /// 区间内按天汇总，返回 yyyy-MM-dd → 秒。
  Future<Map<String, int>> daySecondsInRange(
    String childId,
    String from,
    String to,
  ) async {
    final db = await LocalDb.instance.db;
    final rows = await db.rawQuery(
      'SELECT date, SUM(seconds) AS s FROM homework_sessions '
      'WHERE child_id = ? AND date >= ? AND date <= ? GROUP BY date',
      [childId, from, to],
    );
    return _sumMap(rows, 'date');
  }

  /// 某一天的全部计时段，按开始时间正序。
  Future<List<HomeworkSession>> sessionsOfDate(
    String childId,
    String date,
  ) async {
    final db = await LocalDb.instance.db;
    final rows = await db.query(
      'homework_sessions',
      where: 'child_id = ? AND date = ?',
      whereArgs: [childId, date],
      orderBy: 'start_at ASC',
    );
    return rows.map(HomeworkSession.fromMap).toList();
  }

  /// 按天汇总里「有记录的学科数」：同一天多段要算一科。
  Future<Map<String, Set<String>>> subjectsPerDayInRange(
    String childId,
    String from,
    String to,
  ) async {
    final db = await LocalDb.instance.db;
    final rows = await db.rawQuery(
      'SELECT DISTINCT date, subject FROM homework_sessions '
      'WHERE child_id = ? AND date >= ? AND date <= ?',
      [childId, from, to],
    );
    final out = <String, Set<String>>{};
    for (final r in rows) {
      out.putIfAbsent(r['date'] as String, () => <String>{}).add(
            r['subject'] as String,
          );
    }
    return out;
  }

  Map<String, int> _sumMap(List<Map<String, Object?>> rows, String key) {
    final out = <String, int>{};
    for (final r in rows) {
      final s = (r['s'] as num?)?.toInt() ?? 0;
      if (s <= 0) continue;
      out[r[key] as String] = s;
    }
    return out;
  }
}
