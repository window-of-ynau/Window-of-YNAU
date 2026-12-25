// 校务系统内嵌浏览器 + 真实登录 + 抓取（W6）。
//
// 流程：
//   打开校务课表页 → CAS 需要登录时就是登录页 → 用户在里面完成登录（含验证码/二次验证）
//   → 探针发现"业务元素"（课表表头 / 学号姓名栏）→ **自动**注入抓取 →
//   `table#timetable` 的 outerHTML 经 bridge 回传 → 关页面 → Rust 解析/落库/查询。
//
// 会话复用：Windows 走 WebView2 持久化 user data 目录、Android 走系统 CookieManager，
// 见 `webview_session.dart` 的表格（Cookie 只在本机，不进 SQLite / JSON / 日志）。
//
// 失败姿势：
// - 找不到表 → `HTML_CHANGED`（"学校页面可能已更新，请反馈"），不冒充"这学期没课"；
// - 5 分钟没登录成功/没抓到 → `LOGIN_TIMEOUT`（"登录超时，请重试"），可重试；
// - 网络/证书 → `NETWORK` / `CERT`，只给可读提示，不弹异常栈。

import 'dart:async';
import 'dart:convert';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../core/timetable_service.dart';
import 'campus_bridge.dart';
import 'campus_guard.dart';
import 'portal_api.dart';
import 'webview_session.dart';

/// 取数模式：旧的 DOM 抓取 / W6 的门户接口。
enum CampusFetchMode {
  /// 抓 `table#timetable` 的 outerHTML（兜底路径）
  timerHtml,

  /// 捕获 `queryAWeekSchedule` 模板后批量拉周（W6 主路径）
  portalApi,
}

/// WebView 版取数实现（真实登录 + 会话复用）。
/// 学期格式：`YYYY-YYYY-N`（1 或 2 学期）。
///
/// 学期是**我们自己的固定格式**，不接受自由文本：这个值会被拼进校务 origin 上的
/// 注入脚本（CAS 会话所在域），任何"字符串拼接"都可能变成代码执行（R4-F1）。
bool isValidTermFormat(String term) => _termPattern.hasMatch(term);

final RegExp _termPattern = RegExp(r'^20\d\d-20\d\d-[12]$');

/// 生成设置学期变量的注入脚本。
///
/// **必须用 `jsonEncode`**：产出的双引号字符串字面量会转义内部引号/反斜杠/换行，
/// 用户输入无法跳出字符串；历史上用单引号直接拼 `'$term'`，可被
/// `x';globalThis.PWNED=1;//` 这类输入执行任意 JS（R4-F1）。
String termAssignmentJs(String term) => 'window.__yunongTerm = ${jsonEncode(term)};';

/// 构造受校方源规则限制的注入脚本列表（禁止通配符 `*`）。
///
/// 保留 `forMainFrameOnly: false` 以兼容校内同域课表 iframe（`timetable_iframe`），
/// 同时通过 `allowedOriginRules` 严格限制仅在 `ynau.edu.cn` / `ynu.edu.cn` 源下注入，
/// 第三方域绝不注入任何脚本。
List<UserScript> buildCampusUserScripts({
  required CampusFetchMode mode,
  Set<String>? allowedOriginRules,
}) {
  final Set<String> origins = allowedOriginRules ?? campusAllowedOriginRules();
  return <UserScript>[
    UserScript(
      source: kCampusProbeScript,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
      forMainFrameOnly: false,
      allowedOriginRules: origins,
    ),
    // 【t151】课程行计数（就绪判定用；只回数字，不回 DOM）
    UserScript(
      source: kCourseRowCountInstallScript,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
      forMainFrameOnly: false,
      allowedOriginRules: origins,
    ),
    // 【t148】可重复调用的抓取入口：`window.__yunongGrabHtml()`
    UserScript(
      source: kGrabHtmlInstallScript,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
      forMainFrameOnly: false,
      allowedOriginRules: origins,
    ),
    if (mode == CampusFetchMode.portalApi)
      UserScript(
        source: kPortalScheduleScript,
        // 提前到文档开始 + 校方 frame：owner 实测"切了周次也没捕获"，说明钩子没挂上
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        forMainFrameOnly: false,
        allowedOriginRules: origins,
      ),
  ];
}

/// 校验 `yunongBridge` 调用方来源后才放行消息（防第三方页面伪造 bridge 消息）。
Future<bool> handleCampusBridgeCall({
  required Future<Uri?> Function() getUrl,
  required Object? rawPayload,
  required CampusBridge bridge,
  Set<String> allowedHosts = kCampusHosts,
}) async {
  Uri? currentUri;
  try {
    currentUri = await getUrl();
  } on Object catch (err) {
    debugPrint('[campus_guard] yunongBridge 读取来源 URL 失败，已拒绝消息: ${err.runtimeType}');
    return false;
  }
  if (!isAllowedCampusUri(currentUri, allowedHosts: allowedHosts)) {
    debugPrint(
      '[campus_guard] 拒绝非校方源的 yunongBridge 消息: '
      '${currentUri?.scheme ?? ''}://${currentUri?.host ?? ''}',
    );
    return false;
  }
  return bridge.handleRaw(rawPayload);
}

/// 活跃 WebView 句柄（用于清理校务会话前优雅关闭 WebView2 以释放目录文件锁）。
class ActiveWebViewHandle {
  ActiveWebViewHandle({required this.onClose});

  final Future<void> Function() onClose;
}

class WebViewSchoolFetcher implements SchoolFetcher {
  WebViewSchoolFetcher({this.timeout = const Duration(minutes: 5)});

  /// 登录超时：开了页面不登录也不抓，别把 UI 永远卡住（到期提示可重试）。
  final Duration timeout;

  /// App 根导航 key（WebView 页面要全屏 push 出来）。
  static final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  /// 当前活跃的校务 WebView 集合。
  static final Set<ActiveWebViewHandle> _activeWebViews = <ActiveWebViewHandle>{};

  static int get activeWebViewCount => _activeWebViews.length;

  static void _registerActiveWebView(ActiveWebViewHandle handle) {
    _activeWebViews.add(handle);
  }

  static void _unregisterActiveWebView(ActiveWebViewHandle handle) {
    _activeWebViews.remove(handle);
  }

  @visibleForTesting
  static ActiveWebViewHandle registerActiveWebViewForTest(
    Future<void> Function() onClose,
  ) {
    final ActiveWebViewHandle handle = ActiveWebViewHandle(onClose: onClose);
    _activeWebViews.add(handle);
    return handle;
  }

  @visibleForTesting
  static void unregisterActiveWebViewForTest(ActiveWebViewHandle handle) {
    _activeWebViews.remove(handle);
  }

  /// 清理会话目录前优雅关闭所有活跃 WebView，并等待 [settleDelay] 让 WebView2 释放句柄。
  static Future<void> closeActiveWebViewsForSessionClear({
    Duration settleDelay = const Duration(milliseconds: 300),
  }) async {
    if (_activeWebViews.isEmpty) {
      return;
    }
    final List<ActiveWebViewHandle> snapshot = _activeWebViews.toList(growable: false);
    _activeWebViews.clear();
    for (final ActiveWebViewHandle handle in snapshot) {
      try {
        await handle.onClose();
      } on Object catch (err) {
        debugPrint('[campus_session] 关闭活跃 WebView 时发生异常: ${err.runtimeType}');
      }
    }
    if (settleDelay > Duration.zero) {
      await Future<void>.delayed(settleDelay);
    }
  }

  @override
  bool get isAvailable => WebViewSession.isSupportedPlatform;

  @override
  String? get unavailableReason =>
      isAvailable ? null : '当前平台没有内置浏览器';

  /// W6 新形态：打开门户 → 捕获 queryAWeekSchedule 模板 → 批量拉周 → 原样回传。
  ///
  /// 与 HTML 路径共用同一个 WebView 页面（`CampusWebViewPage` 的 `mode` 区分）。
  @override
  Future<ScheduleApiResult> fetchSchedule({required String entryUrl, String? term}) async {
    _requireValidTerm(term);
    return _open<ScheduleApiResult>(
      entryUrl: entryUrl,
      mode: CampusFetchMode.portalApi,
      term: term,
    );
  }

  /// 学期格式不合法 → 直接报错（不把自由文本带进校务页面）。
  void _requireValidTerm(String? term) {
    if (term == null || term.isEmpty || isValidTermFormat(term)) {
      return;
    }
    throw const FetchException(
      code: 'BAD_INPUT',
      userHint: '学期格式应形如 2026-2027-1',
      message: '学期格式非法（只接受 YYYY-YYYY-1/2）',
    );
  }

  Future<FetchedPage> fetchTimetablePage({required String entryUrl}) =>
      _open<FetchedPage>(
        entryUrl: entryUrl,
        mode: CampusFetchMode.timerHtml,
      );  /// 打开取数页面并等待结果（两种模式共用）。
  Future<T> _open<T>({
    required String entryUrl,
    required CampusFetchMode mode,
    String? term,
  }) {
    final navigator = navigatorKey.currentState;
    if (!isAvailable || navigator == null) {
      throw FetchException(
        code: 'NO_WEBVIEW',
        userHint: describeFetchFailure('NO_WEBVIEW'),
        message: unavailableReason ?? '导航未就绪',
      );
    }
    final completer = Completer<T>();
    var closed = false;
    late final Route<void> route;
    void close() {
      if (closed) {
        return;
      }
      closed = true;
      if (route.isCurrent) {
        navigator.pop();
      } else if (route.isActive) {
        navigator.removeRoute(route);
      }
    }

    route = MaterialPageRoute<void>(
      builder: (BuildContext context) => CampusWebViewPage(
        entryUrl: entryUrl,
        mode: mode,
        term: term,
        onFetchedSchedule: (ScheduleApiResult result) {
          if (!completer.isCompleted && T == ScheduleApiResult) {
            completer.complete(result as T);
          }
          close();
        },
        onFetched: (FetchedPage page) {
          if (!completer.isCompleted && T == FetchedPage) {
            completer.complete(page as T);
          }
          close();
        },
        onError: (FetchException error) {
          if (!completer.isCompleted) {
            completer.completeError(error);
          }
          close();
        },
      ),
    );

    unawaited(navigator.push<void>(route).whenComplete(() {
      closed = true;
      if (!completer.isCompleted) {
        completer.completeError(
          const FetchException(code: 'CANCELLED', userHint: '已取消抓取'),
        );
      }
    }));

    return completer.future.timeout(timeout, onTimeout: () {
      close();
      throw const FetchException(
        code: 'LOGIN_TIMEOUT',
        userHint: '登录超时，请重试',
        message: '5 分钟内没有完成登录/抓取',
      );
    });
  }
}
/// 抓取用的全屏页面（由 `WebViewSchoolFetcher` push 出来）。
class CampusWebViewPage extends StatefulWidget {
  const CampusWebViewPage({
    super.key,
    required this.entryUrl,
    required this.mode,
    this.term,
    required this.onFetched,
    required this.onFetchedSchedule,
    required this.onError,
    this.onStage,
    this.webViewOverride,
  });

  final String entryUrl;
  final CampusFetchMode mode;

  /// 当前学期（`years` 兜底来源：页面里读不到时用它）
  final String? term;
  final void Function(FetchedPage page) onFetched;
  final void Function(ScheduleApiResult result) onFetchedSchedule;
  final void Function(FetchException error) onError;
  final void Function(FetchStage stage)? onStage;

  /// 测试注入用：跳过原生 WebView/WebView2 环境初始化，仅验证页面壳与 PopScope 生命周期。
  @visibleForTesting
  final Widget? webViewOverride;

  @override
  State<CampusWebViewPage> createState() => _CampusWebViewPageState();
}

class _CampusWebViewPageState extends State<CampusWebViewPage> {
  InAppWebViewController? _controller;

  /// t98：Dart 主动拉取 `window.__yunongState` 的轮询（不依赖 JS→Dart 桥）。
  Timer? _statePull;
  int _consumedStateEvents = 0;

  /// t100：JS 侧文档会话 id；变化说明发生了导航/文档重建，必须重置消费游标。
  String? _lastSessionId;
  WebViewEnvironment? _environment;

  /// 门户接口模式下：20s 内没捕获到课表请求就明确报错（绝不静默挂起）。
  Timer? _progressTimer;
  /// 进展/阶段时间的唯一权威（阈值与重置逻辑集中在 CaptureProgress，可单测）
  CaptureProgress _progress = CaptureProgress(now: DateTime.now());
  bool _templateCaptured = false;

  String get _stage => _progress.stage;

  /// 已登录但还没拿到课表时的重试抓取（最多 20 次 × 1.5s ≈ 30s）。
  Timer? _grabTimer;
  int _grabAttempts = 0;
  static const int _maxGrabAttempts = 20;

  bool _busy = true;
  bool _settled = false;
  late final ActiveWebViewHandle _activeHandle;
  LoginProbe _probe = const LoginProbe(
    state: CampusLoginState.unknown,
    reason: 'probing',
  );
  late final CampusBridge _bridge = CampusBridge(
    onFetched: _deliverFetched,
    onError: _onBridgeError,
    onLoginState: _onLoginState,
    onScheduleTemplate: _onScheduleTemplate,
    onScheduleApi: _deliverSchedule,
    onStageChange: _onStageChange,
    // t151：课程行数（就绪判定要求 > 0，避免"框架在、行还没渲染"→ PARSE_EMPTY）
    rowProbe: () async {
      final InAppWebViewController? controller = _controller;
      if (controller == null) {
        return -1;
      }
      try {
        // 脚本返回 "数据行:总行数"（例如 "0:1" = 只有表头；"7:8" = 7 行课程）
        final Object? raw = await controller.evaluateJavascript(source: kCourseRowCountScript);
        final String text = '${raw ?? ''}'.replaceAll('"', '').trim();
        final int colon = text.indexOf(':');
        if (colon <= 0) {
          final int? single = int.tryParse(text);
          return single ?? -1;
        }
        final int? data = int.tryParse(text.substring(0, colon));
        return data ?? -1;
      } on Object catch (failure) {
        // 【t161】可以吞：行数探测只是**就绪判定的加分项**，拿不到按"未知"处理，
        // 由 waitForTimetableReady 的其它条件（长度/关键字/URL）兜底；但要留痕便于排障。
        debugPrint('[capture] courseRowCount 探测失败：${failure.runtimeType} $failure');
        return -1;
      }
    },
    // t150：页面元信息（URL/标题）—— 抓取失败时用来判断"是不是还停在登录页"
    metaProbe: () async {
      final InAppWebViewController? controller = _controller;
      if (controller == null) {
        return null;
      }
      String url = '';
      String title = '';
      try {
        url = (await controller.getUrl())?.toString() ?? '';
      } on Object catch (failure) {
        // 【t161】可以吞：URL 只用于诊断与"是否停在登录页"的辅助判断，
        // 拿不到时诊断显示"（空）"，不影响抓取主流程。
        debugPrint('[capture] getUrl 失败：${failure.runtimeType} $failure');
        url = '';
      }
      try {
        final Object? raw = await controller.evaluateJavascript(source: 'document.title');
        title = raw is String ? raw : '';
      } on Object catch (failure) {
        // 【t161】可以吞：标题同上，仅诊断用；失败时显示"（空）"。
        debugPrint('[capture] document.title 失败：${failure.runtimeType} $failure');
        title = '';
      }
      return (url: url, title: title);
    },
    // t148：空壳 html 时用页面侧可重复入口重取一次（不重新导航、不发请求）
    grabHtml: () async {
      final InAppWebViewController? controller = _controller;
      if (controller == null) {
        return null;
      }
      final Object? raw = await controller.evaluateJavascript(source: kGrabHtmlScript);
      return raw is String ? raw : null;
    },
    onStage: (FetchStage stage) {
      widget.onStage?.call(stage);
      if (stage == FetchStage.grabbed) {
        _stopGrabLoop();
      }
    },
  );

  void _deliverFetched(FetchedPage page) {
    if (_settled) {
      return;
    }
    _settled = true;
    _stopAllTimers();
    widget.onFetched(page);
  }

  void _deliverSchedule(ScheduleApiResult result) {
    if (_settled) {
      return;
    }
    _settled = true;
    _stopAllTimers();
    widget.onFetchedSchedule(result);
  }

  void _deliverError(FetchException error) {
    if (_settled) {
      return;
    }
    _settled = true;
    _stopAllTimers();
    widget.onError(error);
  }

  void _stopAllTimers() {
    _stopProgressWatchdog();
    _stopGrabLoop();
    _stopStatePull();
  }

  Future<void> _closeForSessionClear() async {
    _stopAllTimers();
    final InAppWebViewController? controller = _controller;
    _controller = null;
    if (controller != null) {
      try {
        await controller.stopLoading();
      } on Object catch (err) {
        debugPrint('[campus_session] stopLoading 异常: ${err.runtimeType}');
      }
      try {
        controller.dispose();
      } on Object catch (err) {
        debugPrint('[campus_session] dispose WebView 异常: ${err.runtimeType}');
      }
    }
    _deliverError(const FetchException(code: 'CANCELLED', userHint: '已取消抓取'));
  }

  @override
  void initState() {
    super.initState();
    _activeHandle = ActiveWebViewHandle(onClose: _closeForSessionClear);
    WebViewSchoolFetcher._registerActiveWebView(_activeHandle);
    if (widget.webViewOverride == null) {
      // Windows 必须在创建 WebView 之前指定 user data folder（Cookie 就存在那里）
      WebViewSession.ensureEnvironment().then((WebViewEnvironment? environment) {
        if (mounted) {
          setState(() => _environment = environment);
        }
      });
    }
  }

  /// t98：主路径——Dart 每 400ms 拉一次 `window.__yunongState`，把新事件喂给同一个 bridge。
  ///
  /// 为什么换架构：诊断显示 Dart→JS 完全可用（候选/hook/XHR 都能拿到），
  /// 但 JS→Dart 的 `flutter_inappwebview` 桥在该环境里始终不注入；与其继续修桥，不如反向拉取。
  void _startStatePull() {
    _statePull?.cancel();
    _statePull = Timer.periodic(const Duration(milliseconds: 400), (_) async {
      final Object? raw = await _controller?.evaluateJavascript(
        source: 'JSON.stringify(window.__yunongState || null)',
      );
      if (raw is! String || raw.isEmpty || raw == 'null') {
        return;
      }
      Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        return;
      }
      if (decoded is! Map<String, dynamic>) {
        return;
      }
      _bridge.pullCount += 1;
      final Object? updatedAt = decoded['updatedAt'];
      if (updatedAt is num) {
        _bridge.lastStateAgeSeconds =
            ((DateTime.now().millisecondsSinceEpoch - updatedAt.toInt()) / 1000).round();
      }
      // t100：导航到新文档后 `window.__yunongState` 从 0 开始，而 Dart 游标仍停在旧值 →
      // 新事件全被当作"已消费"跳过。表现正是 owner 报的"首次登录必失败、重试才好"。
      // 判据：JS 侧 sessionId 变化（新文档）**或** events 变短（被重置）→ 游标归零。
      final Object? sessionId = decoded['sessionId'];
      final Object? events = decoded['events'];
      if (events is List) {
        _consumedStateEvents = nextConsumedCursor(
          consumed: _consumedStateEvents,
          eventCount: events.length,
          sessionId: sessionId is String ? sessionId : null,
          lastSessionId: _lastSessionId,
        );
      }
      if (sessionId is String) {
        _lastSessionId = sessionId;
      }
      if (events is List) {
        for (var i = _consumedStateEvents; i < events.length; i++) {
          final Object? event = events[i];
          if (event is Map<String, dynamic>) {
            _bridge.handle(event);
            _bridge.stateEventsConsumed += 1;
          }
        }
        _consumedStateEvents = events.length;
      }
    });
  }

  void _stopStatePull() {
    _statePull?.cancel();
    _statePull = null;
  }

  @override
  void dispose() {
    WebViewSchoolFetcher._unregisterActiveWebView(_activeHandle);
    _stopAllTimers();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 登录态 → 自动取数
  // ---------------------------------------------------------------------------

  void _onLoginState(LoginProbe probe) {
    if (!mounted) {
      return;
    }
    setState(() {
      _probe = probe;
      _busy = probe.state == CampusLoginState.unknown && _busy;
    });
    if (probe.isLoggedIn) {
      // 已登录（会话复用成功，或刚登录完）→ 自动进取数，不需要用户再点按钮
      _startGrabLoop();
    } else if (probe.state == CampusLoginState.needLogin) {
      _stopGrabLoop();
    }
  }

  /// 登录阶段 → 抓取阶段的切换（**抓取计时只在 capture 阶段才启动**）。
  void _onStageChange(String stage, Map<String, dynamic>? diagnostics) {
    if (!mounted) {
      return;
    }
    final isCapture = stage == 'capture';
    if (_stage != stage) {
      setState(() {
        _progress.enterStage(stage, DateTime.now());
      });
    }
    _markProgress();
    if (isCapture) {
      _startProgressWatchdog();
      unawaited(_controller?.evaluateJavascript(
        source: 'window.__yunongAutoStart && window.__yunongAutoStart();',
      ));
    } else {
      // 还在登录页：不扫描、不探测、不计时（watchdog 自身也会跳过 login 阶段）
    }
  }

  /// **无进展兜底**（不是绝对超时）：登录页阶段永远不报；
  /// 其它阶段只有 15s 没有任何进展（候选/探测/卡片/周数据）才报 CAPTURE_TIMEOUT。
  void _startProgressWatchdog() {
    if (widget.mode != CampusFetchMode.portalApi) {
      return;
    }
    _progressTimer ??= Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_templateCaptured) {
        return;
      }
      // 判死语义集中在 CaptureProgress（有单测：刚进阶段 3s 内、刚有进展都不可能立刻超时）
      if (!_progress.shouldTimeout(DateTime.now())) {
        return;
      }
      _stopProgressWatchdog();
      final Object? diagnostics = await _controller?.evaluateJavascript(
        source: 'window.__yunongDiagnostics ? window.__yunongDiagnostics() : ""',
      );
      _deliverError(FetchException(
        code: 'CAPTURE_TIMEOUT',
        userHint: describeFetchFailure('CAPTURE_TIMEOUT'),
        message: diagnostics is String ? diagnostics : '',
      ));
    });
  }

  void _stopProgressWatchdog() {
    _progressTimer?.cancel();
    _progressTimer = null;
  }

  void _markProgress([String what = '进展']) {
    _progress.touch(what, DateTime.now());
  }

  /// 捕获到门户课表接口模板 → 自动批量拉周（用户不需要再点按钮）。
  void _onScheduleTemplate(ScheduleTemplate template) {
    _templateCaptured = true;
    _markProgress();
    _stopProgressWatchdog();
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      _probe = const LoginProbe(
        state: CampusLoginState.loggedIn,
        reason: 'schedule_api',
      );
    });
    unawaited(_controller?.evaluateJavascript(
      source: 'window.__yunongFetchSchedule && window.__yunongFetchSchedule();',
    ));
  }

  void _startGrabLoop() {
    // 门户接口模式下不抓 DOM：等接口模板捕获（脚本自己 hook fetch/XHR）
    if (widget.mode == CampusFetchMode.portalApi) {
      return;
    }
    if (_grabTimer != null) {
      return;
    }
    _grabAttempts = 0;
    _grabTimer = Timer.periodic(const Duration(milliseconds: 1500), (Timer timer) async {
      _grabAttempts += 1;
      if (_grabAttempts > _maxGrabAttempts) {
        _stopGrabLoop();
        // 已登录但 30s 都没抓到表格：多半是课表页改版/还没渲染完，明确报错而不是死等
        _deliverError(const FetchException(
          code: 'HTML_CHANGED',
          userHint: '学校页面可能已更新，请反馈',
          message: '已登录但 30 秒内没有找到课表表格，可点"抓取当前页"重试',
        ));
        return;
      }
      await _controller?.evaluateJavascript(
        source: 'window.__yunongGrab && window.__yunongGrab();',
      );
    });
    // 立刻抓一次，别等第一个 1.5s
    unawaited(_controller?.evaluateJavascript(
      source: 'window.__yunongGrab && window.__yunongGrab();',
    ));
  }

  void _stopGrabLoop() {
    _grabTimer?.cancel();
    _grabTimer = null;
  }

  void _onBridgeError(FetchException error) {
    if (error.code == 'HTML_CHANGED' && _grabTimer != null) {
      // 还在自动重试窗口内：单次没找到表不算失败（页面可能还在渲染/跳转）
      return;
    }
    _stopGrabLoop();
    _deliverError(error);
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (didPop) {
          _deliverError(
            const FetchException(code: 'CANCELLED', userHint: '已取消抓取'),
          );
        }
      },
      child: Scaffold(
      appBar: AppBar(
        title: const Text('登录校务系统'),
        actions: <Widget>[
          TextButton(
            onPressed: () => _deliverError(
              const FetchException(code: 'CANCELLED', userHint: '已取消抓取'),
            ),
            child: const Text('取消'),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          if (_busy) const LinearProgressIndicator(),
          Material(
            color: theme.colorScheme.surfaceContainerHighest,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(_probe.state == CampusLoginState.loggedIn
                          ? Icons.check_circle_outline
                          : Icons.info_outline, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _stage == 'login'
                              ? '请先在页面里完成登录（登录成功后会自动抓取，不需要再点按钮）'
                              : _probe.hint,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      FilledButton(
                        onPressed: () async {
                          // 门户模式先走接口（__yunongGrab）；旧正方页面才走 DOM（__yunongGrabDom）
                          await _controller?.evaluateJavascript(
                            source: '(window.__yunongGrab || window.__yunongGrabDom || function(){})();',
                          );
                        },
                        child: const Text('抓取当前页'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '会话只存在本机（${WebViewSession.storageDescription}），'
                    '不上传、不打印、不写进课表数据库。',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: widget.webViewOverride ??
                (_environment == null && WebViewSession.needsEnvironment
                ? const Center(child: Text('正在准备本地会话目录…'))
                : InAppWebView(
                    webViewEnvironment: _environment,
                    initialUrlRequest: URLRequest(url: WebUri(widget.entryUrl)),
                    initialSettings: WebViewSession.settings()
                      ..useShouldOverrideUrlLoading = true,
                    initialUserScripts: UnmodifiableListView<UserScript>(
                      buildCampusUserScripts(mode: widget.mode),
                    ),
                    shouldOverrideUrlLoading: (
                      InAppWebViewController controller,
                      NavigationAction navigationAction,
                    ) async {
                      final Uri? uri = navigationAction.request.url?.uriValue;
                      final NavigationActionPolicy decision =
                          evaluateCampusNavigation(uri);
                      if (decision == NavigationActionPolicy.CANCEL) {
                        debugPrint(
                          '[campus_guard] 拦截非校方导航: '
                          '${uri?.scheme ?? ''}://${uri?.host ?? ''}',
                        );
                      }
                      return decision;
                    },
                    onWebViewCreated: (InAppWebViewController controller) {
                      _controller = controller;
                      controller.addJavaScriptHandler(
                        handlerName: 'yunongBridge',
                        callback: (List<dynamic> args) async {
                          await handleCampusBridgeCall(
                            getUrl: () async => (await controller.getUrl())?.uriValue,
                            rawPayload: args.isEmpty ? null : args.first,
                            bridge: _bridge,
                          );
                          return null;
                        },
                      );
                    },
                    onLoadStop: (_, WebUri? url) async {
                      if (mounted) {
                        setState(() => _busy = false);
                      }
                      // 服务端 URL 判阶段：还在 SSO 登录页就**不**启动抓取计时/扫描
                      final host = url?.host ?? '';
                      final path = url?.path ?? '';
                      final onLoginPage = isSsoLoginPage(host, path);
                      if (onLoginPage) {
                        _progress.enterStage('login', DateTime.now());
                      } else {
                        // 已离开登录页：进入"等待卡片"，计时改为无进展兜底（不是绝对 20s）
                        _progress.enterStage('waiting_card', DateTime.now());
                        _markProgress();
                        _startProgressWatchdog();
                        // t98：主路径——Dart 主动拉取状态（不依赖 JS→Dart 桥）
                        _startStatePull();
                      }
                      final term = widget.term;
                      if (term != null && term.isNotEmpty) {
                        // 纵深防御：入口已校验，这里再挡一次；注入语句用 jsonEncode 生成
                        if (!isValidTermFormat(term)) {
                          throw const FetchException(
                            code: 'BAD_INPUT',
                            userHint: '学期格式应形如 2026-2027-1',
                            message: '学期格式非法（只接受 YYYY-YYYY-1/2）',
                          );
                        }
                        await _controller?.evaluateJavascript(
                          source: termAssignmentJs(term),
                        );
                      }
                      // 门户模式 + 已离开登录页：立刻跑一次"自动优先"发现流程
                      if (widget.mode == CampusFetchMode.portalApi && !onLoginPage) {
                        await _controller?.evaluateJavascript(
                          source: 'window.__yunongAutoStart && window.__yunongAutoStart();',
                        );
                      }
                      // 每次导航结束立刻探一次（登录成功后自动进入取数靠这条）
                      await _controller?.evaluateJavascript(
                        source: 'window.__yunongProbeNow && window.__yunongProbeNow();',
                      );
                    },
                    onReceivedError: (
                      _,
                      WebResourceRequest request,
                      WebResourceError error,
                    ) {
                      if (request.isForMainFrame != true) {
                        return;
                      }
                      final String code = classifyWebViewError(
                        error.description,
                        type: error.type.toString(),
                      );
                      _stopGrabLoop();
                      _deliverError(FetchException(
                        code: code,
                        userHint: describeFetchFailure(code),
                        message: error.description,
                      ));
                    },
                  )),
          ),
        ],
      ),
      ),
    );
  }
}

/// t100：导航/文档重建后消费游标必须归零。
///
/// 触发条件（任一）：
/// - `sessionId` 变化：JS 侧新文档会生成新 id；
/// - `eventCount < consumed`：JS 侧 events 变短，说明被重置。
///
/// 为什么需要它：SSO 登录页 → 服务门户是**换文档**，`window.__yunongState` 从 0 开始，
/// 而 Dart 游标停在旧值 → 新事件全被跳过 → 首次登录必失败、重试（不再导航）才好。
int nextConsumedCursor({
  required int consumed,
  required int eventCount,
  String? sessionId,
  String? lastSessionId,
}) {
  if (sessionId != null && sessionId != lastSessionId) {
    return 0;
  }
  if (eventCount < consumed) {
    return 0;
  }
  return consumed;
}
