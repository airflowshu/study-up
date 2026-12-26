import 'dart:async';
import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import 'cloud_api.dart';

/// 从 FCM 推送负载解析出来的「要打开哪条作业」指令。
class PushHomeworkTarget {
  const PushHomeworkTarget({
    required this.homeworkId,
    required this.childId,
    required this.date,
    required this.subject,
    this.type = 'homework_new',
    this.childName = '',
    this.title = '',
    this.body = '',
    this.mergedCount = 1,
    this.totalCount = 0,
  });

  final String homeworkId;
  final String childId;
  final String date;
  final String subject;
  final String type;
  final String childName;
  final String title;
  final String body;
  final int mergedCount;
  final int totalCount;

  /// true 表示孩子标记作业完成后推送给家长端的通知。
  bool get isDoneNotice => type == 'homework_done';

  static PushHomeworkTarget? fromRemoteMessage(RemoteMessage message) {
    final data = message.data;
    final homeworkId = (data['homework_id'] ?? '').toString().trim();
    if (homeworkId.isEmpty) return null;
    final rawType = (data['type'] ?? '').toString().trim();
    if (rawType.isNotEmpty &&
        rawType != 'homework_new' &&
        rawType != 'homework_remind' &&
        rawType != 'homework_done') {
      return null;
    }

    return PushHomeworkTarget(
      homeworkId: homeworkId,
      childId: (data['child_id'] ?? '').toString().trim(),
      date: (data['date'] ?? '').toString().trim(),
      subject: (data['subject'] ?? '').toString().trim(),
      type: rawType.isEmpty ? 'homework_new' : rawType,
      childName: (data['child_name'] ?? '').toString().trim(),
      title: message.notification?.title ?? '',
      body: message.notification?.body ?? '',
      mergedCount:
          int.tryParse((data['merged_count'] ?? '1').toString()) ?? 1,
      totalCount:
          int.tryParse((data['total_count'] ?? '0').toString()) ?? 0,
    );
  }
}

/// FCM 推送封装。
///
/// 设计原则：
/// - **完全可降级**：无 GMS 的设备（例如老华为平板）或未注入 `google-services.json`
///   的开源构建里，Firebase 初始化失败会静默跳过，绝不阻断 App 启动和同步。
/// - **双端角色隔离**：孩子端登记 `child:<childId>` 接收新作业/提醒，家长端登记
///   `parent:<familyId>` 接收孩子完成通知；退出或切角色时自动重绑/解绑。
/// - **全链路覆盖**：冷启动（getInitialMessage）、后台点击（onMessageOpenedApp）、
///   前台收到（onMessage）三种入口统一解析为 [PushHomeworkTarget] 交给 AppState。
class PushService {
  PushService._();
  static final PushService instance = PushService._();

  bool _initialized = false;
  bool _available = false;
  bool _permissionAsked = false;

  String? _registeredToken;
  String? _registeredScopeKey;
  Future<void>? _registerInFlight;
  int _generation = 0;
  ({String scopeKey, String? knownToken, bool requestPermission})? _pendingReq;

  StreamSubscription<RemoteMessage>? _openedSub;
  StreamSubscription<RemoteMessage>? _foregroundSub;
  StreamSubscription<String>? _tokenRefreshSub;

  bool get available => _available;

  Future<void> init({
    required void Function(PushHomeworkTarget target, {required bool fromColdStart})
        onOpenHomework,
    required void Function(PushHomeworkTarget target) onForegroundHomework,
    required void Function(String token) onTokenRefresh,
  }) async {
    if (_initialized) return;
    _initialized = true;

    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) {
      return;
    }

    try {
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp();
      }
      _available = true;
    } catch (e) {
      // 未配置 google-services.json 或无 GMS 时静默降级
      _available = false;
      debugPrint('[PUSH] Firebase 初始化跳过: $e');
      return;
    }

    try {
      final messaging = FirebaseMessaging.instance;
      await messaging.setAutoInitEnabled(true);

      _openedSub = FirebaseMessaging.onMessageOpenedApp.listen((message) {
        final target = PushHomeworkTarget.fromRemoteMessage(message);
        if (target != null) {
          onOpenHomework(target, fromColdStart: false);
        }
      });

      _foregroundSub = FirebaseMessaging.onMessage.listen((message) {
        final target = PushHomeworkTarget.fromRemoteMessage(message);
        if (target != null) {
          onForegroundHomework(target);
        }
      });

      _tokenRefreshSub = messaging.onTokenRefresh.listen((token) {
        if (token.isEmpty) return;
        // 令牌轮换后强制下次重登
        if (token != _registeredToken) {
          _registeredToken = null;
          onTokenRefresh(token);
        }
      });

      // 冷启动（App 原本被划掉，点击系统推送通知进来）
      final initial = await messaging.getInitialMessage();
      if (initial != null) {
        final target = PushHomeworkTarget.fromRemoteMessage(initial);
        if (target != null) {
          onOpenHomework(target, fromColdStart: true);
        }
      }
    } catch (e) {
      debugPrint('[PUSH] 监听初始化失败: $e');
    }
  }

  /// 为当前已登录的孩子登记设备 FCM 令牌（接收新作业与定时提醒）。
  Future<void> ensureRegisteredForChild({
    required String childId,
    String? knownToken,
    bool requestPermission = true,
  }) {
    if (childId.isEmpty) return Future<void>.value();
    return _ensureRegistered(
      scopeKey: 'child:$childId',
      knownToken: knownToken,
      requestPermission: requestPermission,
    );
  }

  /// 为当前已登录的家长登记设备 FCM 令牌（接收孩子作业完成通知）。
  Future<void> ensureRegisteredForParent({
    required String familyId,
    String? knownToken,
    bool requestPermission = true,
  }) {
    if (familyId.isEmpty) return Future<void>.value();
    return _ensureRegistered(
      scopeKey: 'parent:$familyId',
      knownToken: knownToken,
      requestPermission: requestPermission,
    );
  }

  /// 统一串行登记队列：令牌与归属 scope 都未变化时直接跳过；
  /// 在途期间若切了角色/孩子/家庭或令牌轮换，会排队在完成后补登最新目标。
  Future<void> _ensureRegistered({
    required String scopeKey,
    String? knownToken,
    required bool requestPermission,
  }) {
    if (!_available || scopeKey.isEmpty) return Future<void>.value();
    final existing = _registerInFlight;
    if (existing != null) {
      _pendingReq = (
        scopeKey: scopeKey,
        knownToken: knownToken,
        requestPermission: requestPermission,
      );
      return existing;
    }

    final gen = ++_generation;
    final fut = _doRegister(
      gen: gen,
      scopeKey: scopeKey,
      knownToken: knownToken,
      requestPermission: requestPermission,
    ).whenComplete(() {
      _registerInFlight = null;
      final next = _pendingReq;
      _pendingReq = null;
      if (next != null && gen == _generation) {
        unawaited(_ensureRegistered(
          scopeKey: next.scopeKey,
          knownToken: next.knownToken,
          requestPermission: next.requestPermission,
        ));
      }
    });
    _registerInFlight = fut;
    return fut;
  }

  Future<void> _doRegister({
    required int gen,
    required String scopeKey,
    String? knownToken,
    required bool requestPermission,
  }) async {
    try {
      final messaging = FirebaseMessaging.instance;
      if (requestPermission && !_permissionAsked) {
        _permissionAsked = true;
        await messaging.requestPermission(
          alert: true,
          badge: true,
          sound: true,
        );
      }
      if (gen != _generation) return;

      final token = (knownToken != null && knownToken.isNotEmpty)
          ? knownToken
          : await messaging.getToken();
      if (gen != _generation) return;
      if (token == null || token.isEmpty) {
        debugPrint('[PUSH] 未获取到 FCM token（网络不可达或无 GMS）');
        return;
      }

      if (token == _registeredToken && scopeKey == _registeredScopeKey) {
        return;
      }

      final platform = Platform.isIOS ? 'ios' : 'android';
      await CloudApi.instance.registerPushToken(token, platform: platform);
      if (gen != _generation) return;
      _registeredToken = token;
      _registeredScopeKey = scopeKey;
      debugPrint('[PUSH] FCM 令牌已登记（scope=$scopeKey）');
    } catch (e) {
      // 失败不置 _registeredToken，下次同步或重启时会自动补登
      debugPrint('[PUSH] 登记令牌失败（稍后自动重试）: $e');
    }
  }

  /// 退出登录时解绑当前设备的推送令牌。
  Future<void> unregister({String? accessToken}) async {
    // 递增代际，令在途登记自动失效，避免退出后又把令牌写回服务端
    _generation++;
    _pendingReq = null;
    final token = _registeredToken;
    _registeredToken = null;
    _registeredScopeKey = null;
    if (!_available) return;
    try {
      final current = token ?? await FirebaseMessaging.instance.getToken();
      await CloudApi.instance.unregisterPushToken(
        token: current,
        accessToken: accessToken,
      );
    } catch (_) {
      // 退出不因网络失败受阻
    }
  }

  void dispose() {
    _openedSub?.cancel();
    _foregroundSub?.cancel();
    _tokenRefreshSub?.cancel();
  }
}
