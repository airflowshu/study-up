import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/theme.dart';
import '../core/utils.dart';
import '../data/cloud/cloud_api.dart';
import '../data/cloud/cloud_config.dart';
import '../data/video_poster_service.dart';
import '../models/models.dart';
import 'image_grid.dart';
import 'video_player_page.dart';

/// 正在下载的附件 key 集合，供卡片展示局部加载状态、避免用户连点重复下载。
final ValueNotifier<Set<String>> _downloadingAttachmentKeys =
    ValueNotifier<Set<String>>(const {});

/// 附件下载在途去重，同一附件并发点击共享一次下载，杜绝写文件竞态。
final Map<String, Future<String?>> _attachmentInflight = {};
bool _attachmentPruned = false;

/// 附件卡片：文件（PDF / DOCX）与链接两种形态。
///
/// 家长端、孩子端、编辑预览三处共用，所以打开逻辑也放在这里，
/// 避免三个地方各写一遍 launchUrl 再各错一遍。
class AttachmentCard extends StatelessWidget {
  const AttachmentCard({
    super.key,
    required this.attachment,
    this.onTap,
    this.dense = false,
    this.enabled = true,
  });

  final Attachment attachment;

  /// 传了就走调用方的逻辑（比如孩子端要先检查有没有同步过）。
  final VoidCallback? onTap;

  /// 摘要卡里用：整体矮一些，缩略图小一号。
  final bool dense;

  /// 列表摘要里不响应点击——那里整张卡是「进详情」，
  /// 附件再叠一层打开文件，会让用户点哪儿都像点错了。
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final a = attachment;
    if (a.isVideo) {
      return _VideoAttachmentCard(
        attachment: a,
        dense: dense,
        enabled: enabled,
        onTap: onTap,
      );
    }
    return Material(
      color: AppColors.card,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: InkWell(
        onTap: enabled ? (onTap ?? () => openAttachment(context, a)) : null,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: AppSpace.md,
            vertical: dense ? AppSpace.sm : 10,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(color: AppColors.border),
          ),
          child: a.isLink ? _buildLink(context) : _buildFile(context),
        ),
      ),
    );
  }

  /// 文件：左图标 + 中间文件名与大小 + 右侧箭头。
  Widget _buildFile(BuildContext context) {
    final accent = _fileColor();
    return Row(
      children: [
        Container(
          width: dense ? 30 : 36,
          height: dense ? 36 : 42,
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(AppRadius.xs),
          ),
          child: Icon(
            _fileIcon(),
            size: dense ? 17 : 20,
            color: accent,
          ),
        ),
        const SizedBox(width: AppSpace.sm + 2),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                attachment.name.isEmpty
                    ? (attachment.isVideo ? '未命名视频' : '未命名文件')
                    : attachment.name,
                maxLines: dense ? 1 : 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: dense ? AppText.label : 14,
                  height: 1.35,
                  fontWeight: FontWeight.w500,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                _fileMeta(),
                style: TextStyle(
                  fontSize: AppText.caption,
                  color: AppColors.textTertiary,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: AppSpace.xs),
        if (attachment.isVideo || attachment.key.isEmpty)
          Icon(
            attachment.isVideo
                ? Icons.play_arrow_rounded
                : Icons.open_in_new_rounded,
            size: attachment.isVideo ? 19 : 15,
            color: attachment.isVideo ? accent : AppColors.textTertiary,
          )
        else
          ValueListenableBuilder<Set<String>>(
            valueListenable: _downloadingAttachmentKeys,
            builder: (_, active, __) {
              if (active.contains(attachment.key)) {
                return SizedBox(
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.8,
                    color: accent,
                  ),
                );
              }
              return Icon(
                Icons.open_in_new_rounded,
                size: 15,
                color: AppColors.textTertiary,
              );
            },
          ),
      ],
    );
  }

  /// 链接：微信分享卡片风格（上方完整双行标题 + 下方左简介/站点 + 右圆角方图封面）。
  /// 若为老数据无封面无描述，则保持紧凑两行布局，不留大块空白。
  Widget _buildLink(BuildContext context) {
    final title = attachment.title.isEmpty ? attachment.url : attachment.title;
    final siteLabel = attachment.site.isEmpty
        ? _hostOf(attachment.url)
        : attachment.site;
    final hasImage = attachment.image.isNotEmpty;
    final hasDesc = attachment.desc.isNotEmpty;
    final hasRichContent = hasImage || hasDesc;

    if (!hasRichContent) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            maxLines: dense ? 1 : 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: dense ? AppText.label : 14,
              height: 1.35,
              fontWeight: FontWeight.w500,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(Icons.link_rounded, size: 12, color: AppColors.textTertiary),
              const SizedBox(width: 3),
              Expanded(
                child: Text(
                  siteLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppText.caption,
                    color: AppColors.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ],
      );
    }

    final thumb = dense ? 52.0 : 62.0;
    final decodeW =
        (thumb * MediaQuery.devicePixelRatioOf(context)).round().clamp(96, 512);
    // 简介里已经包含站点名（如「【新东方分级阅读】...」）时，列表摘要里不再重复拼一遍站点行
    final descIncludesSite = hasDesc &&
        siteLabel.isNotEmpty &&
        attachment.desc.contains(siteLabel);
    final showSiteLine = !hasDesc || (!dense && !descIncludesSite);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: dense ? 13.5 : 14.5,
            height: 1.35,
            fontWeight: FontWeight.w600,
            color: AppColors.textPrimary,
          ),
        ),
        SizedBox(height: dense ? 5 : 7),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (hasDesc)
                    Text(
                      attachment.desc,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: dense ? 11.5 : 12.5,
                        height: 1.4,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  if (showSiteLine) ...[
                    if (hasDesc) const SizedBox(height: 4),
                    Row(
                      children: [
                        Icon(
                          Icons.link_rounded,
                          size: 12,
                          color: AppColors.textTertiary,
                        ),
                        const SizedBox(width: 3),
                        Expanded(
                          child: Text(
                            siteLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppText.caption,
                              color: AppColors.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            if (hasImage) ...[
              const SizedBox(width: AppSpace.sm + 2),
              Container(
                width: thumb,
                height: thumb,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: AppColors.border,
                    width: 0.5,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: Image.network(
                  attachment.image,
                  width: thumb,
                  height: thumb,
                  cacheWidth: decodeW,
                  fit: BoxFit.cover,
                  // 外站图随时可能挂：加载失败就退回一个中性占位，
                  // 不能让一片"破图"留在作业正文里
                  errorBuilder: (_, __, ___) => _thumbPlaceholder(thumb),
                  loadingBuilder: (ctx, child, progress) =>
                      progress == null ? child : _thumbPlaceholder(thumb),
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _thumbPlaceholder(double size) => Container(
        width: size,
        height: size,
        color: AppColors.border.withValues(alpha: 0.4),
        alignment: Alignment.center,
        child: Icon(Icons.public_rounded,
            size: size * 0.4, color: AppColors.textTertiary),
      );

  IconData _fileIcon() {
    if (attachment.isVideo) return Icons.play_circle_filled_rounded;
    final n = (attachment.name.isEmpty ? attachment.mime : attachment.name)
        .toLowerCase();
    if (n.contains('pdf')) return Icons.picture_as_pdf_rounded;
    if (n.contains('doc')) return Icons.description_rounded;
    return Icons.insert_drive_file_rounded;
  }

  Color _fileColor() {
    if (attachment.isVideo) return AppColors.primary;
    final n = (attachment.name.isEmpty ? attachment.mime : attachment.name)
        .toLowerCase();
    if (n.contains('pdf')) return const Color(0xFFE5484D);
    if (n.contains('doc')) return const Color(0xFF2B579A);
    return AppColors.seed;
  }

  /// 「PDF · 288 KB」或「视频 · 01:25 · 18.4 MB」。大小未知时只显示类型，不写「0 B」。
  String _fileMeta() {
    if (attachment.isVideo) {
      final parts = <String>['视频'];
      if (attachment.duration > 0) parts.add(formatClock(attachment.duration));
      if (attachment.size > 0) parts.add(formatBytes(attachment.size));
      return parts.join(' · ');
    }
    final n = (attachment.name.isEmpty ? attachment.mime : attachment.name)
        .toLowerCase();
    final type = n.contains('pdf')
        ? 'PDF'
        : n.contains('doc')
            ? 'DOCX'
            : '文件';
    if (attachment.size <= 0) return type;
    return '$type · ${formatBytes(attachment.size)}';
  }

  String _hostOf(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host.isEmpty ? url : host;
  }
}

/// 视频附件预览卡：
/// - `dense == true`（列表摘要）：左侧 16:10 缩略图 + 居中播放钮 + 时长角标，右侧文件名与大小；
/// - `dense == false`（详情页 / 编辑页）：16:9 视觉封面卡片 + 居中磨砂播放按钮 + 时长角标 + 底部信息栏。
///
/// 封面解析优先级：
/// 1. 家长本机刚生成的 `posterLocalPath`；
/// 2. 云端已同步的 `posterKey`（走 [CloudImageCache] 永久落盘）；
/// 3. 历史无 `posterKey` 视频：走 [VideoPosterCache] 按需提取一帧并落盘缓存。
class _VideoAttachmentCard extends StatefulWidget {
  const _VideoAttachmentCard({
    required this.attachment,
    required this.dense,
    required this.enabled,
    this.onTap,
  });

  final Attachment attachment;
  final bool dense;
  final bool enabled;
  final VoidCallback? onTap;

  @override
  State<_VideoAttachmentCard> createState() => _VideoAttachmentCardState();
}

class _VideoAttachmentCardState extends State<_VideoAttachmentCard> {
  File? _posterFile;
  int _probedDuration = 0;

  @override
  void initState() {
    super.initState();
    _initPosterSync();
    if (_posterFile == null) _resolvePosterAsync();
  }

  @override
  void didUpdateWidget(covariant _VideoAttachmentCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldA = oldWidget.attachment;
    final newA = widget.attachment;
    if (oldA.posterLocalPath != newA.posterLocalPath ||
        oldA.posterKey != newA.posterKey ||
        oldA.key != newA.key ||
        oldA.localPath != newA.localPath) {
      _posterFile = null;
      _probedDuration = 0;
      _initPosterSync();
      if (_posterFile == null) _resolvePosterAsync();
    }
  }

  void _initPosterSync() {
    final a = widget.attachment;
    if (a.posterKey.isNotEmpty) {
      final hit = CloudImageCache.peek(a.posterKey);
      if (hit != null) {
        _posterFile = hit;
        return;
      }
    }
    final fallbackHit = VideoPosterCache.peek(a);
    if (fallbackHit != null) {
      _posterFile = fallbackHit;
      _probedDuration = VideoPosterCache.durationOf(a);
    }
  }

  Future<void> _resolvePosterAsync() async {
    final a = widget.attachment;
    final sig = '${a.posterLocalPath}|${a.posterKey}|${a.key}|${a.localPath}';

    if (a.posterLocalPath.isNotEmpty) {
      final local = File(a.posterLocalPath);
      if (await local.exists() && await local.length() > 0) {
        if (!mounted || !_sameSig(sig)) return;
        setState(() => _posterFile = local);
        return;
      }
    }

    if (a.posterKey.isNotEmpty) {
      final cached = await CloudImageCache.get(a.posterKey);
      if (!mounted || !_sameSig(sig)) return;
      if (cached != null) {
        setState(() => _posterFile = cached);
        return;
      }
    }

    // 兼容历史未带 posterKey 的视频：提取一帧关键帧并缓存在本机
    final extracted = await VideoPosterCache.getOrExtract(a);
    if (!mounted || !_sameSig(sig)) return;
    final dur = VideoPosterCache.durationOf(a);
    if (extracted != null || dur > 0) {
      setState(() {
        if (extracted != null) _posterFile = extracted;
        if (dur > 0) _probedDuration = dur;
      });
    }
  }

  bool _sameSig(String sig) {
    final a = widget.attachment;
    return sig == '${a.posterLocalPath}|${a.posterKey}|${a.key}|${a.localPath}';
  }

  int get _effectiveDuration => widget.attachment.duration > 0
      ? widget.attachment.duration
      : _probedDuration;

  String _metaText() {
    final parts = <String>['视频'];
    final dur = _effectiveDuration;
    if (dur > 0) parts.add(formatClock(dur));
    if (widget.attachment.size > 0) {
      parts.add(formatBytes(widget.attachment.size));
    }
    return parts.join(' · ');
  }

  Widget _posterPlaceholder({required bool dense}) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF1E293B), Color(0xFF334155)],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.movie_creation_outlined,
          size: dense ? 20 : 34,
          color: Colors.white.withValues(alpha: 0.22),
        ),
      ),
    );
  }

  Widget _buildPosterMedia(BuildContext context, {required int decodeWidth}) {
    final file = _posterFile;
    if (file == null) return _posterPlaceholder(dense: widget.dense);
    return Image.file(
      file,
      fit: BoxFit.cover,
      cacheWidth: decodeWidth,
      errorBuilder: (_, __, ___) => _posterPlaceholder(dense: widget.dense),
    );
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.attachment;
    final title = a.name.isEmpty ? '未命名视频' : a.name;
    final dur = _effectiveDuration;
    final durLabel = dur > 0 ? formatClock(dur) : '';
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final tap = widget.enabled
        ? (widget.onTap ?? () => openAttachment(context, a))
        : null;

    if (widget.dense) {
      final decodeW = (84 * dpr).round().clamp(120, 480);
      return Material(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          onTap: tap,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: Container(
            padding: const EdgeInsets.all(AppSpace.sm),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: AppColors.border),
            ),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                  child: SizedBox(
                    width: 84,
                    height: 50,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _buildPosterMedia(context, decodeWidth: decodeW),
                        ColoredBox(
                          color: Colors.black.withValues(alpha: 0.16),
                        ),
                        Center(
                          child: Container(
                            width: 26,
                            height: 26,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.54),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.55),
                                width: 1,
                              ),
                            ),
                            child: const Icon(
                              Icons.play_arrow_rounded,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        if (durLabel.isNotEmpty)
                          Positioned(
                            right: 4,
                            bottom: 3,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.72),
                                borderRadius: BorderRadius.circular(3),
                              ),
                              child: Text(
                                durLabel,
                                style: const TextStyle(
                                  fontSize: 9.5,
                                  height: 1.15,
                                  fontWeight: FontWeight.w500,
                                  color: Colors.white,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: AppSpace.sm + 2),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppText.label,
                          height: 1.35,
                          fontWeight: FontWeight.w500,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        _metaText(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppText.caption,
                          color: AppColors.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final decodeW = (440 * dpr).round().clamp(360, 1080);
    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Material(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(AppRadius.md),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: tap,
            borderRadius: BorderRadius.circular(AppRadius.md),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(color: AppColors.border),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AspectRatio(
                      aspectRatio: 16 / 9,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          _buildPosterMedia(context, decodeWidth: decodeW),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.black.withValues(alpha: 0.08),
                                  Colors.transparent,
                                  Colors.black.withValues(alpha: 0.42),
                                ],
                                stops: const [0.0, 0.45, 1.0],
                              ),
                            ),
                          ),
                          Center(
                            child: Container(
                              width: 52,
                              height: 52,
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.52),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.55),
                                  width: 1.4,
                                ),
                              ),
                              child: const Icon(
                                Icons.play_arrow_rounded,
                                size: 32,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          Positioned(
                            left: 10,
                            top: 10,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.50),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.videocam_rounded,
                                    size: 12,
                                    color: Colors.white,
                                  ),
                                  SizedBox(width: 3),
                                  Text(
                                    '视频',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      height: 1.1,
                                      fontWeight: FontWeight.w500,
                                      color: Colors.white,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (durLabel.isNotEmpty)
                            Positioned(
                              right: 10,
                              bottom: 8,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.68),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  durLabel,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    height: 1.1,
                                    fontWeight: FontWeight.w500,
                                    color: Colors.white,
                                    fontFeatures: [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpace.md,
                        vertical: AppSpace.sm + 1,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    height: 1.35,
                                    fontWeight: FontWeight.w500,
                                    color: AppColors.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _metaText(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppText.caption,
                                    color: AppColors.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: AppSpace.sm),
                          Icon(
                            Icons.play_circle_outline_rounded,
                            size: 19,
                            color: AppColors.primary,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 打开一个附件。
///
/// 统一走系统浏览器（externalApplication）：
/// - PDF 在 Chrome 里能直接预览；
/// - DOCX 会被下载，再由系统提示用 WPS / Word 打开。
/// 不在应用内做下载管理：那要 FileProvider、安装来源授权、逐机型适配，
/// 换来的体验提升很有限，出问题却很难排查。
Future<void> openAttachment(BuildContext context, Attachment a) async {
  if (a.isLink) {
    final uri = Uri.tryParse(a.url);
    if (uri == null) {
      _toast(context, '这个链接不完整');
      return;
    }
    var ok = false;
    try {
      ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      ok = false;
    }
    if (!ok && context.mounted) _toast(context, '打不开，检查一下手机里有没有浏览器');
    return;
  }

  // 视频走应用内流式播放（不先把上百 MB 整包下到临时目录再唤起第三方）
  if (a.isVideo) {
    final hasLocal = a.localPath.isNotEmpty && await File(a.localPath).exists();
    if (!hasLocal && a.key.isEmpty) {
      if (context.mounted) {
        _toast(context, '这个视频还没同步到云端，等联网后再试');
      }
      return;
    }
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => VideoPlayerPage(attachment: a)),
    );
    return;
  }

  // 同一个附件正在下载时忽略连点，避免重复唤起外部应用
  if (a.key.isNotEmpty && _attachmentInflight.containsKey(a.key)) {
    return;
  }

  // 文档走「先下到本地，再交给系统应用」。
  //
  // 原来直接把这个地址丢给浏览器：X浏览器这类国产浏览器一律当下载处理，
  // 还要用户再点一次「确定」，下下来的文件名是 att-xxxx（没有扩展名），
  // 孩子那边基本等于打不开。自己在 App 里下完再 open 才可控。
  final hasLocal = a.localPath.isNotEmpty && await File(a.localPath).exists();
  if (!hasLocal && a.key.isNotEmpty && context.mounted) {
    _toast(context, '正在下载…');
  }
  final local = await _localCopyOf(a);
  if (local != null) {
    final r = await OpenFilex.open(local);
    if (r.type == ResultType.done) return;
    if (context.mounted) {
      _toast(context, '手机里没有能打开 ${p.extension(local)} 的应用');
    }
    return;
  }

  // 本地拿不到（没同步过 / 网络失败）就退回浏览器，至少给条活路
  if (a.key.isEmpty) {
    if (context.mounted) {
      _toast(context, '这个附件还没同步到云端，等联网后再试');
    }
    return;
  }
  var ok = false;
  try {
    ok = await launchUrl(
      Uri.parse(CloudConfig.mediaUrl(a.key)),
      mode: LaunchMode.externalApplication,
    );
  } catch (_) {
    ok = false;
  }
  if (!ok && context.mounted) _toast(context, '打不开，检查一下网络或浏览器');
}

/// 拿到附件在本机的副本；拿不到返回 null。
///
/// 家长端自己发的附件本来就在本机（localPath），直接用它；
/// 孩子端只有云端 key，按 `cacheScope / keyHash / 原始文件名` 分目录存储：
/// 既保留人类可读文件名与扩展名（供系统应用识别），又杜绝不同作业同名文件互相覆盖。
Future<String?> _localCopyOf(Attachment a) async {
  if (a.localPath.isNotEmpty && await File(a.localPath).exists()) {
    return a.localPath;
  }
  if (a.key.isEmpty) return null;

  final existing = _attachmentInflight[a.key];
  if (existing != null) return existing;

  final fut = _downloadAttachmentCopy(a);
  _attachmentInflight[a.key] = fut;
  _downloadingAttachmentKeys.value = {
    ..._downloadingAttachmentKeys.value,
    a.key,
  };
  try {
    return await fut;
  } finally {
    _attachmentInflight.remove(a.key);
    final next = {..._downloadingAttachmentKeys.value}..remove(a.key);
    _downloadingAttachmentKeys.value = next;
  }
}

Future<String?> _downloadAttachmentCopy(Attachment a) async {
  try {
    final root = Directory(
      p.join(
        (await getTemporaryDirectory()).path,
        'att',
        CloudConfig.cacheScope,
      ),
    );
    if (!await root.exists()) await root.create(recursive: true);
    if (!_attachmentPruned) {
      _attachmentPruned = true;
      unawaited(_pruneAttachmentCache(root));
    }

    final slotDir = Directory(p.join(root.path, _keySlotHash(a.key)));
    if (!await slotDir.exists()) await slotDir.create(recursive: true);

    var name = a.name.trim().isEmpty ? p.basename(a.key) : a.name.trim();
    name = _sanitizeFilename(name);
    final keyExt = p.extension(a.key);
    if (p.extension(name).isEmpty && keyExt.isNotEmpty) name = '$name$keyExt';
    final target = File(p.join(slotDir.path, name));

    if (await target.exists()) {
      final len = await target.length();
      if (len > 0 && (a.size <= 0 || len == a.size)) {
        return target.path;
      }
    }

    final bytes = await CloudApi.instance.downloadImage(
      a.key,
      timeout: const Duration(minutes: 2),
    );
    if (bytes.isEmpty) return null;
    // 原子落盘：先写 .part 再改名，防止中途退出留下半截损坏文档
    final tmp = File('${target.path}.part');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(target.path);
    return target.path;
  } catch (_) {
    return null;
  }
}

String _sanitizeFilename(String raw) {
  final stripped = raw
      .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1F]'), '_')
      .replaceAll('..', '_')
      .trim();
  return stripped.isEmpty ? 'attachment' : stripped;
}

String _keySlotHash(String key) {
  var hash = 0x811c9dc5;
  for (final code in key.codeUnits) {
    hash ^= code;
    hash = (hash * 0x01000193) & 0xFFFFFFFF;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

/// 异步清理 60 天以上或超出 200MB 的历史附件缓存。
Future<void> _pruneAttachmentCache(Directory root) async {
  const maxBytes = 200 * 1024 * 1024;
  const maxAgeDays = 60;
  try {
    final now = DateTime.now();
    final entries = <(File, FileStat)>[];
    var total = 0;
    await for (final entity in root.list(recursive: true)) {
      if (entity is! File) continue;
      if (entity.path.endsWith('.part')) {
        unawaited(entity.delete().catchError((Object _) => entity));
        continue;
      }
      final stat = await entity.stat();
      entries.add((entity, stat));
      total += stat.size;
    }
    entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final e in entries) {
      final tooOld = now.difference(e.$2.modified).inDays > maxAgeDays;
      if (!tooOld && total <= maxBytes) break;
      total -= e.$2.size;
      try {
        await e.$1.delete();
      } catch (_) {}
    }
  } catch (_) {}
}

void _toast(BuildContext context, String msg) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(msg),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 2),
    ));
}

/// 附件行：纵向排列，间距统一。
class AttachmentList extends StatelessWidget {
  const AttachmentList({
    super.key,
    required this.attachments,
    this.dense = false,
    this.max,
    this.enabled = true,
  });

  final List<Attachment> attachments;
  final bool dense;

  /// 摘要卡里只露前 N 个，剩下的折成一行「还有 N 个」。
  final int? max;

  /// 见 [AttachmentCard.enabled]。
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    if (attachments.isEmpty) return const SizedBox.shrink();
    final limit = max ?? attachments.length;
    final shown = attachments.take(limit).toList();
    final rest = attachments.length - shown.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < shown.length; i++) ...[
          if (i > 0) const SizedBox(height: AppSpace.sm - 2),
          AttachmentCard(
            attachment: shown[i],
            dense: dense,
            enabled: enabled,
          ),
        ],
        if (rest > 0) ...[
          const SizedBox(height: AppSpace.sm - 2),
          Text(
            '还有 $rest 个附件',
            style: TextStyle(
              fontSize: AppText.caption,
              color: AppColors.textTertiary,
            ),
          ),
        ],
      ],
    );
  }
}
