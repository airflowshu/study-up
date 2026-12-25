import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show Drag;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart' show FrictionSimulation;
import 'package:flutter/services.dart' show HapticFeedback, SystemUiOverlayStyle;
import 'package:path_provider/path_provider.dart';

import '../core/breakpoints.dart';
import '../core/motion.dart';
import '../core/theme.dart';
import '../data/cloud/cloud_api.dart';
import '../data/cloud/cloud_config.dart';

/// 一张图的引用。家长端是本机文件绝对路径，
/// 孩子端是云存储 key，统一用 `cloud:` 前缀区分。
bool isCloudRef(String ref) => ref.startsWith('cloud:');

String cloudKeyOf(String ref) => ref.substring('cloud:'.length);

/// 云端图片的磁盘缓存。
///
/// 之前直接用 `Image.network`，只有内存缓存：App 一关就没了，
/// 第二天打开同一份作业，几张图全部重新下一遍。家长一天看十次历史，
/// 那份流量是白烧的。这里按 key 落盘，同一张图一辈子只下载一次。
///
/// 刻意不引 `cached_network_image`：它的缓存策略对我们这种
/// 「public 桶 + 永久不变 key」的场景是多余的，自己实现反而可控。
class CloudImageCache {
  CloudImageCache._();

  static Directory? _dir;
  static Future<Directory>? _dirFuture;

  /// 已落盘文件的内存索引：`key -> File`，让 [peek] 纯内存 O(1) 命中，
  /// 彻底避免在滚动 / initState 的 UI 线程上反复跑 `existsSync` / `lengthSync`。
  static final Map<String, File> _memIndex = {};

  /// 同一张图被多个 Widget 同时请求时只发一次网络请求。
  static final Map<String, Future<File?>> _inflight = {};

  /// 缓存上限，超了从最旧的开始删。
  static const int _maxBytes = 200 * 1024 * 1024;
  static const int _maxAgeDays = 60;

  static Future<Directory> _ensureDir() {
    final cached = _dir;
    if (cached != null) return Future<Directory>.value(cached);
    final inFlight = _dirFuture;
    if (inFlight != null) return inFlight;
    final fut = _initDir().whenComplete(() => _dirFuture = null);
    _dirFuture = fut;
    return fut;
  }

  static Future<Directory> _initDir() async {
    final tmp = await getTemporaryDirectory();
    // 按服务器指纹分目录：换过服务器时，同一个 cloud key 不应该命中旧图。
    // 只按 key 命名的话，key 形态又恰好一致（都是 UUID），就会显示出上一台服务器的内容。
    final d = Directory('${tmp.path}/cloud_images/${CloudConfig.cacheScope}');
    if (!await d.exists()) await d.create(recursive: true);
    _dir = d;
    unawaited(_pruneAndIndex(d));
    return d;
  }

  /// key 里只有字母数字和 `/`，换成下划线即可当文件名。
  static String _fileName(String key) =>
      key.replaceAll('/', '_').replaceAll(':', '_');

  static File _fileFor(Directory d, String key) =>
      File('${d.path}/${_fileName(key)}');

  /// 已经缓存的直接给，没有返回 null（不触发下载，不做同步磁盘 IO）。
  static File? peek(String key) => _memIndex[_fileName(key)];

  /// 清理损坏的缓存文件，允许下次重新拉取。
  static Future<void> evict(String key) async {
    final name = _fileName(key);
    final removed = _memIndex.remove(name);
    final file = removed ?? (_dir == null ? null : _fileFor(_dir!, key));
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 拿缓存文件，没有就下载。下载失败返回 null，由调用方回退到直接走网络。
  static Future<File?> get(String key) async {
    final name = _fileName(key);
    final mem = _memIndex[name];
    if (mem != null) return mem;

    final d = await _ensureDir();
    final existing = _fileFor(d, key);
    if (await existing.exists() && await existing.length() > 0) {
      _memIndex[name] = existing;
      return existing;
    }

    final running = _inflight[key];
    if (running != null) return running;

    final fut = _download(key, name, existing);
    _inflight[key] = fut;
    try {
      return await fut;
    } finally {
      _inflight.remove(key);
    }
  }

  static Future<File?> _download(String key, String name, File target) async {
    try {
      // 走 CloudApi 而不是裸 http.get：复用它的超时、错误归一和流量记账。
      // 图片是流量最大的一块，绕过它会让设置页的数字明显偏小。
      final bytes = await CloudApi.instance.downloadImage(key);
      if (bytes.isEmpty) return null;
      // 先写临时文件再改名，避免下到一半被杀留下半张图
      final tmp = File('${target.path}.part');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(target.path);
      _memIndex[name] = target;
      return target;
    } catch (_) {
      return null;
    }
  }

  /// 异步建内存索引并按「超 60 天」和「超 200MB」双重条件清理，只在启动后首次访问时跑一遍。
  static Future<void> _pruneAndIndex(Directory d) async {
    try {
      final now = DateTime.now();
      final entries = <(File, FileStat, String)>[];
      var total = 0;
      await for (final entity in d.list()) {
        if (entity is! File) continue;
        final base = entity.path.split(Platform.pathSeparator).last;
        if (base.endsWith('.part')) {
          unawaited(entity.delete().catchError((Object _) => entity));
          continue;
        }
        final stat = await entity.stat();
        if (stat.size <= 0) {
          unawaited(entity.delete().catchError((Object _) => entity));
          continue;
        }
        entries.add((entity, stat, base));
        total += stat.size;
      }
      // 按修改时间从旧到新
      entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final e in entries) {
        final tooOld = now.difference(e.$2.modified).inDays > _maxAgeDays;
        if (!tooOld && total <= _maxBytes) {
          _memIndex[e.$3] = e.$1;
          continue;
        }
        total -= e.$2.size;
        _memIndex.remove(e.$3);
        try {
          await e.$1.delete();
        } catch (_) {
          // 单个文件删不掉不影响其它
        }
      }
    } catch (_) {
      // 清理失败无所谓，不影响看图
    }
  }
}

/// 云端图片：先看磁盘缓存，没有再下载。
class CachedCloudImage extends StatefulWidget {
  const CachedCloudImage({
    super.key,
    required this.cloudKey,
    this.fit = BoxFit.cover,
    this.thumbWidth,
    this.fallback,
  });

  final String cloudKey;
  final BoxFit fit;
  final int? thumbWidth;
  final Widget Function()? fallback;

  @override
  State<CachedCloudImage> createState() => _CachedCloudImageState();
}

class _CachedCloudImageState extends State<CachedCloudImage> {
  File? _file;
  bool _failed = false;
  bool _evictedOnce = false;

  @override
  void initState() {
    super.initState();
    // 命中内存索引时同步取出，首帧就能画出来，不闪一下占位
    _file = CloudImageCache.peek(widget.cloudKey);
    if (_file == null) _load();
  }

  @override
  void didUpdateWidget(covariant CachedCloudImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cloudKey != widget.cloudKey) {
      _evictedOnce = false;
      _failed = false;
      _file = CloudImageCache.peek(widget.cloudKey);
      if (_file == null) _load();
    }
  }

  Future<void> _load() async {
    final key = widget.cloudKey;
    final f = await CloudImageCache.get(key);
    if (!mounted || widget.cloudKey != key) return;
    setState(() {
      _file = f;
      _failed = f == null;
    });
  }

  void _handleDecodeError() {
    if (_evictedOnce) return;
    _evictedOnce = true;
    final key = widget.cloudKey;
    unawaited(CloudImageCache.evict(key).then((_) {
      if (!mounted || widget.cloudKey != key) return;
      setState(() {
        _file = null;
        _failed = false;
      });
      _load();
    }));
  }

  Widget _placeholder() => Container(
        color: AppColors.surface2,
        alignment: Alignment.center,
        child: const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 1.6),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final f = _file;
    if (f != null) {
      return Image.file(
        f,
        fit: widget.fit,
        cacheWidth: widget.thumbWidth,
        errorBuilder: (_, __, ___) {
          _handleDecodeError();
          return widget.fallback?.call() ??
              Icon(Icons.broken_image_outlined,
                  size: 18, color: AppColors.textTertiary);
        },
      );
    }
    if (_failed) {
      if (widget.fallback != null) return widget.fallback!();
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          setState(() => _failed = false);
          _load();
        },
        child: Container(
          color: AppColors.surface3,
          alignment: Alignment.center,
          child: Icon(Icons.refresh_rounded,
              size: 18, color: AppColors.textTertiary),
        ),
      );
    }
    return _placeholder();
  }
}

/// 同步尝试取一张图的 ImageProvider（本地文件或已落盘的云端缓存）。
/// 全屏看图打开和翻页时先走同步路径：命中内存/磁盘缓存即可在首帧出图，
/// 避免每次切图先闪一下黑屏转圈。
ImageProvider? peekImageProviderOf(String ref) {
  if (ref.isEmpty) return null;
  if (isCloudRef(ref)) {
    final f = CloudImageCache.peek(cloudKeyOf(ref));
    return f == null ? null : FileImage(f);
  }
  final f = File(ref);
  return f.existsSync() ? FileImage(f) : null;
}

/// 取一张图对应的 ImageProvider（云端 ref 先落到磁盘缓存）。
/// 看图页面要靠它拿到图片原始宽高，才能算「双击后填满宽度」的缩放比例。
Future<ImageProvider?> imageProviderOf(String ref) async {
  if (ref.isEmpty) return null;
  if (isCloudRef(ref)) {
    final f = await CloudImageCache.get(cloudKeyOf(ref));
    return f == null ? null : FileImage(f);
  }
  final f = File(ref);
  return await f.exists() ? FileImage(f) : null;
}

/// 按引用渲染图片：本地走文件，云端走向磁盘缓存的网络图。
/// [thumbWidth] 给了就按宽度解码，图片多时省内存。
Widget buildImageRef(
  String ref, {
  BoxFit fit = BoxFit.cover,
  int? thumbWidth,
  Widget Function()? onError,
}) {
  Widget fallback() =>
      onError?.call() ??
      Container(
        color: AppColors.surface3,
        alignment: Alignment.center,
        child: Icon(Icons.broken_image_outlined,
            size: 18, color: AppColors.textTertiary),
      );

  if (ref.isEmpty) return fallback();

  if (isCloudRef(ref)) {
    return CachedCloudImage(
      key: ValueKey(ref),
      cloudKey: cloudKeyOf(ref),
      fit: fit,
      thumbWidth: thumbWidth,
      fallback: fallback,
    );
  }

  // 不在 build() 里跑同步 File.existsSync()：交给 Image.file 异步读取，
  // 缺失时由 errorBuilder 兜底，消除列表滚动与打字期间的主线程磁盘 IO。
  return Image.file(
    File(ref),
    key: ValueKey(ref),
    fit: fit,
    cacheWidth: thumbWidth,
    errorBuilder: (_, __, ___) => fallback(),
  );
}

/// 自适应图片网格：列数按可用宽度算，图片不限张数也不会撑爆布局。
class ImageGrid extends StatelessWidget {
  const ImageGrid({
    super.key,
    required this.images,
    this.maxColumns = 8,
    this.spacing = 6,
    this.trailing,
    this.onRemove,
    this.imageNumbers,
    this.onTapImage,
  });

  final List<String> images;
  final int maxColumns;
  final double spacing;

  /// 末尾追加的控件（如「+ 添加」），只在编辑态传。
  final Widget? trailing;

  /// 给了就在每张图右上角画「×」，只在编辑态传。
  final void Function(int index)? onRemove;

  /// 可选：每张图对应的全局 1-based 序号（富文本分段多图时保持 `[图N]` 编号一致）。
  final List<int>? imageNumbers;

  /// 可选：自定义点图回调（如打开包含整条作业全部图片的完整画廊）。
  final void Function(int index)? onTapImage;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = imageColumnsFor(constraints.maxWidth).clamp(2, maxColumns);
        final total = images.length + (trailing != null ? 1 : 0);
        if (total == 0) return const SizedBox.shrink();
        final tileSize =
            (constraints.maxWidth - spacing * (cols - 1)) / cols;
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: [
            for (var i = 0; i < images.length; i++)
              _Thumb(
                key: ValueKey('$i:${images[i]}'),
                path: images[i],
                size: tileSize,
                dpr: dpr,
                badge: (imageNumbers != null && i < imageNumbers!.length
                        ? imageNumbers![i]
                        : i + 1)
                    .toString(),
                onTap: () => onTapImage != null
                    ? onTapImage!(i)
                    : _openPreview(context, i),
                onRemove:
                    onRemove == null ? null : () => onRemove!.call(i),
              ),
            if (trailing != null)
              SizedBox(
                width: tileSize,
                height: tileSize,
                child: trailing,
              ),
          ],
        );
      },
    );
  }

  void _openPreview(BuildContext context, int index) =>
      openImageViewer(context, images, index);
}

/// 全屏看图。网格缩略图和折叠卡片都走这里，保证点开体验一致。
void openImageViewer(BuildContext context, List<String> images, int index) {
  if (images.isEmpty) return;
  final safeIndex = index.clamp(0, images.length - 1);
  Navigator.of(context).push(
    PageRouteBuilder<void>(
      opaque: false,
      barrierColor: Colors.black,
      transitionDuration: AppMotion.quick,
      reverseTransitionDuration: AppMotion.quick,
      pageBuilder: (_, __, ___) => _PhotoViewer(
        images: images,
        initialIndex: safeIndex,
      ),
      transitionsBuilder: (context, animation, _, child) {
        if (AppMotion.reduced(context)) return child;
        return FadeTransition(
          opacity: CurvedAnimation(
            parent: animation,
            curve: AppMotion.easeOutQuart,
          ),
          child: child,
        );
      },
    ),
  );
}

class _Thumb extends StatelessWidget {
  const _Thumb({
    super.key,
    required this.path,
    required this.size,
    required this.dpr,
    this.onTap,
    this.onRemove,
    this.badge,
  });

  final String path;
  final double size;
  final double dpr;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;

  /// 左上角序号，和正文里的 [图N] 对应
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final decodeW = (size * dpr).round().clamp(64, 1024);
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              onTap: onTap,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: buildImageRef(
                  path,
                  thumbWidth: decodeW,
                ),
              ),
            ),
          ),
          if (badge != null)
            Positioned(
              left: 4,
              top: 4,
              child: IgnorePointer(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  decoration: BoxDecoration(
                    color: const Color(0xB31A1D26),
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                  ),
                  child: Text(
                    badge!,
                    style: const TextStyle(
                      fontSize: 10,
                      height: 1.2,
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
          if (onRemove != null)
            Positioned(
              right: 0,
              top: 0,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onRemove,
                child: const SizedBox(
                  width: 32,
                  height: 32,
                  child: Align(
                    alignment: Alignment.topRight,
                    child: Padding(
                      padding: EdgeInsets.only(top: 2, right: 2),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Color(0xCC1A1D26),
                          shape: BoxShape.circle,
                        ),
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: Icon(Icons.close, size: 13, color: Colors.white),
                        ),
                      ),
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

/// 全屏看图时的解码宽度上限（物理像素）。
///
/// 一张位图占的内存是 `宽 × 高 × 4 字节`，跟文件大小无关。作业图常见三种来源：
///
///   - 截图 / 微信图：2275×1280（11.6MB）或 1080×4500 长截图（19.4MB）
///   - 手机竖拍作业：3000×4000，原样解码 **48MB**
///   - 手机横拍作业：4000×3000，原样解码 **48MB**
///
/// 2400 这个值的取法：
///   - 低于它 → 不动。2275 宽的截图和 1080 宽的长截图原样解码，放大看字
///     完全不损清晰度。
///   - 高于它 → 按 2400 宽解。4000×3000 降到 2400×1800（17.3MB），
///     3000×4000 降到 2400×3200（30.7MB），解码耗时与纹理上传量显著下降，
///     配合看图期间临时放宽 ImageCache，相邻页可以常驻内存不反复重解码。
const int _kZoomDecodeWidth = 2400;

/// 解码最大高度上限：防超长微信拼接截图（如 1080×9000）超出中低端安卓平板
/// `GL_MAX_TEXTURE_SIZE = 4096` 导致全黑无法渲染。
const int _kZoomDecodeMaxHeight = 4096;

/// 看图期间临时保障的位图内存缓存上限，退出即恢复到启动时的 50MB。
/// 保证「上一张 + 当前张 + 下一张」三张大图可同时常驻内存，来回切图零重解码。
const int _kViewerMinCacheBytes = 120 << 20;

/// 双指/双击最大缩放倍数。
const double _kMaxZoomScale = 6.0;

/// 第一张继续往前翻 / 最后一张继续往后翻的边界提示文案。
const String _kFirstImageHint = '已是第一张，前面没有图片了';
const String _kLastImageHint = '已是最后一张，后面没有图片了';

ImageProvider _viewerImageProvider(ImageProvider raw) => ResizeImage(
      raw,
      width: _kZoomDecodeWidth,
      height: _kZoomDecodeMaxHeight,
      policy: ResizeImagePolicy.fit,
    );

@immutable
class _PhotoTransform {
  const _PhotoTransform({
    this.scale = 1.0,
    this.tx = 0.0,
    this.ty = 0.0,
  });

  static const identity = _PhotoTransform();

  final double scale;
  final double tx;
  final double ty;

  bool get isZoomed => scale > 1.01;

  static _PhotoTransform lerp(_PhotoTransform a, _PhotoTransform b, double t) =>
      _PhotoTransform(
        scale: a.scale + (b.scale - a.scale) * t,
        tx: a.tx + (b.tx - a.tx) * t,
        ty: a.ty + (b.ty - a.ty) * t,
      );

  @override
  bool operator ==(Object other) =>
      other is _PhotoTransform &&
      other.scale == scale &&
      other.tx == tx &&
      other.ty == ty;

  @override
  int get hashCode => Object.hash(scale, tx, ty);
}

class _SlideController extends ValueNotifier<_PhotoTransform> {
  _SlideController() : super(_PhotoTransform.identity);

  /// 解码后图片尺寸（只用宽高比），由 [_PhotoSlide] 解析完写入。
  Size? pixelSize;

  /// 该页是否加载失败；为 true 时单击优先触发重试而非直接关闭看图页。
  bool failed = false;

  /// 由 [_PhotoSlide] 注册的重试触发器。
  VoidCallback? onRetry;

  bool get isZoomed => value.isZoomed;

  void reset() {
    if (value != _PhotoTransform.identity) {
      value = _PhotoTransform.identity;
    }
  }

  /// 图片在 1x 居中适配进 [vp] 后的逻辑尺寸。
  Size? contentSizeFor(Size vp) {
    final ps = pixelSize;
    if (ps == null || ps.width <= 0 || ps.height <= 0) return null;
    if (vp.width <= 0 || vp.height <= 0) return null;
    final fit = math.min(vp.width / ps.width, vp.height / ps.height);
    return Size(ps.width * fit, ps.height * fit);
  }

  static ({double min, double max}) _axisBounds(
    double s,
    double vp,
    double content,
  ) {
    final left = s * (vp - content) / 2;
    final right = s * (vp + content) / 2;
    final minOffset = vp - right;
    final maxOffset = -left;
    if (minOffset > maxOffset) {
      final center = vp * (1 - s) / 2;
      return (min: center, max: center);
    }
    return (min: minOffset, max: maxOffset);
  }

  static ({double minX, double maxX, double minY, double maxY}) boundsFor(
    double s,
    Size vp,
    Size content,
  ) {
    final x = _axisBounds(s, vp.width, content.width);
    final y = _axisBounds(s, vp.height, content.height);
    return (minX: x.min, maxX: x.max, minY: y.min, maxY: y.max);
  }

  static Offset clampOffset(
    double s,
    double tx,
    double ty,
    Size vp,
    Size content,
  ) {
    final b = boundsFor(s, vp, content);
    return Offset(
      tx.clamp(b.minX, b.maxX),
      ty.clamp(b.minY, b.maxY),
    );
  }

  /// 图片左边缘是否已经贴住视口左边（再向右滑应当切到上一张）。
  bool atLeftEdge(Size vp) {
    final content = contentSizeFor(vp);
    if (content == null) return true;
    final b = boundsFor(value.scale, vp, content);
    return value.tx >= b.maxX - 1.0;
  }

  /// 图片右边缘是否已经贴住视口右边（再向左滑应当切到下一张）。
  bool atRightEdge(Size vp) {
    final content = contentSizeFor(vp);
    if (content == null) return true;
    final b = boundsFor(value.scale, vp, content);
    return value.tx <= b.minX + 1.0;
  }

  /// 应用一次平移增量并钳制在图片边界内。
  /// 返回横向被边界挡住而未被消费的位移（与 `delta.dx` 同号），
  /// 供外层在拖到图片边缘继续横向推进时无缝接力翻页。
  double applyPan(Offset delta, Size vp) {
    final content = contentSizeFor(vp);
    if (content == null) return delta.dx;
    final rawTx = value.tx + delta.dx;
    final rawTy = value.ty + delta.dy;
    final clamped = clampOffset(value.scale, rawTx, rawTy, vp, content);
    value = _PhotoTransform(
      scale: value.scale,
      tx: clamped.dx,
      ty: clamped.dy,
    );
    return rawTx - clamped.dx;
  }

  void clampToViewport(Size vp) {
    final content = contentSizeFor(vp);
    if (content == null) return;
    if (value.scale <= 1.01) {
      reset();
      return;
    }
    final clamped = clampOffset(value.scale, value.tx, value.ty, vp, content);
    value = _PhotoTransform(
      scale: value.scale,
      tx: clamped.dx,
      ty: clamped.dy,
    );
  }
}

enum _DragMode {
  none,
  undecided,
  paging,
  panning,
  pinching,
}

/// 全屏看图。
///
/// 交互按微信 / 系统相册的丝滑标准设计：
/// - **单击直接退出**（若正在惯性滑动中，单击先停住画面不误退）
/// - **双击聚焦缩放**：整图 ↔ 宽度填满（宽图 / 竖屏下 2.2×），以双击点为焦点展开
/// - **双指自由缩放与平移**：支持轻度橡皮筋越界并在松手时回弹归位
/// - **统一手势驱动翻页**：顶层手势直接接管 `PageController.position.drag`，
///   彻底消除 `InteractiveViewer` 与 `PageView` 的手势竞技场冲突；无论是默认大小、
///   双击铺满全屏还是任意倍率放大，滑到图片边缘均可 1:1 跟手切上一张 / 下一张
/// - **首尾边界回馈**：第一张继续往前翻提示「已是第一张，前面没有图片了」，
///   最后一张继续往后翻提示「已是最后一张，后面没有图片了」，配柔和回弹与轻触觉反馈
class _PhotoViewer extends StatefulWidget {
  const _PhotoViewer({required this.images, required this.initialIndex});

  final List<String> images;
  final int initialIndex;

  @override
  State<_PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<_PhotoViewer>
    with TickerProviderStateMixin {
  late final PageController _controller =
      PageController(initialPage: widget.initialIndex);
  late int _index = widget.initialIndex;

  final Map<int, _SlideController> _slides = {};
  final Set<String> _prefetchInFlight = {};
  bool _prefetchedInitial = false;
  late final int _prevImageCacheBytes;

  Size _viewport = Size.zero;

  // 双击缩放 / 越界回弹动画
  late final AnimationController _zoomAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  );
  _PhotoTransform _zoomFrom = _PhotoTransform.identity;
  _PhotoTransform _zoomTo = _PhotoTransform.identity;
  int _zoomSlideIndex = 0;

  // 放大态拖动松手后的二维惯性滑行
  late final AnimationController _flingAnim = AnimationController.unbounded(
    vsync: this,
  );
  int _flingSlideIndex = 0;
  double _flingStartTx = 0;
  double _flingStartTy = 0;
  double _flingDirX = 0;
  double _flingDirY = 0;

  // 手势状态机
  _DragMode _mode = _DragMode.none;
  Drag? _pageDrag;
  int _gestureStartIndex = 0;
  Offset? _doubleTapPos;
  Offset _undecidedDelta = Offset.zero;
  double _edgePushX = 0;
  double _startBoundaryPull = 0;
  double _endBoundaryPull = 0;
  bool _boundaryNotifiedThisGesture = false;
  bool _stoppedFlingOnDown = false;

  // 双指缩放锚点
  double _pinchStartScale = 1.0;
  Offset _pinchSceneFocal = Offset.zero;

  // 首尾边界提示胶囊
  String? _hintText;
  IconData? _hintIcon;
  bool _hintVisible = false;
  Timer? _hintTimer;
  DateTime? _lastHapticAt;

  @override
  void initState() {
    super.initState();
    ImmersiveOverlay.enter();
    final cache = PaintingBinding.instance.imageCache;
    _prevImageCacheBytes = cache.maximumSizeBytes;
    if (cache.maximumSizeBytes < _kViewerMinCacheBytes) {
      cache.maximumSizeBytes = _kViewerMinCacheBytes;
    }

    _controller.addListener(_onPageScroll);
    _zoomAnim.addListener(_onZoomTick);
    _flingAnim.addListener(_onFlingTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_prefetchedInitial) {
      _prefetchedInitial = true;
      _prefetchNeighbors(_index);
    }
  }

  @override
  void dispose() {
    ImmersiveOverlay.leave();
    _hintTimer?.cancel();
    _pageDrag?.cancel();
    _controller.removeListener(_onPageScroll);
    _controller.dispose();
    _zoomAnim.dispose();
    _flingAnim.dispose();
    for (final s in _slides.values) {
      s.dispose();
    }
    _slides.clear();
    PaintingBinding.instance.imageCache.maximumSizeBytes = _prevImageCacheBytes;
    super.dispose();
  }

  _SlideController _slideOf(int index) =>
      _slides.putIfAbsent(index, _SlideController.new);

  _SlideController get _currentSlide => _slideOf(_index);

  bool get _isPageTransitioning {
    if (!_controller.hasClients || !_controller.position.hasViewportDimension) {
      return false;
    }
    final page = _controller.page;
    if (page == null) return false;
    return (page - page.round()).abs() > 0.01;
  }

  /// 页面完全滑出视野后，静默把离屏页的缩放复位到 1x；
  /// 滑一半松手弹回原页时不复位，保留用户的当前放大状态。
  void _onPageScroll() {
    if (!_controller.hasClients || !_controller.position.hasViewportDimension) {
      return;
    }
    final page = _controller.page;
    if (page == null) return;
    for (final entry in _slides.entries) {
      if ((page - entry.key).abs() >= 0.99 && entry.value.isZoomed) {
        entry.value.reset();
      }
    }
  }

  void _prefetchNeighbors(int center) {
    // 紧邻上一张/下一张直接预解码进 ImageCache，滑过去零等待；
    // 用在途集合去重而非永久跳过，长相册滑回早期已被逐出或断网失败的图可自动补热。
    for (final delta in const [-1, 1]) {
      final target = center + delta;
      if (target < 0 || target >= widget.images.length) continue;
      final ref = widget.images[target];
      if (!_prefetchInFlight.add(ref)) continue;
      unawaited(_precacheRef(ref));
    }
    // 再往外一张仅预热云端磁盘缓存，不占内存位图
    for (final delta in const [-2, 2]) {
      final target = center + delta;
      if (target < 0 || target >= widget.images.length) continue;
      final ref = widget.images[target];
      if (isCloudRef(ref) && CloudImageCache.peek(cloudKeyOf(ref)) == null) {
        unawaited(CloudImageCache.get(cloudKeyOf(ref)));
      }
    }
  }

  Future<void> _precacheRef(String ref) async {
    try {
      final raw = peekImageProviderOf(ref) ?? await imageProviderOf(ref);
      if (!mounted || raw == null) return;
      await precacheImage(
        _viewerImageProvider(raw),
        context,
        onError: (_, __) {},
      );
    } finally {
      _prefetchInFlight.remove(ref);
    }
  }

  void _stopAnimations({bool completeZoomOut = false}) {
    if (_zoomAnim.isAnimating) {
      _zoomAnim.stop();
      if (completeZoomOut && _zoomTo == _PhotoTransform.identity) {
        _slides[_zoomSlideIndex]?.value = _PhotoTransform.identity;
      }
    }
    if (_flingAnim.isAnimating) _flingAnim.stop();
  }

  void _onZoomTick() {
    final slide = _slides[_zoomSlideIndex];
    if (slide == null) return;
    final t = Curves.easeOutCubic.transform(_zoomAnim.value);
    slide.value = _PhotoTransform.lerp(_zoomFrom, _zoomTo, t);
  }

  void _animateSlideTo(
    int index,
    _PhotoTransform target, {
    Duration duration = const Duration(milliseconds: 220),
  }) {
    _stopAnimations();
    final slide = _slideOf(index);
    if (AppMotion.reduced(context)) {
      slide.value = target;
      return;
    }
    _zoomSlideIndex = index;
    _zoomFrom = slide.value;
    _zoomTo = target;
    _zoomAnim
      ..duration = duration
      ..forward(from: 0);
  }

  void _onFlingTick() {
    final slide = _slides[_flingSlideIndex];
    final content = slide?.contentSizeFor(_viewport);
    if (slide == null || content == null) {
      _flingAnim.stop();
      return;
    }
    final dist = _flingAnim.value;
    final rawTx = _flingStartTx + _flingDirX * dist;
    final rawTy = _flingStartTy + _flingDirY * dist;
    final clamped = _SlideController.clampOffset(
      slide.value.scale,
      rawTx,
      rawTy,
      _viewport,
      content,
    );
    final movedX = (clamped.dx - slide.value.tx).abs();
    final movedY = (clamped.dy - slide.value.ty).abs();
    if (dist > 1.0 && movedX < 0.05 && movedY < 0.05) {
      _flingAnim.stop();
      return;
    }
    slide.value = _PhotoTransform(
      scale: slide.value.scale,
      tx: clamped.dx,
      ty: clamped.dy,
    );
  }

  void _startPanFling(Offset velocity) {
    final slide = _currentSlide;
    if (!slide.isZoomed || slide.contentSizeFor(_viewport) == null) return;
    final speed = velocity.distance;
    if (speed < 100) return;

    _stopAnimations();
    final clampedSpeed = math.min(speed, 4500.0);
    _flingSlideIndex = _index;
    _flingStartTx = slide.value.tx;
    _flingStartTy = slide.value.ty;
    _flingDirX = velocity.dx / speed;
    _flingDirY = velocity.dy / speed;
    _flingAnim.animateWith(
      FrictionSimulation(
        0.025,
        0.0,
        clampedSpeed,
        constantDeceleration: 120,
      ),
    );
  }

  // ---------------- 边界提示 ----------------

  void _showBoundaryHint({required bool isFirst}) {
    final now = DateTime.now();
    if (_lastHapticAt == null ||
        now.difference(_lastHapticAt!) > const Duration(milliseconds: 350)) {
      _lastHapticAt = now;
      HapticFeedback.lightImpact();
    }

    final text = isFirst ? _kFirstImageHint : _kLastImageHint;
    final icon = isFirst ? Icons.first_page_rounded : Icons.last_page_rounded;
    _hintTimer?.cancel();
    setState(() {
      _hintText = text;
      _hintIcon = icon;
      _hintVisible = true;
    });
    _hintTimer = Timer(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      setState(() => _hintVisible = false);
    });
  }

  void _hideBoundaryHint() {
    _hintTimer?.cancel();
    if (!_hintVisible) return;
    setState(() => _hintVisible = false);
  }

  // ---------------- 翻页拖拽桥接 ----------------

  void _onPageDragCancel() {
    _pageDrag = null;
  }

  void _startPageDrag(Offset globalPosition, Offset localPosition) {
    if (!_controller.hasClients || !_controller.position.hasViewportDimension) {
      return;
    }
    _pageDrag?.cancel();
    _pageDrag = _controller.position.drag(
      DragStartDetails(
        globalPosition: globalPosition,
        localPosition: localPosition,
      ),
      _onPageDragCancel,
    );
  }

  void _updatePageDrag(
    Offset globalPosition,
    Offset localPosition,
    double dx,
    double dy,
  ) {
    if (dx == 0) return;
    final drag = _pageDrag;
    if (drag == null) return;
    drag.update(
      DragUpdateDetails(
        globalPosition: globalPosition,
        localPosition: localPosition,
        delta: Offset(dx, 0.0),
        primaryDelta: dx,
      ),
    );
    if (dx.abs() >= dy.abs()) {
      _checkBoundaryDuringDrag(dx);
    }
  }

  void _checkBoundaryDuringDrag(double dx) {
    if (_boundaryNotifiedThisGesture || !_controller.hasClients) return;
    final pos = _controller.position;
    final lastIndex = widget.images.length - 1;

    // 仅当本次手势「本来就在第一张」且继续向右拉（试图看前一张）时才提示，
    // 避免从第 2 张猛滑到第 1 张顺带越界时误触发。
    if (_gestureStartIndex == 0 &&
        dx > 0 &&
        pos.pixels <= pos.minScrollExtent + 0.5) {
      _endBoundaryPull = 0;
      _startBoundaryPull += dx;
      if (_startBoundaryPull >= 24.0 ||
          pos.pixels <= pos.minScrollExtent - 16.0) {
        _boundaryNotifiedThisGesture = true;
        _showBoundaryHint(isFirst: true);
      }
      return;
    }

    if (_gestureStartIndex == lastIndex &&
        dx < 0 &&
        pos.pixels >= pos.maxScrollExtent - 0.5) {
      _startBoundaryPull = 0;
      _endBoundaryPull += -dx;
      if (_endBoundaryPull >= 24.0 ||
          pos.pixels >= pos.maxScrollExtent + 16.0) {
        _boundaryNotifiedThisGesture = true;
        _showBoundaryHint(isFirst: false);
      }
    }
  }

  void _endPageDrag(Offset velocity) {
    final drag = _pageDrag;
    if (drag == null) return;
    final vx = velocity.dx;

    if (!_boundaryNotifiedThisGesture &&
        _controller.hasClients &&
        vx.abs() > velocity.dy.abs() * 1.15) {
      final pos = _controller.position;
      final lastIndex = widget.images.length - 1;
      if (_gestureStartIndex == 0 &&
          vx > 240 &&
          pos.pixels <= pos.minScrollExtent + 8.0) {
        _boundaryNotifiedThisGesture = true;
        _showBoundaryHint(isFirst: true);
      } else if (_gestureStartIndex == lastIndex &&
          vx < -240 &&
          pos.pixels >= pos.maxScrollExtent - 8.0) {
        _boundaryNotifiedThisGesture = true;
        _showBoundaryHint(isFirst: false);
      }
    }

    _pageDrag = null;
    drag.end(
      DragEndDetails(
        velocity: Velocity(pixelsPerSecond: Offset(vx, 0.0)),
        primaryVelocity: vx,
      ),
    );
  }

  // ---------------- 顶层统一手势 ----------------

  void _handlePointerDown(PointerDownEvent event) {
    _stoppedFlingOnDown = _flingAnim.isAnimating;
    _stopAnimations(completeZoomOut: true);
  }

  void _handleTap() {
    if (_stoppedFlingOnDown) {
      _stoppedFlingOnDown = false;
      return;
    }
    final slide = _currentSlide;
    if (slide.failed && slide.onRetry != null) {
      slide.onRetry!();
      return;
    }
    Navigator.of(context).pop();
  }

  void _handleDoubleTap(Size vp) {
    _stoppedFlingOnDown = false;
    if (_isPageTransitioning) return;
    final slide = _currentSlide;
    final content = slide.contentSizeFor(vp);
    if (content == null) return;

    if (slide.value.scale > 1.02) {
      _animateSlideTo(_index, _PhotoTransform.identity);
      return;
    }

    // 竖图在横屏平板上优先按屏幕宽度铺满；本来就接近铺满（手机竖屏或横图）则放大 2.2×。
    var k = vp.width / content.width;
    if (k < 1.35) k = 2.2;
    k = k.clamp(1.35, _kMaxZoomScale);

    // 以双击位置为焦点放大并居中对齐，再钳制到图片可视边界内，不露黑边。
    final focal = _doubleTapPos ?? Offset(vp.width / 2, vp.height / 2);
    _doubleTapPos = null;
    final rawTx = vp.width / 2 - focal.dx * k;
    final rawTy = vp.height / 2 - focal.dy * k;
    final clamped = _SlideController.clampOffset(k, rawTx, rawTy, vp, content);

    _animateSlideTo(
      _index,
      _PhotoTransform(scale: k, tx: clamped.dx, ty: clamped.dy),
    );
  }

  void _onScaleStart(ScaleStartDetails details, Size vp) {
    _stoppedFlingOnDown = false;
    _stopAnimations(completeZoomOut: true);
    _undecidedDelta = Offset.zero;
    _edgePushX = 0;
    _startBoundaryPull = 0;
    _endBoundaryPull = 0;
    _boundaryNotifiedThisGesture = false;

    final settledPage = _controller.hasClients &&
            _controller.position.hasViewportDimension &&
            _controller.page != null
        ? _controller.page!.round().clamp(0, widget.images.length - 1)
        : _index;
    _gestureStartIndex = settledPage;

    // 连续快滑时正在翻页过渡中：单指立刻接住当前页继续跟手拖，零延迟。
    if (_isPageTransitioning && details.pointerCount == 1) {
      _mode = _DragMode.paging;
      _startPageDrag(details.focalPoint, details.localFocalPoint);
      return;
    }

    final slide = _currentSlide;
    if (details.pointerCount >= 2) {
      final pageOffset = _controller.hasClients &&
              _controller.position.hasViewportDimension &&
              _controller.page != null
          ? (_controller.page! - _controller.page!.round()).abs()
          : 0.0;
      if (slide.contentSizeFor(vp) == null || pageOffset >= 0.25) {
        _mode = _DragMode.none;
        return;
      }
      _mode = _DragMode.pinching;
      _pinchStartScale = slide.value.scale;
      _pinchSceneFocal = Offset(
        (details.localFocalPoint.dx - slide.value.tx) / slide.value.scale,
        (details.localFocalPoint.dy - slide.value.ty) / slide.value.scale,
      );
      return;
    }

    // 未放大或尚未加载出图片时，单指直接交给翻页，零犹豫、零竞技场冲突。
    if (!slide.isZoomed || slide.contentSizeFor(vp) == null) {
      _mode = _DragMode.paging;
      _startPageDrag(details.focalPoint, details.localFocalPoint);
      return;
    }

    // 放大态单指拖动：采集前 6dp 位移判断方向，决定平移图片还是边缘切页。
    _mode = _DragMode.undecided;
  }

  void _onScaleUpdate(ScaleUpdateDetails details, Size vp) {
    final slide = _currentSlide;

    if (_mode == _DragMode.pinching) {
      final content = slide.contentSizeFor(vp);
      if (content == null) return;
      final rawS = _pinchStartScale * details.scale;
      final double s;
      if (rawS < 1.0) {
        s = math.max(0.75, 1.0 - (1.0 - rawS) * 0.35);
      } else if (rawS > _kMaxZoomScale) {
        s = math.min(
          _kMaxZoomScale + 1.5,
          _kMaxZoomScale + (rawS - _kMaxZoomScale) * 0.25,
        );
      } else {
        s = rawS;
      }

      final rawTx = details.localFocalPoint.dx - _pinchSceneFocal.dx * s;
      final rawTy = details.localFocalPoint.dy - _pinchSceneFocal.dy * s;

      if (s >= 1.0) {
        final clamped = _SlideController.clampOffset(s, rawTx, rawTy, vp, content);
        slide.value = _PhotoTransform(scale: s, tx: clamped.dx, ty: clamped.dy);
      } else {
        final centerX = vp.width * (1 - s) / 2;
        final centerY = vp.height * (1 - s) / 2;
        slide.value = _PhotoTransform(
          scale: s,
          tx: centerX + (rawTx - centerX) * 0.35,
          ty: centerY + (rawTy - centerY) * 0.35,
        );
      }
      return;
    }

    if (_mode == _DragMode.paging) {
      _updatePageDrag(
        details.focalPoint,
        details.localFocalPoint,
        details.focalPointDelta.dx,
        details.focalPointDelta.dy,
      );
      return;
    }

    if (_mode == _DragMode.undecided) {
      final delta = details.focalPointDelta;
      _undecidedDelta += delta;
      if (_undecidedDelta.distance < 6.0) return;

      final adx = _undecidedDelta.dx.abs();
      final ady = _undecidedDelta.dy.abs();
      final isHorizontal = adx > ady * 1.15;
      final atEdge = _undecidedDelta.dx > 0
          ? slide.atLeftEdge(vp)
          : slide.atRightEdge(vp);

      if (isHorizontal && atEdge) {
        _mode = _DragMode.paging;
        _startPageDrag(details.focalPoint, details.localFocalPoint);
        _updatePageDrag(
          details.focalPoint,
          details.localFocalPoint,
          _undecidedDelta.dx,
          _undecidedDelta.dy,
        );
      } else {
        _mode = _DragMode.panning;
        slide.applyPan(_undecidedDelta, vp);
      }
      return;
    }

    if (_mode == _DragMode.panning) {
      final delta = details.focalPointDelta;
      final overflowX = slide.applyPan(delta, vp);
      if (overflowX != 0 && delta.dx.abs() > delta.dy.abs() * 1.4) {
        if ((_edgePushX > 0 && overflowX < 0) ||
            (_edgePushX < 0 && overflowX > 0)) {
          _edgePushX = 0;
        }
        _edgePushX += overflowX;
        // 放大状态下平移到图片边缘后，继续明显横向推进时无缝接力翻页
        if (_edgePushX.abs() >= 22.0) {
          _mode = _DragMode.paging;
          _startPageDrag(details.focalPoint, details.localFocalPoint);
          _updatePageDrag(
            details.focalPoint,
            details.localFocalPoint,
            overflowX,
            delta.dy,
          );
        }
      } else {
        // 回到图片内部或转为纵向滑动，清空边缘蓄力，杜绝上下浏览时误触切图
        _edgePushX = 0;
      }
    }
  }

  void _onScaleEnd(ScaleEndDetails details, Size vp) {
    final mode = _mode;
    _mode = _DragMode.none;
    final velocity = details.velocity.pixelsPerSecond;

    if (mode == _DragMode.paging) {
      _endPageDrag(velocity);
    } else if (mode == _DragMode.undecided) {
      // 超快单帧轻拂：尚未累积满 6dp 就抬手时，按速度兜底识别切页或边界提示
      final slide = _currentSlide;
      final isHorizontalFlick =
          velocity.dx.abs() > 240 && velocity.dx.abs() > velocity.dy.abs() * 1.15;
      final atEdge = velocity.dx > 0 ? slide.atLeftEdge(vp) : slide.atRightEdge(vp);

      if (isHorizontalFlick && atEdge) {
        final center = Offset(vp.width / 2, vp.height / 2);
        _startPageDrag(center, center);
        final lastIndex = widget.images.length - 1;
        if (_gestureStartIndex == 0 && velocity.dx > 0) {
          _updatePageDrag(center, center, 16.0, 0.0);
          _boundaryNotifiedThisGesture = true;
          _showBoundaryHint(isFirst: true);
        } else if (_gestureStartIndex == lastIndex && velocity.dx < 0) {
          _updatePageDrag(center, center, -16.0, 0.0);
          _boundaryNotifiedThisGesture = true;
          _showBoundaryHint(isFirst: false);
        }
        _endPageDrag(velocity);
      } else {
        if (_undecidedDelta != Offset.zero) {
          slide.applyPan(_undecidedDelta, vp);
        }
        _startPanFling(velocity);
      }
    } else if (mode == _DragMode.panning) {
      _startPanFling(velocity);
    }

    // 无论以哪种模式结束（含双指抬起剩单指的场景），都兜底把越界缩放回弹到合法区间
    _settleScaleBounds(vp);
  }

  void _settleScaleBounds(Size vp) {
    final slide = _currentSlide;
    final s = slide.value.scale;
    if (s < 1.02) {
      if (slide.value != _PhotoTransform.identity) {
        _animateSlideTo(
          _index,
          _PhotoTransform.identity,
          duration: const Duration(milliseconds: 180),
        );
      }
      return;
    }
    if (s > _kMaxZoomScale) {
      final content = slide.contentSizeFor(vp);
      if (content == null) return;
      final cx = (vp.width / 2 - slide.value.tx) / s;
      final cy = (vp.height / 2 - slide.value.ty) / s;
      final rawTx = vp.width / 2 - cx * _kMaxZoomScale;
      final rawTy = vp.height / 2 - cy * _kMaxZoomScale;
      final clamped = _SlideController.clampOffset(
        _kMaxZoomScale,
        rawTx,
        rawTy,
        vp,
        content,
      );
      _animateSlideTo(
        _index,
        _PhotoTransform(scale: _kMaxZoomScale, tx: clamped.dx, ty: clamped.dy),
        duration: const Duration(milliseconds: 180),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final reduce = AppMotion.reduced(context);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: Colors.black,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
      child: Scaffold(
        backgroundColor: Colors.black,
        body: LayoutBuilder(
          builder: (context, constraints) {
            final vp = Size(constraints.maxWidth, constraints.maxHeight);
            if (_viewport != vp) {
              _viewport = vp;
              _stopAnimations();
              final current = _slides[_index];
              if (current != null) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) current.clampToViewport(vp);
                });
              }
            }

            return Stack(
              children: [
                Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: _handlePointerDown,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _handleTap,
                    onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
                    onDoubleTap: () => _handleDoubleTap(vp),
                    onScaleStart: (d) => _onScaleStart(d, vp),
                    onScaleUpdate: (d) => _onScaleUpdate(d, vp),
                    onScaleEnd: (d) => _onScaleEnd(d, vp),
                    child: IgnorePointer(
                      child: ScrollConfiguration(
                        behavior: ScrollConfiguration.of(context).copyWith(
                          overscroll: false,
                        ),
                        child: PageView.builder(
                          controller: _controller,
                          // 预构建左右相邻各 1 页，滑动瞬间图片已解码就绪，零转圈闪烁
                          allowImplicitScrolling: true,
                          physics: const BouncingScrollPhysics(
                            parent: AlwaysScrollableScrollPhysics(),
                          ),
                          itemCount: widget.images.length,
                          onPageChanged: (i) {
                            setState(() => _index = i);
                            _hideBoundaryHint();
                            _prefetchNeighbors(i);
                          },
                          itemBuilder: (_, i) => _PhotoSlide(
                            key: ValueKey('$i:${widget.images[i]}'),
                            ref: widget.images[i],
                            controller: _slideOf(i),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  bottom: bottomPad + (widget.images.length > 1 ? 66 : 32),
                  left: 24,
                  right: 24,
                  child: IgnorePointer(
                    child: Center(
                      child: AnimatedSwitcher(
                        duration: reduce ? Duration.zero : AppMotion.quick,
                        switchInCurve: AppMotion.easeOutQuart,
                        switchOutCurve: Curves.easeIn,
                        transitionBuilder: (child, animation) =>
                            FadeTransition(
                          opacity: animation,
                          child: child,
                        ),
                        child: _hintVisible && _hintText != null
                            ? Container(
                                key: ValueKey(_hintText),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xE01C1F2A),
                                  borderRadius:
                                      BorderRadius.circular(AppRadius.full),
                                  border: Border.all(
                                    color: Colors.white.withValues(alpha: 0.14),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (_hintIcon != null) ...[
                                      Icon(
                                        _hintIcon,
                                        size: 16,
                                        color:
                                            Colors.white.withValues(alpha: 0.9),
                                      ),
                                      const SizedBox(width: 6),
                                    ],
                                    Flexible(
                                      child: Text(
                                        _hintText!,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 13,
                                          fontWeight: FontWeight.w500,
                                          height: 1.25,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ),
                  ),
                ),
                if (widget.images.length > 1)
                  Positioned(
                    bottom: bottomPad + 24,
                    left: 0,
                    right: 0,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(AppRadius.full),
                          ),
                          child: Text(
                            '${_index + 1} / ${widget.images.length}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _PhotoSlide extends StatefulWidget {
  const _PhotoSlide({
    super.key,
    required this.ref,
    required this.controller,
  });

  final String ref;
  final _SlideController controller;

  @override
  State<_PhotoSlide> createState() => _PhotoSlideState();
}

class _PhotoSlideState extends State<_PhotoSlide> {
  ImageProvider? _provider;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  Size? _pixelSize;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    widget.controller.onRetry = _retry;
    _resolve();
  }

  @override
  void didUpdateWidget(covariant _PhotoSlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller.onRetry == _retry) {
        oldWidget.controller.onRetry = null;
      }
      widget.controller.onRetry = _retry;
    }
    if (oldWidget.ref != widget.ref ||
        oldWidget.controller != widget.controller) {
      _detachStream();
      _provider = null;
      _pixelSize = null;
      _failed = false;
      widget.controller.failed = false;
      _resolve();
    }
  }

  @override
  void dispose() {
    if (widget.controller.onRetry == _retry) {
      widget.controller.onRetry = null;
    }
    _detachStream();
    super.dispose();
  }

  void _retry() {
    if (!mounted) return;
    _detachStream();
    setState(() {
      _provider = null;
      _pixelSize = null;
      _failed = false;
    });
    widget.controller.failed = false;
    if (isCloudRef(widget.ref)) {
      unawaited(
        CloudImageCache.evict(cloudKeyOf(widget.ref)).then((_) {
          if (mounted) _resolve();
        }),
      );
    } else {
      _resolve();
    }
  }

  void _detachStream() {
    final l = _listener;
    if (l != null) _stream?.removeListener(l);
    _stream = null;
    _listener = null;
  }

  void _resolve() {
    final syncRaw = peekImageProviderOf(widget.ref);
    if (syncRaw != null) {
      _attachProvider(syncRaw, allowSyncAssign: true);
      return;
    }
    unawaited(_resolveAsync());
  }

  Future<void> _resolveAsync() async {
    final targetRef = widget.ref;
    final raw = await imageProviderOf(targetRef);
    if (!mounted || widget.ref != targetRef) return;
    if (raw == null) {
      widget.controller.failed = true;
      setState(() => _failed = true);
      return;
    }
    _attachProvider(raw, allowSyncAssign: false);
  }

  void _attachProvider(ImageProvider raw, {required bool allowSyncAssign}) {
    final p = _viewerImageProvider(raw);
    final stream = p.resolve(const ImageConfiguration());
    var syncing = allowSyncAssign;

    late ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        final size = Size(
          info.image.width.toDouble(),
          info.image.height.toDouble(),
        );
        widget.controller.pixelSize = size;
        widget.controller.failed = false;
        if (syncing) {
          // 同步命中 ImageCache：直接赋值，首帧 build 即可出图，零转圈闪烁。
          _provider = p;
          _pixelSize = size;
          _failed = false;
        } else if (mounted) {
          setState(() {
            _provider = p;
            _pixelSize = size;
            _failed = false;
          });
        }
      },
      onError: (e, st) {
        widget.controller.failed = true;
        if (syncing) {
          _failed = true;
        } else if (mounted) {
          setState(() => _failed = true);
        }
      },
    );
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
    syncing = false;
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.broken_image_outlined,
              color: Colors.white54,
              size: 48,
            ),
            SizedBox(height: 10),
            Text(
              '加载失败，点击重试',
              style: TextStyle(color: Colors.white60, fontSize: 13),
            ),
          ],
        ),
      );
    }
    final ps = _pixelSize;
    final provider = _provider;
    if (ps == null || provider == null) {
      return const Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: Colors.white38,
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, c) {
        final vp = Size(c.maxWidth, c.maxHeight);
        final fit = math.min(vp.width / ps.width, vp.height / ps.height);
        final content = Size(ps.width * fit, ps.height * fit);

        final imageLayer = SizedBox(
          width: vp.width,
          height: vp.height,
          child: Center(
            child: SizedBox(
              width: content.width,
              height: content.height,
              child: Image(
                image: provider,
                fit: BoxFit.fill,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
              ),
            ),
          ),
        );

        return ClipRect(
          child: ValueListenableBuilder<_PhotoTransform>(
            valueListenable: widget.controller,
            child: imageLayer,
            builder: (_, t, child) => Transform(
              transform: Matrix4.identity()
                ..translate(t.tx, t.ty)
                ..scale(t.scale, t.scale),
              child: child,
            ),
          ),
        );
      },
    );
  }
}
