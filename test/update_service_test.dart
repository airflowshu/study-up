import 'package:flutter_test/flutter_test.dart';
import 'package:homework_app/data/cloud/update_service.dart';

void main() {
  group('AppRelease.fromRow', () {
    test('展开 {version} / {version_code} 占位符并保留 sha256', () {
      const digest =
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      final rel = AppRelease.fromRow(const {
        'version_name': '1.2.6',
        'version_code': 18,
        'download_url':
            'https://study-up.example.com/apk/homework-{version}-{version_code}.apk',
        'changelog': '修复若干问题',
        'force_update': true,
        'sha256': digest,
      });

      expect(rel.versionName, '1.2.6');
      expect(rel.versionCode, 18);
      expect(
        rel.downloadUrl,
        'https://study-up.example.com/apk/homework-1.2.6-18.apk',
      );
      expect(rel.isDownloadPage, isFalse);
      expect(rel.forceUpdate, isTrue);
      expect(rel.sha256, digest);
    });

    test('识别网盘/分享页与直链 APK', () {
      final page = AppRelease.fromRow(const {
        'version_name': '1.2.6',
        'version_code': 18,
        'download_url': 'https://nas.example.com/s/abcdef?foo=1',
      });
      expect(page.isDownloadPage, isTrue);

      final direct = AppRelease.fromRow(const {
        'version_name': '1.2.6',
        'version_code': 18,
        'download_url': 'https://nas.example.com/homework-1.2.6.apk?cb=123',
      });
      expect(direct.isDownloadPage, isFalse);
    });
  });

  group('parseContentRange', () {
    test('正常解析单段 bytes Content-Range', () {
      final r = parseContentRange('bytes 1024-2047/4096');
      expect(r, isNotNull);
      expect(r!.start, 1024);
      expect(r.end, 2047);
      expect(r.total, 4096);
    });

    test('拒绝未知总长、倒序区间或非法格式', () {
      expect(parseContentRange(null), isNull);
      expect(parseContentRange(''), isNull);
      expect(parseContentRange('bytes 0-100/*'), isNull);
      expect(parseContentRange('bytes 200-100/500'), isNull);
      expect(parseContentRange('bytes 0-500/500'), isNull);
      expect(parseContentRange('items 0-10/20'), isNull);
    });
  });

  group('UpdateDownloadState', () {
    test('按已下载与总字节数计算进度并钳位在 [0, 1]', () {
      const unknown = UpdateDownloadState(
        phase: UpdateDownloadPhase.downloading,
        receivedBytes: 1024,
        totalBytes: 0,
      );
      expect(unknown.progress, isNull);
      expect(unknown.isBusy, isTrue);

      const half = UpdateDownloadState(
        phase: UpdateDownloadPhase.downloading,
        receivedBytes: 500,
        totalBytes: 1000,
      );
      expect(half.progress, closeTo(0.5, 0.001));

      const over = UpdateDownloadState(
        phase: UpdateDownloadPhase.ready,
        receivedBytes: 1200,
        totalBytes: 1000,
      );
      expect(over.progress, 1.0);
      expect(over.isBusy, isFalse);
    });
  });
}
