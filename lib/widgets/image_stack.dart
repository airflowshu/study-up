import 'package:flutter/material.dart';

import '../core/motion.dart';
import '../core/theme.dart';
import 'image_grid.dart';

/// 多图折叠预览（微信式）：默认叠成一小摞，右下角「展开 N」。
/// 点图直接全屏逐张看，点「展开 N」才在原地铺成网格。
///
/// 单图时不做折叠，就是一张缩略图 —— 免得只有一张图也顶着个「展开 1」。
class StackedImages extends StatefulWidget {
  const StackedImages({
    super.key,
    required this.images,
    this.tile = 84,
    this.maxColumns = 5,
    this.imageNumbers,
    this.onTapImage,
  });

  final List<String> images;
  final double tile;

  /// 展开后网格最多几列
  final int maxColumns;

  /// 富文本多图块传入的全局 1-based 序号
  final List<int>? imageNumbers;

  /// 富文本多图块传入的点击回调（打开完整作业画廊）
  final void Function(int index)? onTapImage;

  @override
  State<StackedImages> createState() => _StackedImagesState();
}

class _StackedImagesState extends State<StackedImages> {
  bool _expanded = false;
  bool _hasToggled = false;

  void _toggleExpanded(bool next) {
    setState(() {
      _hasToggled = true;
      _expanded = next;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.images.isEmpty) return const SizedBox.shrink();
    final showExpanded = _expanded && widget.images.length > 1;
    final content = showExpanded ? _expandedGrid() : _collapsed(context);
    // 列表首屏挂载不挂 RevealOnMount（省掉每张卡片独立 ticker）；
    // 仅用户主动点展开/收起切换版面时轻淡入 170ms。
    if (!_hasToggled) return content;
    return RevealOnMount(
      key: ValueKey(showExpanded),
      duration: AppMotion.quick,
      offsetY: 0,
      scaleFrom: 0.97,
      child: content,
    );
  }

  // ---------------- 折叠态 ----------------

  Widget _collapsed(BuildContext context) {
    final images = widget.images;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    if (images.length == 1) {
      return _thumbTile(0, widget.tile, dpr);
    }

    final depth = images.length >= 3 ? 3 : 2;
    final step = (widget.tile * 0.07).clamp(3.0, 8.0);
    final total = widget.tile + step * (depth - 1);

    return SizedBox(
      width: total,
      height: total,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 后面的纸片从深到浅铺，露出右下两条边
          for (var i = depth - 1; i >= 1; i--)
            Positioned(
              left: step * i,
              top: step * i,
              child: Container(
                width: widget.tile,
                height: widget.tile,
                decoration: BoxDecoration(
                  color: AppColors.card,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(color: AppColors.border),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x0F000000),
                      blurRadius: 3,
                      offset: Offset(0, 1),
                    ),
                  ],
                ),
              ),
            ),
          Positioned(
            left: 0,
            top: 0,
            width: widget.tile,
            height: widget.tile,
            child: Stack(
              children: [
                Positioned.fill(child: _thumbTile(0, widget.tile, dpr)),
                Positioned(
                  right: 4,
                  bottom: 4,
                  child: _expandBadge(images.length),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _thumbTile(int index, double size, double dpr) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => widget.onTapImage != null
          ? widget.onTapImage!(index)
          : openImageViewer(context, widget.images, index),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: SizedBox(
          width: size,
          height: size,
          child: buildImageRef(
            widget.images[index],
            thumbWidth: (size * dpr).round().clamp(64, 1024),
          ),
        ),
      ),
    );
  }

  Widget _expandBadge(int count) {
    return Semantics(
      button: true,
      label: '展开 $count 张图片',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _toggleExpanded(true),
        child: Padding(
          padding: const EdgeInsets.only(left: 8, top: 8),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xD91A1D26),
              borderRadius: BorderRadius.circular(AppRadius.xs),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  '展开',
                  style: TextStyle(
                    fontSize: 10,
                    color: Colors.white,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(width: 2),
                Text(
                  '$count',
                  style: const TextStyle(
                    fontSize: 10,
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------------- 展开态 ----------------

  Widget _expandedGrid() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ImageGrid(
          images: widget.images,
          maxColumns: widget.maxColumns,
          imageNumbers: widget.imageNumbers,
          onTapImage: widget.onTapImage,
        ),
        const SizedBox(height: 4),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _toggleExpanded(false),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.unfold_less,
                    size: 13, color: AppColors.textSecondary),
                const SizedBox(width: 3),
                Text(
                  '收起',
                  style: TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
