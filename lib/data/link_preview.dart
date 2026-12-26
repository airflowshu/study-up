import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

const MethodChannel _linkPreviewChannel =
    MethodChannel('com.shuge.homework_app/link_preview');

/// 链接卡片的预览信息。
///
/// 全部字段都可能为空——抓到什么算什么，抓不到就由 UI 降级成
/// 「域名 + 完整链接」，绝不让发布流程卡在一次网络请求上。
class LinkPreview {
  const LinkPreview({
    this.title = '',
    this.desc = '',
    this.site = '',
    this.image = '',
  });

  final String title;
  final String desc;
  final String site;
  final String image;

  bool get isEmpty =>
      title.isEmpty && desc.isEmpty && site.isEmpty && image.isEmpty;
}

/// 抓取一次网页的预览信息（Open Graph / JSON-LD / 动态 SPA 渲染兜底）。
///
/// 两阶段策略：
/// 1. **快速直拉 HTML（≤5s，≤256KB）**：公众号、文章站、带 OG 标签的页面 200ms 内直出；
/// 2. **Android 离线 WebView 兜底（仅当静态结果缺封面/缺正文或命中 SPA 壳时触发）**：
///    解决新东方分级阅读（plus.readingpro.cn）等纯前端 Vue/React 分享页
///    静态 HTML 只有站点通用 `<title>`、课程名与封面图由接口异步渲染的问题。
///
/// 任何异常都返回已有静态结果或 null，绝不阻塞发布流程。
Future<LinkPreview?> fetchLinkPreview(String url) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;

  final fetched = await _fetchStaticPreview(uri);
  final staticPreview = fetched?.preview;
  final html = fetched?.html ?? '';

  final needRendered = Platform.isAndroid &&
      (staticPreview == null ||
          looksLikeIncompleteSpa(staticPreview, html));

  if (!needRendered) {
    return (staticPreview == null || staticPreview.isEmpty)
        ? null
        : staticPreview;
  }

  final rendered = await _fetchRenderedPreviewAndroid(uri);
  final merged = mergeLinkPreviews(staticPreview, rendered, uri);
  return merged.isEmpty ? null : merged;
}

Future<({LinkPreview preview, String html})?> _fetchStaticPreview(
    Uri uri) async {
  final client = http.Client();
  try {
    final req = http.Request('GET', uri)
      // 不少站点对非浏览器 UA 直接 403，用常见桌面 UA 兼容性最好
      ..headers['User-Agent'] =
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
              '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36'
      ..headers['Accept'] =
          'text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.8'
      ..headers['Accept-Language'] = 'zh-CN,zh;q=0.9';

    final deadline = DateTime.now().add(const Duration(seconds: 5));
    final res = await client.send(req).timeout(const Duration(seconds: 5));
    if (res.statusCode >= 400) return null;

    final contentType = (res.headers['content-type'] ?? '').toLowerCase();
    // 图片、PDF、压缩包这些没有可抓的 head，直接放弃
    if (contentType.isNotEmpty &&
        !contentType.contains('html') &&
        !contentType.contains('xml') &&
        !contentType.contains('text')) {
      return null;
    }

    const limit = 256 * 1024;
    final buf = BytesBuilder(copy: false);
    final iter = StreamIterator<List<int>>(res.stream);
    try {
      while (true) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        final hasNext = await iter.moveNext().timeout(remaining);
        if (!hasNext) break;
        buf.add(iter.current);
        if (buf.length >= limit) break;
      }
    } finally {
      unawaited(iter.cancel().catchError((Object _) {}));
    }
    final html = _decode(buf.takeBytes());
    return (preview: parseLinkPreviewHtml(html, uri), html: html);
  } catch (_) {
    return null;
  } finally {
    client.close();
  }
}

Future<LinkPreview?> _fetchRenderedPreviewAndroid(Uri uri) async {
  try {
    final raw = await _linkPreviewChannel
        .invokeMethod<Map<Object?, Object?>>('fetchRenderedPreview', {
      'url': uri.toString(),
      'timeoutMs': 5500,
    }).timeout(const Duration(seconds: 7));
    if (raw == null) return null;
    final title = _clean((raw['title'] as String?) ?? '');
    final desc = _clean((raw['desc'] as String?) ?? '');
    final site = _clean((raw['site'] as String?) ?? '');
    final image = _resolveImageUrl((raw['image'] as String?) ?? '', uri);
    final p = LinkPreview(title: title, desc: desc, site: site, image: image);
    return p.isEmpty ? null : p;
  } catch (_) {
    return null;
  }
}

/// 判断静态抓取结果是否不完整（常见于 Vue/React SPA 壳页，静态只有站点名而无课程标题与封面）。
bool looksLikeIncompleteSpa(LinkPreview preview, String html) {
  if (preview.isEmpty) return true;
  if (preview.image.isNotEmpty && preview.title.isNotEmpty) return false;
  if (preview.image.isEmpty && preview.desc.isEmpty) return true;
  if (preview.image.isEmpty && _hasSpaShell(html)) return true;
  return false;
}

bool _hasSpaShell(String html) {
  if (html.isEmpty) return false;
  if (RegExp(
    r'''<div\b[^>]*\bid\s*=\s*["']?(?:app|root|__next|__nuxt)["']?''',
    caseSensitive: false,
  ).hasMatch(html)) {
    return true;
  }
  return html.contains('webpackJsonp') ||
      html.contains('chunk-vendors') ||
      RegExp(
        r'''<script\b[^>]*\btype\s*=\s*["']?module''',
        caseSensitive: false,
      ).hasMatch(html);
}

/// 合并静态 HTML 预览与 WebView 渲染结果：优先采用更具体的标题、简介与封面图。
LinkPreview mergeLinkPreviews(
  LinkPreview? staticPreview,
  LinkPreview? rendered,
  Uri pageUri,
) {
  if (rendered == null || rendered.isEmpty) {
    return staticPreview ?? const LinkPreview();
  }
  if (staticPreview == null || staticPreview.isEmpty) {
    return LinkPreview(
      title: rendered.title,
      desc: rendered.desc,
      site: rendered.site.isEmpty ? pageUri.host : rendered.site,
      image: rendered.image,
    );
  }

  final title =
      rendered.title.isNotEmpty ? rendered.title : staticPreview.title;
  var desc = rendered.desc.isNotEmpty ? rendered.desc : staticPreview.desc;
  final image =
      rendered.image.isNotEmpty ? rendered.image : staticPreview.image;

  var site = rendered.site;
  if (site.isEmpty || site == pageUri.host) {
    if (staticPreview.site.isNotEmpty && staticPreview.site != pageUri.host) {
      site = staticPreview.site;
    } else if (staticPreview.title.isNotEmpty &&
        staticPreview.title != title) {
      // 静态 <title> 往往就是品牌/站点名（如「新东方分级阅读」）
      site = staticPreview.title;
    } else if (site.isEmpty) {
      site = pageUri.host;
    }
  }

  if (desc.isEmpty &&
      staticPreview.title.isNotEmpty &&
      staticPreview.title != title) {
    desc = staticPreview.title;
  }

  return LinkPreview(title: title, desc: desc, site: site, image: image);
}

/// 统一按 UTF-8 宽松解。
///
/// Dart 标准库没有内置 GBK，少数老站点会把标题解成乱码。
/// 权衡后不引入完整编码库：乱码只影响标题美观，链接本身照样能打开，
/// 为这点收益背上几十 KB 的字符表不划算。
String _decode(Uint8List bytes) => utf8.decode(bytes, allowMalformed: true);

/// 解析静态 HTML 的 OG / Twitter / JSON-LD / `<title>` 元信息。
LinkPreview parseLinkPreviewHtml(String html, Uri pageUri) {
  final metas = <String, String>{};

  // 逐个 <meta ...> 标签解析：属性顺序各家不同，不能靠位置匹配
  for (final m in RegExp(r'<meta\b[^>]*>', caseSensitive: false)
      .allMatches(html)) {
    final tag = m.group(0) ?? '';
    final key = _attr(tag, 'property') ?? _attr(tag, 'name');
    final content = _attr(tag, 'content');
    if (key == null || content == null || content.isEmpty) continue;
    final k = key.toLowerCase();
    // 先出现的优先：og 一般在前，后面同名的 description 不覆盖
    metas.putIfAbsent(k, () => content);
  }

  final ld = _extractJsonLd(html);

  String title =
      metas['og:title'] ?? metas['twitter:title'] ?? ld.title;
  if (title.isEmpty) {
    final t = RegExp(r'<title[^>]*>([\s\S]*?)</title>', caseSensitive: false)
        .firstMatch(html);
    title = t?.group(1) ?? '';
  }

  final desc = metas['og:description'] ??
      metas['twitter:description'] ??
      metas['description'] ??
      ld.desc;

  var rawImage = metas['og:image'] ??
      metas['og:image:url'] ??
      metas['og:image:secure_url'] ??
      metas['twitter:image'] ??
      ld.image;
  if (rawImage.isEmpty) {
    final linkImg = RegExp(
      r'''<link\b[^>]*rel\s*=\s*["']?image_src["']?[^>]*>''',
      caseSensitive: false,
    ).firstMatch(html);
    if (linkImg != null) {
      rawImage = _attr(linkImg.group(0) ?? '', 'href') ?? '';
    }
  }
  final image = _resolveImageUrl(_entities(rawImage), pageUri);

  final site = metas['og:site_name'] ?? pageUri.host;

  return LinkPreview(
    title: _clean(title),
    desc: _clean(desc),
    site: _clean(site),
    image: image,
  );
}

String _resolveImageUrl(String raw, Uri pageUri) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.startsWith('data:') || trimmed.startsWith('blob:')) return '';
  try {
    final resolved = pageUri.resolve(trimmed);
    return (resolved.scheme == 'http' || resolved.scheme == 'https')
        ? resolved.toString()
        : '';
  } catch (_) {
    return '';
  }
}

({String title, String desc, String image}) _extractJsonLd(String html) {
  var title = '';
  var desc = '';
  var image = '';
  final re = RegExp(
    r'''<script\b[^>]*type\s*=\s*["']application/ld\+json["'][^>]*>([\s\S]*?)</script>''',
    caseSensitive: false,
  );
  for (final m in re.allMatches(html)) {
    final raw = (m.group(1) ?? '').trim();
    if (raw.isEmpty) continue;
    try {
      final decoded = jsonDecode(raw);
      final items = decoded is List ? decoded : [decoded];
      for (final item in items) {
        if (item is! Map) continue;
        if (title.isEmpty) {
          final t = item['headline'] ?? item['name'];
          if (t is String && t.trim().isNotEmpty) title = t.trim();
        }
        if (desc.isEmpty) {
          final d = item['description'];
          if (d is String && d.trim().isNotEmpty) desc = d.trim();
        }
        if (image.isEmpty) {
          image = _pickJsonLdImage(item['image']);
        }
      }
    } catch (_) {
      // 畸形 JSON-LD 忽略即可
    }
    if (title.isNotEmpty && desc.isNotEmpty && image.isNotEmpty) break;
  }
  return (title: title, desc: desc, image: image);
}

String _pickJsonLdImage(Object? raw) {
  if (raw is String) return raw.trim();
  if (raw is Map) {
    final u = raw['url'];
    if (u is String) return u.trim();
  }
  if (raw is List && raw.isNotEmpty) {
    return _pickJsonLdImage(raw.first);
  }
  return '';
}

/// 取标签里的某个属性值，单双引号都认。
String? _attr(String tag, String name) {
  final m = RegExp(
    '''$name\\s*=\\s*(?:"([^"]*)"|'([^']*)')''',
    caseSensitive: false,
  ).firstMatch(tag);
  if (m == null) return null;
  return m.group(1) ?? m.group(2) ?? '';
}

/// 折叠空白 + 常见实体还原。标题里带换行会让卡片高度乱跳。
String _clean(String s) =>
    _entities(s).replaceAll(RegExp(r'\s+'), ' ').trim();

String _entities(String s) {
  if (!s.contains('&')) return s;
  var out = s
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&nbsp;', ' ');
  // 还原十进制 / 十六进制数字实体（如 &#x27; / &#8212; / 中文站常见转义）
  out = out.replaceAllMapped(
    RegExp(r'&#(?:x([0-9a-fA-F]+)|(\d+));'),
    (m) {
      final hex = m.group(1);
      final dec = m.group(2);
      final code =
          hex != null ? int.tryParse(hex, radix: 16) : int.tryParse(dec ?? '');
      if (code == null || code <= 0 || code > 0x10FFFF) return m.group(0)!;
      return String.fromCharCode(code);
    },
  );
  // &amp; 最后还原，避免把 &amp;lt; 二次解成 <
  return out.replaceAll('&amp;', '&');
}

/// 从一段文本里抠出第一个 http(s) 链接。
/// 家长往往连着一句话一起粘：「今天的作业 https://xxx 做完拍照」。
String? extractUrl(String text) {
  final m = RegExp(r'https?://[^\s，。；、）)\]】"<>]+').firstMatch(text);
  if (m == null) return null;
  var url = m.group(0)!;
  // 句末标点常被一起带进来
  url = url.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
  return url;
}

/// 从带文案的分享文本中提取附带标题提示（去掉 URL 与常见「链接：」引导词）。
/// 例：「我发现了一堂好课《Peter's Hungry!(1)》 https://plus.readingpro.cn/...」
/// → 「我发现了一堂好课《Peter's Hungry!(1)》」
String extractTitleHint(String text, String url) {
  if (text.trim().isEmpty || url.trim().isEmpty) return '';
  final withoutUrl = text
      .replaceFirst(url, ' ')
      .replaceAll(RegExp(r'https?://\S+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final cleaned = withoutUrl
      .replaceFirst(
          RegExp(r'^(?:链接|网址|分享链接|点击链接|地址)\s*[:：]\s*'), '')
      .replaceFirst(RegExp(r'[:：,，、\-—|]+\s*$'), '')
      .trim();
  if (cleaned.length < 2) return '';
  return cleaned.length > 120 ? cleaned.substring(0, 120) : cleaned;
}
