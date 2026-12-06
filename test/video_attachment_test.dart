import 'package:flutter_test/flutter_test.dart';
import 'package:homework_app/models/models.dart';

void main() {
  group('Attachment 视频支持与兼容性', () {
    test('通过 MIME 或扩展名识别视频并正确序列化 duration', () {
      const vid = Attachment(
        kind: 'file',
        id: 'vid1',
        key: 'f/fam/homework/hw1/att-vid1.mp4',
        localPath: '/tmp/demo.mp4',
        name: '英语跟读示范.mp4',
        size: 12 * 1024 * 1024,
        mime: 'video/mp4',
        duration: 85,
      );

      expect(vid.isFile, isTrue);
      expect(vid.isVideo, isTrue);

      final cloud = vid.toCloudMap();
      expect(cloud['kind'], 'file');
      expect(cloud['mime'], 'video/mp4');
      expect(cloud['duration'], 85);
      expect(cloud.containsKey('localPath'), isFalse);

      final parsed = Attachment.fromMap(cloud);
      expect(parsed.isVideo, isTrue);
      expect(parsed.duration, 85);
      expect(parsed.key, vid.key);
    });

    test('老数据缺 mime/duration 时靠扩展名识别且文档不被误判', () {
      final mov = Attachment.fromMap(const {
        'kind': 'file',
        'id': 'v2',
        'key': 'f/fam/homework/hw1/att-v2.mov',
        'name': '讲解.MOV',
      });
      expect(mov.isVideo, isTrue);
      expect(mov.duration, 0);
      expect(mov.toCloudMap().containsKey('duration'), isFalse);

      final pdf = Attachment.fromMap(const {
        'kind': 'file',
        'id': 'd1',
        'name': '试卷.pdf',
        'mime': 'application/pdf',
      });
      expect(pdf.isVideo, isFalse);

      final link = Attachment.fromMap(const {
        'kind': 'link',
        'id': 'l1',
        'url': 'https://example.com/a.mp4',
      });
      expect(link.isVideo, isFalse);
    });
  });
}
