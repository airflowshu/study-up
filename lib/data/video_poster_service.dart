import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'cloud/cloud_config.dart';

const MethodChannel _mediaChannel = MethodChannel('com.shuge.homework_app/media');

/// 本地视频元数据与首帧封面提取结果。
class VideoPreviewResult {
  const VideoPreviewResult({
    this.duration = 0,
    this.posterPath = '',
  });

  final int duration;
  final String posterPath;
}

/// 从本地视频提取时长与首帧 JPEG 封面（通过 Android 原生 MediaMetadataRetriever）。
/// 非 Android 平台或提取失败时静默降级返回空结果，绝不阻断添加视频流程。
Future<VideoPreviewResult> extractLocalVideoPreview(
  String videoPath, {
  required String outputPath,
  int maxWidth = 640,
}) async {
  if (!Platform.isAndroid || videoPath.isEmpty) {
    return const VideoPreviewResult();
  }
  try {
    final res = await _mediaChannel.invokeMethod<Map<Object?, Object?>>(
      'extractVideoPreview',
      {
        'source': videoPath,
        'isUrl': false,
        'outputPath': outputPath,
        'maxWidth': maxWidth,
      },
    );
    if (res == null) return const VideoPreviewResult();
    final duration = (res['duration'] as num?)?.toInt() ?? 0;
    final posterPath = (res['posterPath'] as String?) ?? '';
    return VideoPreviewResult(
      duration: duration > 0 ? duration : 0,
      posterPath: posterPath,
    );
  } catch (_) {
    return const VideoPreviewResult();
  }
}

/// 历史无 `posterKey` 视频的按需首帧封面磁盘缓存。
///
/// 新上传的视频会自带 `posterKey`（直接走 [CloudImageCache]）；对于老版本已发布的视频，
/// 在卡片首次展示时通过 Android 原生 `MediaMetadataRetriever` 抓一帧关键帧落盘缓存，
/// 之后永久复用，不再重复消耗网络流量。
class VideoPosterCache {
  VideoPosterCache._();

  static Directory? _dir;
  static Future<Directory>? _dirFuture;
  static final Map<String, File> _memIndex = {};
  static final Map<String, int> _durations = {};
  static final Map<String, Future<File?>> _inflight = {};
  static final Set<String> _failed = {};

  static const int _maxBytes = 50 * 1024 * 1024;
  static const int _maxAgeDays = 60;

  static String cacheIdOf(Attachment a) {
    if (a.key.isNotEmpty) return 'k:${a.key}';
    if (a.localPath.isNotEmpty) return 'l:${a.localPath}';
    return '';
  }

  /// 同步命中内存索引，滚动列表首帧不闪占位。
  static File? peek(Attachment a) {
    final id = cacheIdOf(a);
    if (id.isEmpty) return null;
    return _memIndex[id];
  }

  /// 若顺带探测到了历史视频的时长（秒），返回正整数；否则 0。
  static int durationOf(Attachment a) {
    final id = cacheIdOf(a);
    if (id.isEmpty) return 0;
    return _durations[id] ?? 0;
  }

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
    final d = Directory(
      p.join(tmp.path, 'video_posters', CloudConfig.cacheScope),
    );
    if (!await d.exists()) await d.create(recursive: true);
    _dir = d;
    unawaited(_prune(d));
    return d;
  }

  static String _hash(String input) {
    var h1 = 0x811c9dc5;
    var h2 = 0x9e3779b9;
    for (final code in input.codeUnits) {
      h1 = ((h1 ^ code) * 0x01000193) & 0xFFFFFFFF;
      h2 = ((h2 ^ (code * 31)) * 0x85ebca6b) & 0xFFFFFFFF;
    }
    return '${h1.toRadixString(16).padLeft(8, '0')}'
        '${h2.toRadixString(16).padLeft(8, '0')}';
  }

  static Future<File?> getOrExtract(Attachment a) async {
    if (!Platform.isAndroid || !a.isVideo) return null;
    final id = cacheIdOf(a);
    if (id.isEmpty || _failed.contains(id)) return null;

    final mem = _memIndex[id];
    if (mem != null) return mem;

    final d = await _ensureDir();
    final target = File(p.join(d.path, '${_hash(id)}.jpg'));
    if (await target.exists() && await target.length() > 0) {
      _memIndex[id] = target;
      return target;
    }

    final running = _inflight[id];
    if (running != null) return running;

    final fut = _extract(a, id, target);
    _inflight[id] = fut;
    try {
      return await fut;
    } finally {
      _inflight.remove(id);
    }
  }

  static Future<File?> _extract(Attachment a, String id, File target) async {
    try {
      final hasLocal = a.localPath.isNotEmpty && await File(a.localPath).exists();
      if (hasLocal) {
        final f = await _invokeExtract(a.localPath, false, target.path, id);
        if (f != null) return f;
      }
      if (a.key.isNotEmpty) {
        final primary = CloudConfig.mediaUrl(a.key);
        final f = await _invokeExtract(primary, true, target.path, id);
        if (f != null) return f;
        final fallback = CloudConfig.imageUrl(a.key);
        if (fallback != primary) {
          final f2 = await _invokeExtract(fallback, true, target.path, id);
          if (f2 != null) return f2;
        }
      }
      _failed.add(id);
      return null;
    } catch (_) {
      _failed.add(id);
      return null;
    }
  }

  static Future<File?> _invokeExtract(
    String source,
    bool isUrl,
    String outputPath,
    String cacheId,
  ) async {
    final res = await _mediaChannel.invokeMethod<Map<Object?, Object?>>(
      'extractVideoPreview',
      {
        'source': source,
        'isUrl': isUrl,
        'outputPath': outputPath,
        'maxWidth': 640,
      },
    );
    if (res == null) return null;
    final dur = (res['duration'] as num?)?.toInt() ?? 0;
    if (dur > 0) _durations[cacheId] = dur;
    final path = (res['posterPath'] as String?) ?? '';
    if (path.isEmpty) return null;
    final file = File(path);
    if (await file.exists() && await file.length() > 0) {
      _memIndex[cacheId] = file;
      return file;
    }
    return null;
  }

  static Future<void> _prune(Directory d) async {
    try {
      final now = DateTime.now();
      final entries = <(File, FileStat)>[];
      var total = 0;
      await for (final entity in d.list()) {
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
        final tooOld = now.difference(e.$2.modified).inDays > _maxAgeDays;
        if (!tooOld && total <= _maxBytes) break;
        total -= e.$2.size;
        try {
          await e.$1.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }
}
