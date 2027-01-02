// v2 校务入口内嵌浏览器测试（#126：守卫白名单 + 工具栏/进度/拦截横幅/错误重试/无头兜底）。

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/campus/campus_entries.dart';
import 'package:yunong/src/campus/campus_guard.dart';
import 'package:yunong/src/campus/campus_portal_webview_page.dart';
import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/theme/themes.dart';

class _FakePortalController implements CampusPortalWebViewController {
  final List<Uri> loadedUrls = <Uri>[];
  int reloadCalls = 0;
  int goBackCalls = 0;
  int goForwardCalls = 0;
  bool canGoBackValue = false;
  bool canGoForwardValue = false;

  @override
  Future<bool> canGoBack() async => canGoBackValue;

  @override
  Future<bool> canGoForward() async => canGoForwardValue;

  @override
  Future<void> goBack() async {
    goBackCalls += 1;
  }

  @override
  Future<void> goForward() async {
    goForwardCalls += 1;
  }

  @override
  Future<void> loadUrl(Uri url) async {
    loadedUrls.add(url);
  }

  @override
  Future<void> reload() async {
    reloadCalls += 1;
  }

  @override
  Future<void> stopLoading() async {}

  @override
  void dispose() {}
}

class _WebViewHarness {
  final _FakePortalController controller = _FakePortalController();
  CampusPortalWebViewCallbacks? callbacks;
  Uri? initialUrl;
  WebViewEnvironment? environment;

  Widget build(
    BuildContext context,
    Uri url,
    WebViewEnvironment? env,
    CampusPortalWebViewCallbacks cb,
  ) {
    initialUrl = url;
    environment = env;
    callbacks = cb;
    return _HarnessSurface(
      onMount: () => cb.onWebViewCreated(controller),
    );
  }
}

class _HarnessSurface extends StatefulWidget {
  const _HarnessSurface({required this.onMount});

  final VoidCallback onMount;

  @override
  State<_HarnessSurface> createState() => _HarnessSurfaceState();
}

class _HarnessSurfaceState extends State<_HarnessSurface> {
  bool _notified = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_notified) {
        _notified = true;
        widget.onMount();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return const SizedBox.expand(
      child: Center(child: Text('mock-portal-webview')),
    );
  }
}

Widget _wrapWithTheme(
  Widget child, {
  Brightness brightness = Brightness.light,
}) {
  return MaterialApp(
    theme: buildTheme(AppThemeId.minimalBlack, brightness),
    home: Scaffold(body: child),
  );
}

void main() {
  group('campus_guard：五入口与图书馆局域网白名单', () {
    test('全部 5 个 CampusEntry 入口 URL 均被放行', () {
      for (final CampusEntry entry in CampusEntry.values) {
        expect(
          evaluateCampusNavigation(Uri.parse(entry.url)),
          NavigationActionPolicy.ALLOW,
          reason: '${entry.label} (${entry.url}) 必须放行',
        );
      }
      expect(
        evaluateCampusNavigation(Uri.parse('http://10.8.225.101:8013/book/detail?id=42')),
        NavigationActionPolicy.ALLOW,
      );
    });

    test('拦截错误端口、错误协议、其他内网 IP、外域与非 HTTP(S) 协议', () {
      final List<Uri> blocked = <Uri>[
        Uri.parse('http://10.8.225.101:80/'),
        Uri.parse('http://10.8.225.101/'),
        Uri.parse('http://10.8.225.101:8080/#/Home'),
        Uri.parse('https://10.8.225.101:8013/#/Home'),
        Uri.parse('http://10.8.225.102:8013/#/Home'),
        Uri.parse('http://127.0.0.1:8013/'),
        Uri.parse('https://evil.com/steal'),
        Uri.parse('https://evil-ynau.edu.cn/login'),
        Uri.parse('https://ynau.edu.cn.evil.com/login'),
        Uri.parse('javascript:alert(1)'),
        Uri.parse('file:///C:/Windows/win.ini'),
        Uri.parse('data:text/html,<h1>phish</h1>'),
        Uri.parse('intent://scan/#Intent;end'),
      ];
      for (final Uri uri in blocked) {
        expect(
          evaluateCampusNavigation(uri),
          NavigationActionPolicy.CANCEL,
          reason: '必须拦截: $uri',
        );
      }
    });

    test('campusAllowedOriginRules 保持仅校方域且不含通配符或局域网 IP', () {
      final Set<String> rules = campusAllowedOriginRules();
      expect(rules.contains('*'), isFalse);
      expect(rules.any((String r) => r.contains('10.8.225.101')), isFalse);
      expect(
        rules.every((String r) => r.contains('ynau.edu.cn') || r.contains('ynu.edu.cn')),
        isTrue,
      );
    });
  });

  group('CampusPortalWebViewPage Widget', () {
    testWidgets('工具栏展示入口名/域名/本地会话提示，并驱动前进后退刷新回到首页',
        (WidgetTester tester) async {
      final _WebViewHarness harness = _WebViewHarness();

      await tester.pumpWidget(
        _wrapWithTheme(
          CampusPortalWebViewPage(
            entry: CampusEntry.portal,
            webViewBuilder: harness.build,
          ),
        ),
      );
      await tester.pump();

      expect(harness.initialUrl, Uri.parse(CampusEntry.portal.url));
      expect(find.text(CampusEntry.portal.label), findsOneWidget);
      expect(find.text('jwxt.ynau.edu.cn'), findsOneWidget);
      expect(find.text(CampusS.localSessionBadge), findsOneWidget);
      expect(find.byTooltip(CampusS.localSessionTooltip), findsOneWidget);

      // 初始无历史记录，后退/前进不可点
      await tester.tap(find.byKey(const Key('campus-webview-back')));
      await tester.tap(find.byKey(const Key('campus-webview-forward')));
      await tester.pump();
      expect(harness.controller.goBackCalls, 0);
      expect(harness.controller.goForwardCalls, 0);

      // 模拟加载、标题变化及历史栈可后退/前进
      harness.controller.canGoBackValue = true;
      harness.controller.canGoForwardValue = true;
      harness.callbacks!.onLoadStart(Uri.parse('https://jwxt.ynau.edu.cn/xs_main.aspx'));
      harness.callbacks!.onTitleChanged('学生个人中心');
      harness.callbacks!.onLoadStop(Uri.parse('https://jwxt.ynau.edu.cn/xs_main.aspx'));
      await tester.pumpAndSettle();

      expect(find.text('jwxt.ynau.edu.cn · 学生个人中心'), findsOneWidget);

      await tester.tap(find.byKey(const Key('campus-webview-back')));
      await tester.pump();
      expect(harness.controller.goBackCalls, 1);

      await tester.tap(find.byKey(const Key('campus-webview-forward')));
      await tester.pump();
      expect(harness.controller.goForwardCalls, 1);

      await tester.tap(find.byKey(const Key('campus-webview-reload')));
      await tester.pump();
      expect(harness.controller.reloadCalls, 1);

      await tester.tap(find.byKey(const Key('campus-webview-home')));
      await tester.pump();
      expect(harness.controller.loadedUrls, <Uri>[Uri.parse(CampusEntry.portal.url)]);
    });

    testWidgets('加载进度条仅在 0 < progress < 100 时显示',
        (WidgetTester tester) async {
      final _WebViewHarness harness = _WebViewHarness();

      await tester.pumpWidget(
        _wrapWithTheme(
          CampusPortalWebViewPage(
            entry: CampusEntry.scores,
            webViewBuilder: harness.build,
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('campus-webview-progress')), findsNothing);

      harness.callbacks!.onProgressChanged(42);
      await tester.pump();
      final Finder barFinder = find.byKey(const Key('campus-webview-progress'));
      expect(barFinder, findsOneWidget);
      final LinearProgressIndicator bar =
          tester.widget<LinearProgressIndicator>(barFinder);
      expect(bar.minHeight, 2);
      expect(bar.value, closeTo(0.42, 0.001));

      harness.callbacks!.onProgressChanged(100);
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-progress')), findsNothing);

      harness.callbacks!.onProgressChanged(60);
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-progress')), findsOneWidget);

      harness.callbacks!.onLoadStop(Uri.parse(CampusEntry.scores.url));
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-progress')), findsNothing);
    });

    testWidgets('拦截非白名单导航与弹窗并展示可关闭横幅；允许的弹窗在当前页打开',
        (WidgetTester tester) async {
      final _WebViewHarness harness = _WebViewHarness();

      await tester.pumpWidget(
        _wrapWithTheme(
          CampusPortalWebViewPage(
            entry: CampusEntry.portal,
            webViewBuilder: harness.build,
          ),
        ),
      );
      await tester.pump();

      // 外域导航被拦截，且只显示 host 不泄露 query
      expect(
        harness.callbacks!.shouldOverrideUrlLoading(
          Uri.parse('https://evil.com/phish?ticket=secret'),
        ),
        NavigationActionPolicy.CANCEL,
      );
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-blocked-banner')), findsOneWidget);
      expect(find.textContaining('evil.com'), findsOneWidget);
      expect(find.textContaining('secret'), findsNothing);

      // 点击关闭横幅
      await tester.tap(find.byKey(const Key('campus-webview-blocked-dismiss')));
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-blocked-banner')), findsNothing);

      // 非 HTTP(S) 协议被拦截并展示 scheme
      expect(
        harness.callbacks!.shouldOverrideUrlLoading(Uri.parse('javascript:alert(1)')),
        NavigationActionPolicy.CANCEL,
      );
      await tester.pump();
      expect(find.textContaining('javascript:'), findsOneWidget);

      // 弹窗命中未放行 LAN IP -> 返回 false 并更新横幅
      expect(
        await harness.callbacks!.onCreateWindow(Uri.parse('http://10.8.225.102:8013/')),
        isFalse,
      );
      await tester.pump();
      expect(find.textContaining('10.8.225.102:8013'), findsOneWidget);

      // 弹窗命中校内白名单 -> 返回 false 并在当前 WebView loadUrl
      final Uri allowedPopup = Uri.parse('https://jwgl.ynau.edu.cn/STU/cj_default.aspx');
      expect(await harness.callbacks!.onCreateWindow(allowedPopup), isFalse);
      expect(harness.controller.loadedUrls, <Uri>[allowedPopup]);
    });

    testWidgets('网络/HTTP 错误展示错误页（图书馆附带内网/VPN提示），子资源错误不误报，重试可恢复',
        (WidgetTester tester) async {
      final _WebViewHarness harness = _WebViewHarness();

      await tester.pumpWidget(
        _wrapWithTheme(
          CampusPortalWebViewPage(
            entry: CampusEntry.library,
            webViewBuilder: harness.build,
          ),
          brightness: Brightness.dark,
        ),
      );
      await tester.pump();

      // 子资源错误与 <400 状态码不应触发全页错误态
      harness.callbacks!.onReceivedError(
        isForMainFrame: false,
        description: 'net::ERR_CONNECTION_REFUSED',
      );
      harness.callbacks!.onReceivedHttpError(
        isForMainFrame: true,
        statusCode: 302,
      );
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-error-state')), findsNothing);

      // 主框架网络错误
      harness.callbacks!.onReceivedError(
        isForMainFrame: true,
        description: 'net::ERR_CONNECTION_TIMED_OUT',
      );
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-error-state')), findsOneWidget);
      expect(find.text(CampusEntry.library.label), findsWidgets);
      expect(find.text(CampusEntry.library.url), findsOneWidget);
      expect(find.text(CampusS.networkErrorHint), findsOneWidget);
      expect(find.byKey(const Key('campus-webview-library-hint')), findsOneWidget);
      expect(find.text(CampusS.libraryIntranetHint), findsOneWidget);

      // 点击重试：清除错误态并触发 controller.reload()
      await tester.tap(find.byKey(const Key('campus-webview-retry')));
      await tester.pump();
      expect(harness.controller.reloadCalls, 1);
      expect(find.byKey(const Key('campus-webview-error-state')), findsNothing);

      // 主框架 HTTP >= 400 错误
      harness.callbacks!.onReceivedHttpError(
        isForMainFrame: true,
        statusCode: 502,
      );
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-error-state')), findsOneWidget);
      expect(find.text(CampusS.httpErrorHint(502)), findsOneWidget);
    });

    testWidgets('切换入口（ValueKey）正确加载各入口标签与 URL', (WidgetTester tester) async {
      for (final CampusEntry entry in <CampusEntry>[
        CampusEntry.portal,
        CampusEntry.scores,
        CampusEntry.library,
        CampusEntry.software,
      ]) {
        final _WebViewHarness harness = _WebViewHarness();
        await tester.pumpWidget(
          _wrapWithTheme(
            CampusPortalWebViewPage(
              key: ValueKey<CampusEntry>(entry),
              entry: entry,
              webViewBuilder: harness.build,
            ),
          ),
        );
        await tester.pump();

        expect(harness.initialUrl, Uri.parse(entry.url));
        expect(find.text(entry.label), findsOneWidget);
      }
    });

    testWidgets('无头测试环境（无原生 WebView 平台）渲染安全兜底页而不崩溃',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        _wrapWithTheme(
          const CampusPortalWebViewPage(entry: CampusEntry.library),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('campus-webview-error-state')), findsOneWidget);
      expect(find.text(CampusEntry.library.label), findsWidgets);
      expect(find.text(CampusEntry.library.url), findsOneWidget);
      expect(find.text(CampusS.webViewUnavailableHint), findsOneWidget);
      expect(find.text(CampusS.libraryIntranetHint), findsOneWidget);

      await tester.tap(find.byKey(const Key('campus-webview-retry')));
      await tester.pump();
      expect(find.byKey(const Key('campus-webview-error-state')), findsOneWidget);
    });

    testWidgets('environmentLoader 异常时展示可读错误态而不抛出未捕获异常',
        (WidgetTester tester) async {
      final _WebViewHarness harness = _WebViewHarness();
      await tester.pumpWidget(
        _wrapWithTheme(
          CampusPortalWebViewPage(
            entry: CampusEntry.software,
            webViewBuilder: harness.build,
            environmentLoader: () async => throw StateError('WebView2 missing'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('campus-webview-error-state')), findsOneWidget);
      expect(find.text(CampusS.webViewUnavailableHint), findsOneWidget);
    });

    testWidgets('窄屏 360px 宽度下工具栏与拦截横幅无布局溢出',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final _WebViewHarness harness = _WebViewHarness();
      await tester.pumpWidget(
        _wrapWithTheme(
          CampusPortalWebViewPage(
            entry: CampusEntry.library,
            webViewBuilder: harness.build,
          ),
        ),
      );
      await tester.pump();
      harness.callbacks!.shouldOverrideUrlLoading(Uri.parse('https://evil.com/'));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text(CampusEntry.library.label), findsOneWidget);
      expect(find.byKey(const Key('campus-webview-privacy-badge')), findsOneWidget);
      expect(find.byKey(const Key('campus-webview-blocked-banner')), findsOneWidget);
    });
  });
}
