import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homework_app/data/cloud/push_service.dart';

void main() {
  group('PushHomeworkTarget.fromRemoteMessage', () {
    test('正常解析新作业推送负载（含连发合并计数）', () {
      final msg = RemoteMessage(
        notification: const RemoteNotification(
          title: '新作业 · 数学、英语（共 2 条）',
          body: '最新 英语：背诵 Unit 3',
        ),
        data: const {
          'type': 'homework_new',
          'homework_id': 'hw-eng-2',
          'child_id': 'child-1',
          'date': '2026-12-05',
          'subject': '英语',
          'merged_count': '2',
        },
      );

      final target = PushHomeworkTarget.fromRemoteMessage(msg);
      expect(target, isNotNull);
      expect(target!.homeworkId, 'hw-eng-2');
      expect(target.childId, 'child-1');
      expect(target.date, '2026-12-05');
      expect(target.subject, '英语');
      expect(target.mergedCount, 2);
      expect(target.title, '新作业 · 数学、英语（共 2 条）');
      expect(target.body, '最新 英语：背诵 Unit 3');
    });

    test('缺少 homework_id 或非作业类型时忽略', () {
      expect(
        PushHomeworkTarget.fromRemoteMessage(
          RemoteMessage(data: const {'type': 'homework_new'}),
        ),
        isNull,
      );
      expect(
        PushHomeworkTarget.fromRemoteMessage(
          RemoteMessage(
            data: const {'type': 'other_event', 'homework_id': 'hw-1'},
          ),
        ),
        isNull,
      );
    });
  });
}
