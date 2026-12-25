import 'package:flutter_test/flutter_test.dart';
import 'package:homework_app/core/utils.dart';
import 'package:homework_app/models/models.dart';

void main() {
  group('Homework 定时二次提醒字段与格式化', () {
    test('toMap / fromMap / copyWith 完整保留与清除 remindAt / remindSentAt', () {
      final remindMs = DateTime(2026, 12, 6, 19, 30, 0).millisecondsSinceEpoch;
      final sentMs = DateTime(2026, 12, 6, 19, 30, 5).millisecondsSinceEpoch;

      final hw = Homework(
        id: 'hw-1',
        childId: 'child-1',
        familyId: 'fam-1',
        date: '2026-12-06',
        subject: '英语',
        content: '朗读课文',
        images: const [],
        remindAt: remindMs,
        remindSentAt: sentMs,
        isDone: false,
        createdAt: remindMs - 3600000,
        updatedAt: remindMs - 3600000,
      );

      final roundTrip = Homework.fromMap(hw.toMap());
      expect(roundTrip.remindAt, remindMs);
      expect(roundTrip.remindSentAt, sentMs);

      final cleared = roundTrip.copyWith(
        clearRemindAt: true,
        clearRemindSentAt: true,
      );
      expect(cleared.remindAt, isNull);
      expect(cleared.remindSentAt, isNull);

      final rescheduled = roundTrip.copyWith(
        date: '2026-12-07',
        remindAt: remindMs + 1800000,
        clearRemindSentAt: true,
      );
      expect(rescheduled.date, '2026-12-07');
      expect(rescheduled.remindAt, remindMs + 1800000);
      expect(rescheduled.remindSentAt, isNull);
    });

    test('formatDateTimeSeconds 输出精确的 yyyy-MM-dd HH:mm:00', () {
      final dt = DateTime(2026, 12, 6, 8, 5, 0);
      expect(
        formatDateTimeSeconds(dt.millisecondsSinceEpoch),
        '2026-12-06 08:05:00',
      );
    });
  });
}
