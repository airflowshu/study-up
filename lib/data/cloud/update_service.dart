import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import 'cloud_api.dart';

/// 云端发布的一条版本记录。
class AppRelease {
  const AppRelease({
    required this.versionName,
    required this.versionCode,
    required this.downloadUrl,
    required this.changelog,
    required this.forceUpdate,
    this.sha256 = '',
  });

  final String versionName;
  final int versionCode;
  final String downloadUrl;
  final String changelog;

  /// true 时弹窗不可关闭，必须去更新。
  final bool forceUpdate;

  /// 可选：云端登记的 APK SHA-256（为空时仍会读取下载响应头里的 `X-Apk-Sha256`）。
  final String sha256;

  /// 下载地址是不是「文件列表页」而不是 APK 本体。
  ///
  /// NAS 分享出来的链接（飞牛 /s/xxx、各类网盘）返回的是 HTML 页面，
  /// 用户得在页面里再点一次文件名才真正开始下载。界面需要提前说清楚，
  /// 否则点了「立即更新」跳到一个文件列表，用户会以为下错了。
  bool get isDownloadPage {
    final path = downloadUrl.split('?').first.split('#').first.toLowerCase();
    return !path.endsWith('.apk');
  }

  factory AppRelease.fromRow(Map<String, dynamic> r) {
    final name = (r['version_name'] ?? '') as String;
    final code = (r['version_code'] as num?)?.toInt() ?? 0;
    // download_url 支持 {version} / {version_code} 占位符。
    //
    // 发布目录固定时（比如 NAS 上按 homework-1.0.1.apk 命名），表里存模板
    // `https://nas/app/homework-{version}.apk` 即可：每个版本只改 version_name，
    // 不用每次手工拼地址。填完整 URL 也照样能用，不做强制。
    final raw = (r['download_url'] ?? '') as String;
    final url = raw
        .replaceAll('{version}', name)
        .replaceAll('{version_code}', '$code');
    return AppRelease(
      versionName: name,
      versionCode: code,
      downloadUrl: url,
      changelog: (r['changelog'] ?? '') as String,
      forceUpdate: (r['force_update'] ?? false) == true,
      sha256: (r['sha256'] ?? '') as String,
    );
  }
}

/// 检查结果。区分「没有新版」和「查不到」——前者可以静默，
/// 后者要能告诉用户「检查失败」而不是骗他说已是最新。
enum UpdateCheckResult { upToDate, available, failed }

/// 应用内直连下载与安装流程状态。
enum UpdateDownloadPhase {
  idle,
  downloading,
  verifying,
  ready,
  needPermission,
  signatureMismatch,
  failed,
}

/// 应用内下载实时快照，供更新弹窗局部刷新进度条与提示，不惊动全局监听者。
class UpdateDownloadState {
  const UpdateDownloadState({
    required this.phase,
    this.versionCode = 0,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.bytesPerSecond = 0,
    this.filePath = '',
    this.errorMessage = '',
  });

  const UpdateDownloadState.idle() : this(phase: UpdateDownloadPhase.idle);

  final UpdateDownloadPhase phase;
  final int versionCode;
  final int receivedBytes;
  final int totalBytes;
  final int bytesPerSecond;
  final String filePath;
  final String errorMessage;

  /// 下载比例（0.0 ~ 1.0）；未知总大小时返回 null，让进度条显示不确定态。
  double? get progress =>
      totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : null;

  bool get isBusy =>
      phase == UpdateDownloadPhase.downloading ||
      phase == UpdateDownloadPhase.verifying;
}

/// 解析 `Content-Range: bytes start-end/total`。格式不合或 total 未知返回 null。
@visibleForTesting
({int start, int end, int total})? parseContentRange(String? header) {
  if (header == null || header.isEmpty) return null;
  final m = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)$', caseSensitive: false)
      .firstMatch(header.trim());
  if (m == null) return null;
  final start = int.tryParse(m.group(1)!);
  final end = int.tryParse(m.group(2)!);
  final total = int.tryParse(m.group(3)!);
  if (start == null || end == null || total == null) return null;
  if (start > end || end >= total) return null;
  return (start: start, end: end, total: total);
}

/// 版本检查、应用内直连下载（含断点续传与完整性/签名预校验）与安装引导。
class UpdateService extends ChangeNotifier {
  UpdateService._();
  static final UpdateService instance = UpdateService._();

  static const _updaterChannel = MethodChannel('com.shuge.homework_app/updater');
  static const _autoCheckInterval = Duration(hours: 6);
  static const _connectTimeout = Duration(seconds: 20);
  static const _chunkTimeout = Duration(seconds: 30);
  static const _maxResumeRetries = 3;

  String _currentVersion = '';
  int _currentVersionCode = 0;
  bool _loaded = false;
  Future<void>? _loadInFlight;

  /// 云端查到的新版本，null 表示没有可更新的版本。
  AppRelease? available;

  /// 上次自动检查的时间。启动检查用它做节流。
  DateTime? lastChecked;

  /// 应用内下载与安装的细粒度状态，由更新弹窗直接订阅。
  final ValueNotifier<UpdateDownloadState> downloadState =
      ValueNotifier<UpdateDownloadState>(const UpdateDownloadState.idle());

  int _downloadGen = 0;
  http.Client? _activeClient;

  String get currentVersion => _loaded ? _currentVersion : '—';
  int get currentVersionCode => _currentVersionCode;

  /// 是否支持在 App 内直连下载并拉起系统安装器（目前仅 Android 原生支持）。
  bool get supportsInAppInstall => !kIsWeb && Platform.isAndroid;

  /// 读取本机安装包信息。必须在检查之前调用一次。
  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    final inFlight = _loadInFlight;
    if (inFlight != null) return inFlight;
    final fut = _loadInner().whenComplete(() => _loadInFlight = null);
    _loadInFlight = fut;
    return fut;
  }

  Future<void> _loadInner() async {
    try {
      final info = await PackageInfo.fromPlatform();
      _currentVersion = info.version;
      _currentVersionCode = int.tryParse(info.buildNumber) ?? 0;
    } catch (_) {
      // 个别机型/模拟器取不到包信息，退化成「未知版本」，
      // 不能因此让整个更新功能失效。
      _currentVersion = '';
      _currentVersionCode = 0;
    }
    _loaded = true;
    notifyListeners();
    if (supportsInAppInstall && _currentVersionCode > 0) {
      unawaited(cleanupStaleApks());
    }
  }

  /// 拉云端最新版本并和本机比对。
  ///
  /// 排序规则：同一平台取 version_code 最大的一条上架记录。
  /// 用 build number 而不是 version_name 比较——字符串比较会在
  /// "1.10.0" 和 "1.9.0" 上判错。
  Future<UpdateCheckResult> check() async {
    await ensureLoaded();
    if (_currentVersionCode <= 0) {
      // 读不到本机版本号时不做盲目比对，避免把任何版本都误判成「有更新」反复弹窗
      return UpdateCheckResult.failed;
    }
    try {
      // 用匿名查询：版本检查发生在登录之前，用户还没进家庭也得能收到更新提示。
      final rows = await CloudApi.instance.selectPublic(
        'app_releases',
        query: {
          'platform': 'eq.android',
          'is_active': 'eq.true',
          'order': 'version_code.desc',
        },
        limit: 1,
      );
      lastChecked = DateTime.now();
      if (rows.isEmpty) {
        // 一条记录都没有 = 还没发过版，对用户来说等同于已是最新
        available = null;
        notifyListeners();
        return UpdateCheckResult.upToDate;
      }
      final release = AppRelease.fromRow(rows.first);
      if (release.versionCode <= _currentVersionCode) {
        available = null;
        notifyListeners();
        return UpdateCheckResult.upToDate;
      }
      available = release;
      notifyListeners();
      return UpdateCheckResult.available;
    } catch (_) {
      // 网络问题不改变「已发现的更新」，也不弹错误：启动时的静默检查
      // 不该因为没网就弹个窗打扰用户。
      return UpdateCheckResult.failed;
    }
  }

  /// 启动时的静默检查。返回需要提示的新版本，没有则 null。
  Future<AppRelease?> autoCheck() async {
    await ensureLoaded();
    final last = lastChecked;
    if (last != null && DateTime.now().difference(last) < _autoCheckInterval) {
      // 节流窗口内直接复用上次结果，避免频繁重启 App 反复请求
      return available;
    }
    final result = await check();
    return result == UpdateCheckResult.available ? available : null;
  }

  /// 打开外部浏览器下载地址（文件列表页或降级兜底时使用）。
  Future<bool> openDownload([String? overrideUrl]) async {
    final url = overrideUrl ?? available?.downloadUrl;
    if (url == null || url.isEmpty) return false;
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  // ---------------- 应用内直连下载与安装 ----------------

  Future<Directory> _updateDir() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory(p.join(tmp.path, 'apk_updates'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 清理已安装过的旧版 APK 及超过 7 天的残留缓存。
  Future<void> cleanupStaleApks({int? keepVersionCode}) async {
    try {
      final tmp = await getTemporaryDirectory();
      final dir = Directory(p.join(tmp.path, 'apk_updates'));
      if (!await dir.exists()) return;
      final cutoff = DateTime.now().subtract(const Duration(days: 7));
      final codeRe = RegExp(r'^homework-(\d+)\.apk(?:\.part|\.meta)?$');
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        final m = codeRe.firstMatch(name);
        if (m != null) {
          final code = int.tryParse(m.group(1)!) ?? 0;
          if (keepVersionCode != null && code == keepVersionCode) continue;
          if (code <= _currentVersionCode ||
              (keepVersionCode != null && code < keepVersionCode)) {
            await _safeDelete(entity);
            continue;
          }
        }
        try {
          final st = await entity.stat();
          if (st.modified.isBefore(cutoff)) {
            await _safeDelete(entity);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 打开弹窗前清理与当前版本无关或已失败的旧状态。
  void prepareForRelease(AppRelease release) {
    final cur = downloadState.value;
    if (cur.isBusy && cur.versionCode == release.versionCode) return;
    if (cur.versionCode != release.versionCode ||
        cur.phase == UpdateDownloadPhase.failed) {
      downloadState.value = const UpdateDownloadState.idle();
    }
  }

  /// 取消正在进行的下载（保留 `.part` 分片，下次点击可断点续传）。
  void cancelDownload() {
    _downloadGen++;
    final c = _activeClient;
    _activeClient = null;
    try {
      c?.close();
    } catch (_) {}
    downloadState.value = const UpdateDownloadState.idle();
  }

  Future<bool> canInstallPackages() async {
    if (!supportsInAppInstall) return false;
    try {
      return await _updaterChannel.invokeMethod<bool>('canInstallPackages') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openInstallSettings() async {
    if (!supportsInAppInstall) return false;
    try {
      return await _updaterChannel.invokeMethod<bool>('openInstallSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 在 App 内直连下载 APK（支持断点续传与断流自动重试），校验后拉起系统安装器。
  Future<void> startDownloadAndInstall(AppRelease release) async {
    if (!supportsInAppInstall || release.isDownloadPage) {
      await openDownload(release.downloadUrl);
      return;
    }
    final cur = downloadState.value;
    if (cur.isBusy && cur.versionCode == release.versionCode) return;

    final gen = ++_downloadGen;
    _closeActiveClient();

    try {
      final dir = await _updateDir();
      unawaited(cleanupStaleApks(keepVersionCode: release.versionCode));
      final apkFile = File(p.join(dir.path, 'homework-${release.versionCode}.apk'));
      final partFile = File('${apkFile.path}.part');
      final metaFile = File('${apkFile.path}.meta');

      // 已下载过同版本的完整包：先复核再直接安装，避免重复耗流量
      if (await apkFile.exists() && await apkFile.length() > 0) {
        final reused = await _tryVerifyAndInstall(
          release,
          apkFile,
          gen: gen,
          expectedSha256: release.sha256,
          deleteOnCorrupt: true,
          emitFailure: false,
        );
        if (reused || gen != _downloadGen) return;
      }

      // 校验断点续传的 .part 是否属于同一个下载地址
      var expectedSha256 = release.sha256.trim().toLowerCase();
      var knownTotal = 0;
      if (await partFile.exists()) {
        final meta = await _readMeta(metaFile);
        if (meta == null || meta.url != release.downloadUrl) {
          await _safeDelete(partFile);
          await _safeDelete(metaFile);
        } else {
          knownTotal = meta.totalBytes;
          if (expectedSha256.isEmpty && meta.sha256.isNotEmpty) {
            expectedSha256 = meta.sha256;
          }
        }
      }

      var attempt = 0;
      while (true) {
        if (gen != _downloadGen) return;
        attempt++;
        final outcome = await _downloadOnce(
          release: release,
          partFile: partFile,
          metaFile: metaFile,
          gen: gen,
          initialTotal: knownTotal,
          initialSha256: expectedSha256,
        );
        if (gen != _downloadGen) return;

        if (outcome.sha256.isNotEmpty) expectedSha256 = outcome.sha256;
        if (outcome.totalBytes > 0) knownTotal = outcome.totalBytes;

        if (outcome.completed) {
          if (await apkFile.exists()) await _safeDelete(apkFile);
          await partFile.rename(apkFile.path);
          await _safeDelete(metaFile);
          await _tryVerifyAndInstall(
            release,
            apkFile,
            gen: gen,
            expectedSha256: expectedSha256,
            deleteOnCorrupt: true,
          );
          return;
        }

        if (!outcome.retryable || attempt >= _maxResumeRetries) {
          downloadState.value = UpdateDownloadState(
            phase: UpdateDownloadPhase.failed,
            versionCode: release.versionCode,
            receivedBytes: outcome.receivedBytes,
            totalBytes: knownTotal,
            errorMessage: outcome.errorMessage.isNotEmpty
                ? outcome.errorMessage
                : '下载中断，请检查网络后重试',
          );
          return;
        }

        await Future<void>.delayed(Duration(seconds: attempt));
      }
    } catch (e) {
      if (gen != _downloadGen) return;
      downloadState.value = UpdateDownloadState(
        phase: UpdateDownloadPhase.failed,
        versionCode: release.versionCode,
        errorMessage: '下载失败：$e',
      );
    } finally {
      if (gen == _downloadGen) {
        _closeActiveClient();
      }
    }
  }

  /// 对已下载完成的 APK 再次拉起系统安装器（如授予未知来源权限返回后自动调用）。
  Future<void> installDownloaded(AppRelease release) async {
    if (!supportsInAppInstall) return;
    final cur = downloadState.value;
    var path = cur.versionCode == release.versionCode ? cur.filePath : '';
    if (path.isEmpty) {
      final dir = await _updateDir();
      path = p.join(dir.path, 'homework-${release.versionCode}.apk');
    }
    final file = File(path);
    if (!await file.exists() || await file.length() <= 0) {
      await startDownloadAndInstall(release);
      return;
    }

    try {
      final raw = await _updaterChannel.invokeMapMethod<String, dynamic>(
        'installApk',
        {'path': path},
      );
      final status = (raw?['status'] ?? 'error') as String;
      switch (status) {
        case 'launched':
          downloadState.value = UpdateDownloadState(
            phase: UpdateDownloadPhase.ready,
            versionCode: release.versionCode,
            filePath: path,
          );
        case 'need_permission':
          downloadState.value = UpdateDownloadState(
            phase: UpdateDownloadPhase.needPermission,
            versionCode: release.versionCode,
            filePath: path,
          );
        case 'missing':
          downloadState.value = const UpdateDownloadState.idle();
          await startDownloadAndInstall(release);
        default:
          downloadState.value = UpdateDownloadState(
            phase: UpdateDownloadPhase.failed,
            versionCode: release.versionCode,
            filePath: path,
            errorMessage: (raw?['message'] ?? '无法拉起系统安装器') as String,
          );
      }
    } catch (e) {
      downloadState.value = UpdateDownloadState(
        phase: UpdateDownloadPhase.failed,
        versionCode: release.versionCode,
        filePath: path,
        errorMessage: '调用系统安装器失败：$e',
      );
    }
  }

  Future<bool> _tryVerifyAndInstall(
    AppRelease release,
    File apkFile, {
    required int gen,
    required String expectedSha256,
    required bool deleteOnCorrupt,
    bool emitFailure = true,
  }) async {
    if (gen != _downloadGen) return false;
    downloadState.value = UpdateDownloadState(
      phase: UpdateDownloadPhase.verifying,
      versionCode: release.versionCode,
      filePath: apkFile.path,
    );

    Map<String, dynamic>? info;
    try {
      info = await _updaterChannel.invokeMapMethod<String, dynamic>(
        'inspectApk',
        {'path': apkFile.path},
      );
    } catch (e) {
      if (gen != _downloadGen) return false;
      if (emitFailure) {
        downloadState.value = UpdateDownloadState(
          phase: UpdateDownloadPhase.failed,
          versionCode: release.versionCode,
          errorMessage: '校验安装包失败：$e',
        );
      }
      return false;
    }
    if (gen != _downloadGen) return false;

    final valid = info?['valid'] == true;
    final actualSha256 = ((info?['sha256'] ?? '') as String).toLowerCase();
    final pkgMismatch = info?['packageMismatch'] == true;
    final apkVersionCode = (info?['versionCode'] as num?)?.toInt() ?? 0;
    final installedVersionCode =
        (info?['installedVersionCode'] as num?)?.toInt() ?? _currentVersionCode;
    final signatureMismatch = info?['signatureMismatch'] == true;

    String? corruptReason;
    if (!valid) {
      corruptReason = (info?['error'] as String?) ?? '安装包已损坏或未下载完整，请重试';
    } else if (expectedSha256.isNotEmpty &&
        actualSha256.isNotEmpty &&
        actualSha256 != expectedSha256) {
      corruptReason = '安装包完整性校验未通过（文件传输损坏），请重新下载';
    } else if (pkgMismatch) {
      corruptReason = '安装包标识与当前应用不一致，已拦截安装';
    } else if (apkVersionCode > 0 && apkVersionCode < release.versionCode) {
      corruptReason = '下载到的安装包版本不匹配，请重新下载';
    } else if (apkVersionCode > 0 &&
        installedVersionCode > 0 &&
        apkVersionCode < installedVersionCode) {
      corruptReason = '安装包版本低于当前已安装版本';
    }

    if (corruptReason != null) {
      if (deleteOnCorrupt) await _safeDelete(apkFile);
      if (emitFailure) {
        downloadState.value = UpdateDownloadState(
          phase: UpdateDownloadPhase.failed,
          versionCode: release.versionCode,
          errorMessage: corruptReason,
        );
      }
      return false;
    }

    if (signatureMismatch) {
      downloadState.value = UpdateDownloadState(
        phase: UpdateDownloadPhase.signatureMismatch,
        versionCode: release.versionCode,
        filePath: apkFile.path,
      );
      return true;
    }

    await installDownloaded(release);
    return true;
  }

  Future<_DownloadAttemptResult> _downloadOnce({
    required AppRelease release,
    required File partFile,
    required File metaFile,
    required int gen,
    required int initialTotal,
    required String initialSha256,
  }) async {
    final uri = Uri.tryParse(release.downloadUrl);
    if (uri == null) {
      return const _DownloadAttemptResult(
        completed: false,
        retryable: false,
        errorMessage: '下载地址格式无效',
      );
    }

    var offset = 0;
    if (await partFile.exists()) {
      offset = await partFile.length();
    }
    var total = initialTotal;
    var sha256 = initialSha256;

    downloadState.value = UpdateDownloadState(
      phase: UpdateDownloadPhase.downloading,
      versionCode: release.versionCode,
      receivedBytes: offset,
      totalBytes: total,
    );

    final client = http.Client();
    _activeClient = client;
    IOSink? sink;
    StreamIterator<List<int>>? iter;

    try {
      final req = http.Request('GET', uri);
      // 禁用透明压缩，确保 Content-Length 与 Range 字节偏移绝对一致
      req.headers['Accept-Encoding'] = 'identity';
      if (offset > 0) {
        req.headers['Range'] = 'bytes=$offset-';
      }

      final resp = await client.send(req).timeout(_connectTimeout);
      if (gen != _downloadGen) {
        return const _DownloadAttemptResult(completed: false, retryable: false);
      }

      if (resp.statusCode == 416) {
        // 断点位置超出文件大小：清掉旧分片，下次从 0 重下
        await _safeDelete(partFile);
        await _safeDelete(metaFile);
        return const _DownloadAttemptResult(
          completed: false,
          retryable: true,
          errorMessage: '续传偏移失效，正在重新下载',
        );
      }

      if (resp.statusCode != 200 && resp.statusCode != 206) {
        final retryable = resp.statusCode >= 500 || resp.statusCode == 429;
        return _DownloadAttemptResult(
          completed: false,
          retryable: retryable,
          receivedBytes: offset,
          totalBytes: total,
          sha256: sha256,
          errorMessage: '下载失败（HTTP ${resp.statusCode}）',
        );
      }

      final contentType = (resp.headers['content-type'] ?? '').toLowerCase();
      if (contentType.contains('text/html')) {
        return const _DownloadAttemptResult(
          completed: false,
          retryable: false,
          errorMessage: '下载链接返回了网页而非安装包，请检查网络或改用浏览器下载',
        );
      }

      final headerSha = (resp.headers['x-apk-sha256'] ?? '').trim().toLowerCase();
      if (headerSha.length == 64) sha256 = headerSha;

      var append = false;
      if (resp.statusCode == 206) {
        final cr = parseContentRange(resp.headers['content-range']);
        if (cr != null && cr.start == offset) {
          total = cr.total;
          append = true;
        } else {
          // 服务端返回的区间对不上：退回整包重下
          offset = 0;
          total = resp.contentLength ?? 0;
          append = false;
        }
      } else {
        offset = 0;
        total = resp.contentLength ?? 0;
        append = false;
      }

      await _writeMeta(metaFile, release.downloadUrl, total, sha256);

      sink = partFile.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      var received = offset;
      final sw = Stopwatch()..start();
      var lastEmitMs = 0;
      var lastEmitBytes = received;
      var smoothedSpeed = 0.0;

      downloadState.value = UpdateDownloadState(
        phase: UpdateDownloadPhase.downloading,
        versionCode: release.versionCode,
        receivedBytes: received,
        totalBytes: total,
      );

      iter = StreamIterator<List<int>>(resp.stream);
      while (await iter.moveNext().timeout(_chunkTimeout)) {
        if (gen != _downloadGen) {
          return const _DownloadAttemptResult(
            completed: false,
            retryable: false,
          );
        }
        final chunk = iter.current;
        if (chunk.isEmpty) continue;
        sink.add(chunk);
        received += chunk.length;

        final nowMs = sw.elapsedMilliseconds;
        final deltaMs = nowMs - lastEmitMs;
        if (deltaMs >= 150 || (total > 0 && received >= total)) {
          final deltaBytes = received - lastEmitBytes;
          if (deltaMs > 0) {
            final inst = deltaBytes * 1000.0 / deltaMs;
            smoothedSpeed = smoothedSpeed <= 0
                ? inst
                : (smoothedSpeed * 0.65 + inst * 0.35);
          }
          lastEmitMs = nowMs;
          lastEmitBytes = received;
          downloadState.value = UpdateDownloadState(
            phase: UpdateDownloadPhase.downloading,
            versionCode: release.versionCode,
            receivedBytes: received,
            totalBytes: total,
            bytesPerSecond: smoothedSpeed.round(),
          );
        }
      }

      await sink.flush();
      await sink.close();
      sink = null;

      final actualLen = await partFile.length();
      if (actualLen <= 0) {
        await _safeDelete(partFile);
        return const _DownloadAttemptResult(
          completed: false,
          retryable: true,
          errorMessage: '未收到安装包数据',
        );
      }
      if (total > 0 && actualLen < total) {
        return _DownloadAttemptResult(
          completed: false,
          retryable: true,
          receivedBytes: actualLen,
          totalBytes: total,
          sha256: sha256,
          errorMessage: '连接提前中断，请重试续传',
        );
      }
      if (total > 0 && actualLen > total) {
        await _safeDelete(partFile);
        await _safeDelete(metaFile);
        return const _DownloadAttemptResult(
          completed: false,
          retryable: true,
          errorMessage: '分片长度异常，正在重新下载',
        );
      }

      downloadState.value = UpdateDownloadState(
        phase: UpdateDownloadPhase.downloading,
        versionCode: release.versionCode,
        receivedBytes: actualLen,
        totalBytes: total > 0 ? total : actualLen,
        bytesPerSecond: smoothedSpeed.round(),
      );
      return _DownloadAttemptResult(
        completed: true,
        retryable: false,
        receivedBytes: actualLen,
        totalBytes: total > 0 ? total : actualLen,
        sha256: sha256,
      );
    } on TimeoutException {
      return _DownloadAttemptResult(
        completed: false,
        retryable: true,
        receivedBytes: await _safeLength(partFile),
        totalBytes: total,
        sha256: sha256,
        errorMessage: '下载超时，请检查网络后重试',
      );
    } on SocketException {
      return _DownloadAttemptResult(
        completed: false,
        retryable: true,
        receivedBytes: await _safeLength(partFile),
        totalBytes: total,
        sha256: sha256,
        errorMessage: '网络连接中断，点击重试可断点续传',
      );
    } on HttpException {
      return _DownloadAttemptResult(
        completed: false,
        retryable: true,
        receivedBytes: await _safeLength(partFile),
        totalBytes: total,
        sha256: sha256,
        errorMessage: '连接被服务器断开，点击重试可断点续传',
      );
    } on http.ClientException {
      return _DownloadAttemptResult(
        completed: false,
        retryable: true,
        receivedBytes: await _safeLength(partFile),
        totalBytes: total,
        sha256: sha256,
        errorMessage: '网络传输中断，点击重试可断点续传',
      );
    } finally {
      try {
        await iter?.cancel();
      } catch (_) {}
      try {
        await sink?.flush();
        await sink?.close();
      } catch (_) {}
      try {
        client.close();
      } catch (_) {}
      if (identical(_activeClient, client)) {
        _activeClient = null;
      }
    }
  }

  void _closeActiveClient() {
    final c = _activeClient;
    _activeClient = null;
    try {
      c?.close();
    } catch (_) {}
  }

  Future<void> _writeMeta(
    File metaFile,
    String url,
    int totalBytes,
    String sha256,
  ) async {
    try {
      await metaFile.writeAsString('$url\n$totalBytes\n$sha256', flush: true);
    } catch (_) {}
  }

  Future<({String url, int totalBytes, String sha256})?> _readMeta(
    File metaFile,
  ) async {
    try {
      if (!await metaFile.exists()) return null;
      final lines = (await metaFile.readAsString()).split('\n');
      if (lines.isEmpty || lines[0].trim().isEmpty) return null;
      return (
        url: lines[0].trim(),
        totalBytes: lines.length > 1 ? (int.tryParse(lines[1].trim()) ?? 0) : 0,
        sha256: lines.length > 2 ? lines[2].trim().toLowerCase() : '',
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<int> _safeLength(File file) async {
    try {
      return await file.exists() ? await file.length() : 0;
    } catch (_) {
      return 0;
    }
  }
}

class _DownloadAttemptResult {
  const _DownloadAttemptResult({
    required this.completed,
    required this.retryable,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.sha256 = '',
    this.errorMessage = '',
  });

  final bool completed;
  final bool retryable;
  final int receivedBytes;
  final int totalBytes;
  final String sha256;
  final String errorMessage;
}
