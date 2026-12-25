import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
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
/// - 支持快退/快进 10 秒、倍速切换（0.75x–2.0x）、静音、自适应全屏、
///   播放中原生屏幕常亮与切后台自动暂停。
class VideoPlayerPage extends StatefulWidget {
  const VideoPlayerPage({super.key, required this.attachment});

  final Attachment attachment;

  @override
  State<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends State<VideoPlayerPage>
    with WidgetsBindingObserver {
  static const _speeds = [0.75, 1.0, 1.25, 1.5, 2.0];
  static const _wakelockChannel =
      MethodChannel('com.shuge.homework_app/wakelock');

  VideoPlayerController? _controller;
  int _initSeq = 0;
  bool _loading = true;
  String? _error;
  bool _showControls = true;
  bool _muted = false;
  bool _fullscreen = false;
  bool _landscapeLocked = false;
  double _speed = 1.0;
  double? _draggingMs;
  Timer? _hideTimer;

  bool _lastPlaying = false;
  bool _lastBuffering = false;
  bool _keepScreenOn = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ImmersiveOverlay.enter();
    unawaited(_initPlayer());
  }

  @override
  void dispose() {
    _initSeq++;
    WidgetsBinding.instance.removeObserver(this);
    ImmersiveOverlay.leave();
    _hideTimer?.cancel();
    unawaited(_setKeepScreenOn(false));
    _controller?.removeListener(_onControllerTick);
    _controller?.dispose();
    // 退出时无条件恢复系统默认方向与状态栏模式，绝不把平板锁死在横屏
    if (_fullscreen) {
      if (_landscapeLocked) {
        unawaited(SystemChrome.setPreferredOrientations(const []));
      }
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      applySystemOverlay();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      final c = _controller;
      if (c != null && c.value.isInitialized && c.value.isPlaying) {
        unawaited(c.pause());
        _hideTimer?.cancel();
        unawaited(_setKeepScreenOn(false));
        if (mounted && !_showControls) {
          setState(() => _showControls = true);
        }
      }
    }
  }

  Future<void> _setKeepScreenOn(bool enabled) async {
    if (_keepScreenOn == enabled) return;
    _keepScreenOn = enabled;
    if (!Platform.isAndroid) return;
    try {
      await _wakelockChannel.invokeMethod<void>('set', {'on': enabled});
    } catch (_) {
      // 旧壳/测试环境无通道时静默降级
    }
  }

  Future<void> _initPlayer() async {
    final seq = ++_initSeq;
    _hideTimer?.cancel();
    unawaited(_setKeepScreenOn(false));
    final prev = _controller;
    _controller = null;
    if (prev != null) {
      prev.removeListener(_onControllerTick);
      await prev.dispose();
    }
    if (!mounted || seq != _initSeq) return;

    setState(() {
      _loading = true;
      _error = null;
      _lastPlaying = false;
      _lastBuffering = false;
    });

    VideoPlayerController? ctrl;
    try {
      final a = widget.attachment;
      if (a.localPath.isNotEmpty && await File(a.localPath).exists()) {
        ctrl = VideoPlayerController.file(File(a.localPath));
      } else if (a.key.isNotEmpty) {
        // 先确保已拿到 COS 直链域名，减少 Cloudflare 隧道 302 跳转耗时
        await CloudApi.instance.loadStorageConfig();
        if (!mounted || seq != _initSeq) return;
        final url = CloudConfig.mediaUrl(a.key);
        ctrl = VideoPlayerController.networkUrl(Uri.parse(url));
      } else {
        throw StateError('视频尚未上传完成');
      }

      await ctrl.initialize();
      if (!mounted || seq != _initSeq) {
        await ctrl.dispose();
        return;
      }

      ctrl.addListener(_onControllerTick);
      await ctrl.setPlaybackSpeed(_speed);
      await ctrl.setVolume(_muted ? 0.0 : 1.0);
      await ctrl.play();
      if (!mounted || seq != _initSeq) {
        ctrl.removeListener(_onControllerTick);
        await ctrl.dispose();
        return;
      }

      _lastPlaying = ctrl.value.isPlaying;
      _lastBuffering = ctrl.value.isBuffering;
      unawaited(_setKeepScreenOn(_lastPlaying));

      setState(() {
        _controller = ctrl;
        _loading = false;
        _showControls = true;
      });
      _scheduleAutoHide();
    } catch (e) {
      if (ctrl != null) {
        ctrl.removeListener(_onControllerTick);
        unawaited(ctrl.dispose());
      }
      if (!mounted || seq != _initSeq) return;
      setState(() {
        _loading = false;
        _error = '视频加载失败，请检查网络或尝试外部播放器打开';
      });
      debugPrint('[VIDEO] init failed: $e');
    }
  }

  /// 只在离散状态跳变（出错 / 播停切换 / 缓冲态切换 / 播完）时触发外层重建；
  /// 进度条和当前秒数改由局部 `ValueListenableBuilder` 驱动，彻底消除播放期每帧整页重建。
  void _onControllerTick() {
    if (!mounted) return;
    final c = _controller;
    if (c == null) return;
    final v = c.value;
    if (v.hasError && _error == null) {
      unawaited(_setKeepScreenOn(false));
      setState(() => _error = '播放出错：${v.errorDescription ?? '无法解码该视频'}');
      return;
    }

    final playing = v.isPlaying;
    final buffering = v.isBuffering;
    var needRebuild = false;

    if (playing != _lastPlaying) {
      _lastPlaying = playing;
      unawaited(_setKeepScreenOn(playing));
      needRebuild = true;
    }
    if (buffering != _lastBuffering) {
      _lastBuffering = buffering;
      needRebuild = true;
    }
    // 播完后把控制栏亮出来方便重播
    if (v.duration > Duration.zero &&
        v.position >= v.duration &&
        !playing &&
        !_showControls) {
      _showControls = true;
      needRebuild = true;
    }

    if (needRebuild) setState(() {});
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
    final aspect = _controller?.value.aspectRatio ?? (16 / 9);
    // 只有横屏/方形视频全屏时才强制横屏，避免 9:16 竖拍作业视频被缩成中间一条细带
    final shouldRotate = next && aspect >= 1.0;
    setState(() {
      _fullscreen = next;
      _landscapeLocked = shouldRotate;
    });
    if (next) {
      if (shouldRotate) {
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      }
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations(const []);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      applySystemOverlay();
    }
    _scheduleAutoHide();
  }

  Future<void> _openExternally() async {
    final a = widget.attachment;
    if (a.localPath.isNotEmpty && await File(a.localPath).exists()) {
      final r = await OpenFilex.open(a.localPath);
      if (r.type == ResultType.done) return;
    }
    final key = a.key;
    if (key.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法调用外部播放器')),
      );
      return;
    }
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
    final hasExternal =
        widget.attachment.key.isNotEmpty || widget.attachment.localPath.isNotEmpty;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: Colors.black,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
      child: PopScope(
        canPop: !_fullscreen,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _fullscreen) {
            unawaited(_toggleFullscreen());
          }
        },
        child: Scaffold(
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
                              style:
                                  TextStyle(color: Colors.white70, fontSize: 13),
                            ),
                          ],
                        )
                      : _error != null
                          ? _buildError(hasExternal: hasExternal)
                          : initialized
                              ? AspectRatio(
                                  aspectRatio:
                                      v.aspectRatio > 0 ? v.aspectRatio : 16 / 9,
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
                              onPressed: () {
                                if (_fullscreen) {
                                  unawaited(_toggleFullscreen());
                                } else {
                                  Navigator.of(context).pop();
                                }
                              },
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
                            if (hasExternal)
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

                // 中央大播放 / 快进快退按钮（缓冲中让出中央，避免与转圈重叠）
                if (initialized && !v.isBuffering)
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

                // 底部进度条与倍速 / 静音 / 全屏控制：仅进度条行局部订阅播放刻度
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
                              if (_showControls)
                                ValueListenableBuilder<VideoPlayerValue>(
                                  valueListenable: c!,
                                  builder: (context, val, _) {
                                    final durMs = val.duration.inMilliseconds;
                                    final maxMs = durMs > 0 ? durMs : 1;
                                    final posMs = (_draggingMs?.round() ??
                                            val.position.inMilliseconds)
                                        .clamp(0, maxMs);
                                    var bufferedMs = 0;
                                    for (final range in val.buffered) {
                                      final end = range.end.inMilliseconds;
                                      if (end > bufferedMs) bufferedMs = end;
                                    }
                                    bufferedMs = bufferedMs.clamp(0, maxMs);

                                    return Row(
                                      children: [
                                        Text(
                                          formatClock(posMs ~/ 1000),
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 12,
                                            fontFeatures: [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                        Expanded(
                                          child: SliderTheme(
                                            data: SliderTheme.of(context)
                                                .copyWith(
                                              trackHeight: 3,
                                              thumbShape:
                                                  const RoundSliderThumbShape(
                                                enabledThumbRadius: 6,
                                              ),
                                              overlayShape:
                                                  const RoundSliderOverlayShape(
                                                overlayRadius: 14,
                                              ),
                                              activeTrackColor:
                                                  AppColors.primary,
                                              secondaryActiveTrackColor:
                                                  Colors.white38,
                                              inactiveTrackColor:
                                                  Colors.white24,
                                              thumbColor: Colors.white,
                                            ),
                                            child: Slider(
                                              value: durMs > 0
                                                  ? posMs.toDouble()
                                                  : 0,
                                              secondaryTrackValue: durMs > 0
                                                  ? bufferedMs.toDouble()
                                                  : 0,
                                              min: 0,
                                              max: maxMs.toDouble(),
                                              onChangeStart: (val) {
                                                _hideTimer?.cancel();
                                                setState(
                                                    () => _draggingMs = val);
                                              },
                                              onChanged: (val) {
                                                setState(
                                                    () => _draggingMs = val);
                                              },
                                              onChangeEnd: (val) async {
                                                await c.seekTo(
                                                  Duration(
                                                    milliseconds: val.round(),
                                                  ),
                                                );
                                                if (!mounted) return;
                                                setState(
                                                    () => _draggingMs = null);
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
                                            fontFeatures: [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ],
                                    );
                                  },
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
                                        vertical: 8,
                                      ),
                                      minimumSize: const Size(44, 40),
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
                                    tooltip: _fullscreen ? '退出全屏' : '全屏播放',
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

  Widget _buildError({required bool hasExternal}) {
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
              if (hasExternal)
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
