import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

import '../core/theme.dart';
import '../core/utils.dart';
import '../data/cloud/cloud_api.dart';
import '../data/cloud/cloud_config.dart';
import '../models/models.dart';

/// 应用内作业视频播放页。
///
/// - 家长端有本地原文件时直接播本地，零流量；
/// - 孩子端先拉取 COS 直链前缀，再交由底层 Android Media3 / ExoPlayer 按 Range
///   分段流式播放，不用等几十 MB 全部下完就能秒开、任意拖动进度。
/// - 支持快退/快进 10 秒、倍速切换（0.75x–2.0x）、静音、横屏全屏与外部播放器兜底。
class VideoPlayerPage extends StatefulWidget {
  const VideoPlayerPage({super.key, required this.attachment});

  final Attachment attachment;

  @override
  State<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends State<VideoPlayerPage> {
  static const _speeds = [0.75, 1.0, 1.25, 1.5, 2.0];

  VideoPlayerController? _controller;
  bool _loading = true;
  String? _error;
  bool _showControls = true;
  bool _muted = false;
  bool _fullscreen = false;
  double _speed = 1.0;
  double? _draggingMs;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_initPlayer());
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _controller?.removeListener(_onControllerTick);
    _controller?.dispose();
    // 退出时无条件恢复系统默认方向与状态栏模式，绝不把平板锁死在横屏
    if (_fullscreen) {
      unawaited(SystemChrome.setPreferredOrientations(const []));
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    super.dispose();
  }

  Future<void> _initPlayer() async {
    _hideTimer?.cancel();
    final prev = _controller;
    _controller = null;
    if (prev != null) {
      prev.removeListener(_onControllerTick);
      await prev.dispose();
    }

    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    try {
      final a = widget.attachment;
      VideoPlayerController ctrl;
      if (a.localPath.isNotEmpty && File(a.localPath).existsSync()) {
        ctrl = VideoPlayerController.file(File(a.localPath));
      } else if (a.key.isNotEmpty) {
        // 先确保已拿到 COS 直链域名，减少 Cloudflare 隧道 302 跳转耗时
        await CloudApi.instance.loadStorageConfig();
        final url = CloudConfig.mediaUrl(a.key);
        ctrl = VideoPlayerController.networkUrl(Uri.parse(url));
      } else {
        throw StateError('视频尚未上传完成');
      }

      await ctrl.initialize();
      if (!mounted) {
        await ctrl.dispose();
        return;
      }

      ctrl.addListener(_onControllerTick);
      await ctrl.setPlaybackSpeed(_speed);
      await ctrl.setVolume(_muted ? 0.0 : 1.0);
      await ctrl.play();

      setState(() {
        _controller = ctrl;
        _loading = false;
        _showControls = true;
      });
      _scheduleAutoHide();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '视频加载失败，请检查网络或尝试外部播放器打开';
      });
      debugPrint('[VIDEO] init failed: $e');
    }
  }

  void _onControllerTick() {
    if (!mounted) return;
    final c = _controller;
    if (c == null) return;
    final v = c.value;
    if (v.hasError && _error == null) {
      setState(() => _error = '播放出错：${v.errorDescription ?? '无法解码该视频'}');
      return;
    }
    // 播完后把控制栏亮出来方便重播
    if (v.duration > Duration.zero &&
        v.position >= v.duration &&
        !v.isPlaying &&
        !_showControls) {
      _showControls = true;
    }
    setState(() {});
  }

  void _scheduleAutoHide() {
    _hideTimer?.cancel();
    final c = _controller;
    if (c == null || !c.value.isPlaying) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted) return;
      if (_controller?.value.isPlaying == true && _draggingMs == null) {
        setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _showControls = !_showControls);
    if (_showControls) {
      _scheduleAutoHide();
    } else {
      _hideTimer?.cancel();
    }
  }

  Future<void> _togglePlay() async {
    final c = _controller;
    if (c == null) return;
    final v = c.value;
    if (v.isPlaying) {
      await c.pause();
      _hideTimer?.cancel();
      if (mounted) setState(() => _showControls = true);
    } else {
      if (v.duration > Duration.zero && v.position >= v.duration) {
        await c.seekTo(Duration.zero);
      }
      await c.play();
      _scheduleAutoHide();
    }
  }

  Future<void> _seekRelative(int deltaSec) async {
    final c = _controller;
    if (c == null) return;
    final dur = c.value.duration;
    if (dur <= Duration.zero) return;
    final nextMs =
        (c.value.position.inMilliseconds + deltaSec * 1000).clamp(0, dur.inMilliseconds);
    await c.seekTo(Duration(milliseconds: nextMs));
    _scheduleAutoHide();
  }

  Future<void> _cycleSpeed() async {
    final c = _controller;
    if (c == null) return;
    final idx = _speeds.indexOf(_speed);
    final next = _speeds[(idx + 1) % _speeds.length];
    await c.setPlaybackSpeed(next);
    if (!mounted) return;
    setState(() => _speed = next);
    _scheduleAutoHide();
  }

  Future<void> _toggleMute() async {
    final c = _controller;
    if (c == null) return;
    final next = !_muted;
    await c.setVolume(next ? 0.0 : 1.0);
    if (!mounted) return;
    setState(() => _muted = next);
    _scheduleAutoHide();
  }

  Future<void> _toggleFullscreen() async {
    final next = !_fullscreen;
    setState(() => _fullscreen = next);
    if (next) {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations(const []);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    _scheduleAutoHide();
  }

  Future<void> _openExternally() async {
    final key = widget.attachment.key;
    if (key.isEmpty) return;
    await CloudApi.instance.loadStorageConfig();
    final uri = Uri.parse(CloudConfig.mediaUrl(key));
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法调用外部播放器')),
      );
    }
  }

  String _speedLabel(double s) {
    if (s == 1.0) return '1x';
    if (s == 2.0) return '2x';
    return '${s}x';
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    final v = c?.value;
    final initialized = v != null && v.isInitialized;
    final durMs = initialized ? v.duration.inMilliseconds : 0;
    final posMs = initialized
        ? (_draggingMs?.round() ?? v.position.inMilliseconds).clamp(0, durMs > 0 ? durMs : 1)
        : 0;

    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: initialized ? _toggleControls : null,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 视频画面
            Center(
              child: _loading
                  ? const Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(color: Colors.white),
                        SizedBox(height: 14),
                        Text(
                          '正在加载视频…',
                          style: TextStyle(color: Colors.white70, fontSize: 13),
                        ),
                      ],
                    )
                  : _error != null
                      ? _buildError()
                      : initialized
                          ? AspectRatio(
                              aspectRatio: v.aspectRatio > 0 ? v.aspectRatio : 16 / 9,
                              child: VideoPlayer(c!),
                            )
                          : const SizedBox.shrink(),
            ),

            // 缓冲圈（拖动进度条或网络波动时显示）
            if (initialized && v.isBuffering)
              const Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),

            // 顶部控制栏（始终在加载/出错时保留返回按钮，播放时跟随显隐）
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: IgnorePointer(
                ignoring: initialized && !_showControls,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 180),
                  opacity: (!initialized || _showControls) ? 1.0 : 0.0,
                  child: Container(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0xB8000000), Colors.transparent],
                      ),
                    ),
                    padding: EdgeInsets.fromLTRB(
                      8,
                      MediaQuery.paddingOf(context).top + 6,
                      8,
                      16,
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: '返回',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(
                            Icons.arrow_back_rounded,
                            color: Colors.white,
                          ),
                        ),
                        Expanded(
                          child: Text(
                            widget.attachment.name.isEmpty
                                ? '作业视频'
                                : widget.attachment.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        if (widget.attachment.key.isNotEmpty)
                          IconButton(
                            tooltip: '用外部应用打开',
                            onPressed: _openExternally,
                            icon: const Icon(
                              Icons.open_in_new_rounded,
                              color: Colors.white70,
                              size: 20,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

            // 中央大播放 / 快进快退按钮
            if (initialized)
              IgnorePointer(
                ignoring: !_showControls,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 180),
                  opacity: _showControls ? 1.0 : 0.0,
                  child: Center(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _roundControl(
                          icon: Icons.replay_10_rounded,
                          size: 26,
                          onTap: () => _seekRelative(-10),
                        ),
                        const SizedBox(width: 28),
                        _roundControl(
                          icon: v.isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          size: 38,
                          diameter: 64,
                          onTap: _togglePlay,
                        ),
                        const SizedBox(width: 28),
                        _roundControl(
                          icon: Icons.forward_10_rounded,
                          size: 26,
                          onTap: () => _seekRelative(10),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

            // 底部进度条与倍速 / 静音 / 全屏控制
            if (initialized)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: IgnorePointer(
                  ignoring: !_showControls,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 180),
                    opacity: _showControls ? 1.0 : 0.0,
                    child: Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [Color(0xC8000000), Colors.transparent],
                        ),
                      ),
                      padding: EdgeInsets.fromLTRB(
                        16,
                        18,
                        16,
                        MediaQuery.paddingOf(context).bottom + 12,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Text(
                                formatClock(posMs ~/ 1000),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                              Expanded(
                                child: SliderTheme(
                                  data: SliderTheme.of(context).copyWith(
                                    trackHeight: 3,
                                    thumbShape: const RoundSliderThumbShape(
                                      enabledThumbRadius: 6,
                                    ),
                                    overlayShape: const RoundSliderOverlayShape(
                                      overlayRadius: 14,
                                    ),
                                    activeTrackColor: AppColors.primary,
                                    inactiveTrackColor: Colors.white24,
                                    thumbColor: Colors.white,
                                  ),
                                  child: Slider(
                                    value: durMs > 0 ? posMs.toDouble() : 0,
                                    min: 0,
                                    max: durMs > 0 ? durMs.toDouble() : 1,
                                    onChangeStart: (val) {
                                      _hideTimer?.cancel();
                                      setState(() => _draggingMs = val);
                                    },
                                    onChanged: (val) {
                                      setState(() => _draggingMs = val);
                                    },
                                    onChangeEnd: (val) async {
                                      await c!.seekTo(
                                        Duration(milliseconds: val.round()),
                                      );
                                      if (!mounted) return;
                                      setState(() => _draggingMs = null);
                                      _scheduleAutoHide();
                                    },
                                  ),
                                ),
                              ),
                              Text(
                                formatClock(durMs ~/ 1000),
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                            ],
                          ),
                          Row(
                            children: [
                              IconButton(
                                tooltip: v.isPlaying ? '暂停' : '播放',
                                onPressed: _togglePlay,
                                icon: Icon(
                                  v.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  color: Colors.white,
                                ),
                              ),
                              IconButton(
                                tooltip: _muted ? '取消静音' : '静音',
                                onPressed: _toggleMute,
                                icon: Icon(
                                  _muted
                                      ? Icons.volume_off_rounded
                                      : Icons.volume_up_rounded,
                                  color: Colors.white70,
                                  size: 21,
                                ),
                              ),
                              const Spacer(),
                              TextButton(
                                onPressed: _cycleSpeed,
                                style: TextButton.styleFrom(
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                  minimumSize: Size.zero,
                                ),
                                child: Text(
                                  _speedLabel(_speed),
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: _fullscreen ? '退出全屏' : '横屏全屏',
                                onPressed: _toggleFullscreen,
                                icon: Icon(
                                  _fullscreen
                                      ? Icons.fullscreen_exit_rounded
                                      : Icons.fullscreen_rounded,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _roundControl({
    required IconData icon,
    required double size,
    required VoidCallback onTap,
    double diameter = 48,
  }) {
    return Material(
      color: const Color(0x88000000),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: diameter,
          height: diameter,
          child: Icon(icon, color: Colors.white, size: size),
        ),
      ),
    );
  }

  Widget _buildError() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline_rounded, color: Colors.white70, size: 42),
          const SizedBox(height: 12),
          Text(
            _error ?? '播放失败',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 14, height: 1.5),
          ),
          const SizedBox(height: 18),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              FilledButton.icon(
                onPressed: _initPlayer,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('重试'),
              ),
              if (widget.attachment.key.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: _openExternally,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white38),
                  ),
                  icon: const Icon(Icons.open_in_new_rounded, size: 17),
                  label: const Text('外部打开'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
