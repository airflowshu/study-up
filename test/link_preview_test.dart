import 'package:flutter_test/flutter_test.dart';
import 'package:homework_app/data/link_preview.dart';

void main() {
  group('parseLinkPreviewHtml & SPA 判定', () {
    test('解析 OG 与相对封面地址', () {
      final uri = Uri.parse('https://example.com/articles/1');
      const html = '''
      <html><head>
        <meta property="og:title" content="英语课 &amp; 阅读">
        <meta property="og:description" content="每天&#32;15&#x20;分钟">
        <meta property="og:site_name" content="示例课堂">
        <meta property="og:image" content="/covers/book.jpg">
      </head><body></body></html>
      ''';

      final preview = parseLinkPreviewHtml(html, uri);
      expect(preview.title, '英语课 & 阅读');
      expect(preview.desc, '每天 15 分钟');
      expect(preview.site, '示例课堂');
      expect(preview.image, 'https://example.com/covers/book.jpg');
      expect(looksLikeIncompleteSpa(preview, html), isFalse);
    });

    test('识别类似 plus.readingpro.cn 的 Vue SPA 壳页需要 WebView 渲染兜底', () {
      final uri = Uri.parse(
        'https://plus.readingpro.cn/weixin/reading/downLoadUnifyTwo?coursePackLessonId=28211',
      );
      const html = '''
      <!DOCTYPE html><html><head><title>新东方分级阅读</title></head>
      <body><div id=app></div><script src=/weixin/js/app.123.js></script></body></html>
      ''';

      final staticPreview = parseLinkPreviewHtml(html, uri);
      expect(staticPreview.title, '新东方分级阅读');
      expect(staticPreview.desc, isEmpty);
      expect(staticPreview.image, isEmpty);
      expect(looksLikeIncompleteSpa(staticPreview, html), isTrue);

      const rendered = LinkPreview(
        title: "《Peter's Hungry!(1)》",
        desc: '【新东方分级阅读】3000+原版有声英文读物',
        site: '新东方分级阅读',
        image: 'https://oss.example.com/cover.jpg?x-oss-process=image/resize,w_450',
      );
      final merged = mergeLinkPreviews(staticPreview, rendered, uri);
      expect(merged.title, "《Peter's Hungry!(1)》");
      expect(merged.desc, '【新东方分级阅读】3000+原版有声英文读物');
      expect(merged.site, '新东方分级阅读');
      expect(merged.image, rendered.image);
    });

    test('支持 JSON-LD 作为无 OG 页面的回退元信息', () {
      final uri = Uri.parse('https://learn.example.com/course/42');
      const html = '''
      <html><head>
        <title>平台首页</title>
        <script type="application/ld+json">
          {"headline":"自然拼读第一课","description":"零基础启蒙","image":{"url":"/img/c42.png"}}
        </script>
      </head><body></body></html>
      ''';

      final preview = parseLinkPreviewHtml(html, uri);
      expect(preview.title, '自然拼读第一课');
      expect(preview.desc, '零基础启蒙');
      expect(preview.image, 'https://learn.example.com/img/c42.png');
    });
  });

  group('extractUrl & extractTitleHint', () {
    test('从微信分享文案中分离 URL 与标题提示', () {
      const raw =
          "我发现了一堂好课《Peter's Hungry!(1)》 https://plus.readingpro.cn/weixin/reading/downLoadUnifyTwo?coursePackLessonId=28211";
      final url = extractUrl(raw);
      expect(
        url,
        'https://plus.readingpro.cn/weixin/reading/downLoadUnifyTwo?coursePackLessonId=28211',
      );
      expect(
        extractTitleHint(raw, url!),
        "我发现了一堂好课《Peter's Hungry!(1)》",
      );
    });

    test('纯 URL 不产生多余标题提示', () {
      const raw = 'https://example.com/lesson/1';
      final url = extractUrl(raw)!;
      expect(extractTitleHint(raw, url), isEmpty);
    });
  });
}
