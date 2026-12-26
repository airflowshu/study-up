import 'dart:async';

import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/utils.dart';
import '../data/cloud/update_service.dart';

/// 启动时的静默版本检查。
///
/// 为什么不放在 `AppState.init()`：那里没有 BuildContext，弹不了窗。
/// 这里包在 Navigator 之内，既能拿到 context，也只在根部挂一次。
class UpdateGate extends StatefulWidget {
  const UpdateGate({super.key, required this.child});

  final Widget child;

  @override
  State<UpdateGate> createState() => _UpdateGateState();
}

class _UpdateGateState extends State<UpdateGate> with WidgetsBindingObserver {
  bool _dialogOpen = false;
  int? _dismissedVersionCode;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 等首帧画完再查：启动瞬间网络正忙着同步，别抢带宽，
    // 也别让一个更新弹窗盖住用户刚打开就要看的内容。
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(_check(delay: const Duration(seconds: 3))),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 离线冷启动后联网回到前台、或长期常驻跨天时自动补查（UpdateService 内含 6h 节流）
    if (state == AppLifecycleState.resumed) {
      unawaited(_check(delay: Duration.zero));
    }
  }

  Future<void> _check({required Duration delay}) async {
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    if (!mounted || _dialogOpen) return;
    final release = await UpdateService.instance.autoCheck();
    if (release == null || !mounted || _dialogOpen) return;
    if (!release.forceUpdate && _dismissedVersionCode == release.versionCode) {
      return;
    }
    _dialogOpen = true;
    try {
      await showUpdateDialog(context, release);
      if (!release.forceUpdate) {
        _dismissedVersionCode = release.versionCode;
      }
    } finally {
      _dialogOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 更新提示弹窗。设置页与我的页手动检查后也复用这一个。
///
/// Android 下点击「立即更新」直接在 App 内直连下载（支持断点续传、实时进度、
/// SHA-256 与签名预校验）并自动拉起系统安装器；同时保留外部浏览器兜底入口。
/// [AppRelease.forceUpdate] 为真时：点遮罩、返回键都关不掉。
Future<void> showUpdateDialog(BuildContext context, AppRelease release) {
  UpdateService.instance.prepareForRelease(release);
  return showDialog<void>(
    context: context,
    barrierDismissible: !release.forceUpdate,
    builder: (_) => _UpdateDialog(release: release),
  );
}

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog({required this.release});

  final AppRelease release;

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog>
    with WidgetsBindingObserver {
  bool _openingPermission = false;

  AppRelease get _release => widget.release;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 用户刚从系统「允许安装未知应用」设置页返回时，自动检查权限并拉起安装器
    if (state == AppLifecycleState.resumed && _openingPermission) {
      _openingPermission = false;
      unawaited(_resumeInstallAfterPermission());
    }
  }

  Future<void> _resumeInstallAfterPermission() async {
    final ds = UpdateService.instance.downloadState.value;
    if (ds.phase != UpdateDownloadPhase.needPermission ||
        ds.versionCode != _release.versionCode) {
      return;
    }
    if (await UpdateService.instance.canInstallPackages()) {
      await UpdateService.instance.installDownloaded(_release);
    }
  }

  Future<void> _openBrowserFallback() async {
    final ok = await UpdateService.instance.openDownload(_release.downloadUrl);
    if (!mounted) return;
    if (ok) {
      if (!_release.forceUpdate) Navigator.pop(context);
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('打不开浏览器下载页，请检查网络再试')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final svc = UpdateService.instance;
    final current = svc.currentVersion;
    final changelog = _release.changelog.trim();
    final useInApp = svc.supportsInAppInstall && !_release.isDownloadPage;

    return ValueListenableBuilder<UpdateDownloadState>(
      valueListenable: svc.downloadState,
      builder: (context, rawState, _) {
        final ds = rawState.versionCode == _release.versionCode
            ? rawState
            : const UpdateDownloadState.idle();
        final locked = _release.forceUpdate || ds.isBusy;

        return PopScope(
          canPop: !locked,
          child: AlertDialog(
            title: Text(
              _release.forceUpdate
                  ? '需要更新到 ${_release.versionName}'
                  : '发现新版本 ${_release.versionName}',
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当前版本 $current → 新版本 ${_release.versionName}',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  if (changelog.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: AppColors.surface2,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                      child: Text(
                        changelog,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.6,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                  ],
                  if (_release.isDownloadPage) ...[
                    const SizedBox(height: 12),
                    _infoBanner(
                      icon: Icons.download_rounded,
                      color: AppColors.textTertiary,
                      text: '点下方按钮会打开下载页，选文件名含 ${_release.versionName} 的那个包，'
                          '下完点一下即可安装。',
                    ),
                  ],
                  if (ds.phase == UpdateDownloadPhase.downloading) ...[
                    const SizedBox(height: 14),
                    _downloadingPanel(ds),
                  ] else if (ds.phase == UpdateDownloadPhase.verifying) ...[
                    const SizedBox(height: 14),
                    _verifyingPanel(),
                  ] else if (ds.phase == UpdateDownloadPhase.ready) ...[
                    const SizedBox(height: 14),
                    _infoBanner(
                      icon: Icons.check_circle_outline_rounded,
                      color: AppColors.successInk,
                      text: '安装包已校验完成并唤起系统安装器。如未弹出安装界面，可点下方「立即安装」。',
                    ),
                  ] else if (ds.phase ==
                      UpdateDownloadPhase.needPermission) ...[
                    const SizedBox(height: 14),
                    _infoBanner(
                      icon: Icons.security_rounded,
                      color: AppColors.primaryInk,
                      text: '安装包已下载完成。请先在系统设置中开启「允许安装未知应用」，开启后返回即可自动继续安装。',
                    ),
                  ] else if (ds.phase ==
                      UpdateDownloadPhase.signatureMismatch) ...[
                    const SizedBox(height: 14),
                    _infoBanner(
                      icon: Icons.warning_amber_rounded,
                      color: AppColors.dangerInk,
                      text: '检测到当前版本与新版本签名不一致（旧版为测试/调试签名），Android 禁止直接覆盖安装。'
                          '请先点下方用浏览器保存新版 APK，再卸载旧版安装（重新输入家庭码后数据会自动同步恢复）。',
                    ),
                  ] else if (ds.phase == UpdateDownloadPhase.failed) ...[
                    const SizedBox(height: 14),
                    _infoBanner(
                      icon: Icons.error_outline_rounded,
                      color: AppColors.dangerInk,
                      text: ds.errorMessage.isNotEmpty
                          ? ds.errorMessage
                          : '下载或安装失败，请重试。',
                    ),
                  ],
                  if (_release.forceUpdate &&
                      ds.phase == UpdateDownloadPhase.idle) ...[
                    const SizedBox(height: 12),
                    Text(
                      '这一版包含必须修复的问题，更新后才能继续使用。',
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.5,
                        color: AppColors.textTertiary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: _buildActions(context, ds, useInApp: useInApp),
          ),
        );
      },
    );
  }

  Widget _downloadingPanel(UpdateDownloadState ds) {
    final pct = ds.progress != null ? '${(ds.progress! * 100).round()}%' : '';
    final sizeText = ds.totalBytes > 0
        ? '${formatBytes(ds.receivedBytes)} / ${formatBytes(ds.totalBytes)}'
        : (ds.receivedBytes > 0 ? formatBytes(ds.receivedBytes) : '正在连接…');
    final speedText =
        ds.bytesPerSecond > 0 ? '${formatBytes(ds.bytesPerSecond)}/s' : '';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surface2,
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '正在下载安装包',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const Spacer(),
              if (pct.isNotEmpty)
                Text(
                  pct,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppColors.primaryInk,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: ds.progress,
              minHeight: 6,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Text(
                sizeText,
                style: TextStyle(
                  fontSize: 11,
                  color: AppColors.textSecondary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const Spacer(),
              if (speedText.isNotEmpty)
                Text(
                  speedText,
                  style: TextStyle(
                    fontSize: 11,
                    color: AppColors.textTertiary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _verifyingPanel() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surface2,
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '正在校验安装包完整性与签名…',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: const LinearProgressIndicator(minHeight: 6),
          ),
        ],
      ),
    );
  }

  Widget _infoBanner({
    required IconData icon,
    required Color color,
    required String text,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surface2,
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 17, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12,
                height: 1.55,
                color: AppColors.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildActions(
    BuildContext context,
    UpdateDownloadState ds, {
    required bool useInApp,
  }) {
    final svc = UpdateService.instance;

    switch (ds.phase) {
      case UpdateDownloadPhase.downloading:
        return [
          TextButton(
            onPressed: svc.cancelDownload,
            child: const Text('暂停取消'),
          ),
        ];

      case UpdateDownloadPhase.verifying:
        return const [];

      case UpdateDownloadPhase.needPermission:
        return [
          if (!_release.forceUpdate)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('稍后'),
            ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(112, 42)),
            onPressed: () async {
              _openingPermission = true;
              final opened = await svc.openInstallSettings();
              if (!opened && context.mounted) {
                _openingPermission = false;
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('打不开权限设置页，请在系统设置中手动允许安装未知应用')),
                );
              }
            },
            child: const Text('去开启权限'),
          ),
        ];

      case UpdateDownloadPhase.signatureMismatch:
        return [
          if (!_release.forceUpdate)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(124, 42)),
            onPressed: _openBrowserFallback,
            child: const Text('浏览器下载安装包'),
          ),
        ];

      case UpdateDownloadPhase.ready:
        return [
          TextButton(
            onPressed: _openBrowserFallback,
            child: const Text('浏览器下载'),
          ),
          if (!_release.forceUpdate)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(96, 42)),
            onPressed: () => svc.installDownloaded(_release),
            child: const Text('立即安装'),
          ),
        ];

      case UpdateDownloadPhase.failed:
        return [
          TextButton(
            onPressed: _openBrowserFallback,
            child: const Text('浏览器下载'),
          ),
          if (!_release.forceUpdate)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(96, 42)),
            onPressed: () => svc.startDownloadAndInstall(_release),
            child: const Text('重试下载'),
          ),
        ];

      case UpdateDownloadPhase.idle:
        return [
          if (!_release.forceUpdate)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('稍后'),
            ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(96, 42)),
            onPressed: () {
              if (useInApp) {
                unawaited(svc.startDownloadAndInstall(_release));
              } else {
                unawaited(_openBrowserFallback());
              }
            },
            child: Text(_release.isDownloadPage ? '去下载' : '立即更新'),
          ),
        ];
    }
  }
}
