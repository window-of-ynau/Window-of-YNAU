// v2 校务 WebView 安全加固与可靠性 P0/P1 回归测试（完全离线，无原生 WebView2/Rust 依赖）。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/campus/campus_bridge.dart';
import 'package:yunong/src/campus/campus_guard.dart';
import 'package:yunong/src/campus/capture_log.dart';
import 'package:yunong/src/campus/portal_api.dart';
import 'package:yunong/src/campus/session_clear.dart';
import 'package:yunong/src/campus/timetable_page.dart';
import 'package:yunong/src/campus/webview_fetcher.dart';
import 'package:yunong/src/core/app_paths.dart';
import 'package:yunong/src/core/debug_flags.dart';
import 'package:yunong/src/core/ffi_bindings.dart';
import 'package:yunong/src/core/timetable_service.dart';

class _RecordingCore implements CoreApi {
  final List<(String, String)> savedTermStarts = <(String, String)>[];

  @override
  String get version => 'test';

  @override
  CoreEnvelope setTermStart({
    required String term,
    required String startsOn,
    required String dbPath,
  }) {
    savedTermStarts.add((term, startsOn));
    return CoreEnvelope(ok: true, data: <String, dynamic>{
      'term': term,
      'starts_on': startsOn,
    });
  }

  @override
  CoreEnvelope exportIcs({
    required String term,
    required String outPath,
    required String dbPath,
  }) =>
      const CoreEnvelope(ok: true, data: <String, dynamic>{});

  @override
  CoreEnvelope importScheduleJson({
    required String json,
    required String term,
    required String dbPath,
  }) =>
      const CoreEnvelope(ok: true, data: <String, dynamic>{});

  @override
  CoreEnvelope importTimetable({
    required String html,
    required String term,
    required String dbPath,
  }) =>
      const CoreEnvelope(ok: true, data: <String, dynamic>{});

  @override
  CoreEnvelope listCourses({required String term, required String dbPath}) =>
      const CoreEnvelope(ok: true, data: <String, dynamic>{'courses': <dynamic>[]});

  @override
  CoreEnvelope listTerms({required String dbPath}) =>
      const CoreEnvelope(ok: true, data: <String, dynamic>{'terms': <dynamic>[]});
}

void main() {
  tearDown(DebugFlags.reset);

  group('campus_guard：导航白名单与 UserScript 源限制', () {
    test('evaluateCampusNavigation 放行校方 HTTP(S) 并拦截外域与非 HTTP(S) 协议', () {
      expect(
        evaluateCampusNavigation(Uri.parse('https://ssoo.ynau.edu.cn/lyuapServer/login')),
        NavigationActionPolicy.ALLOW,
      );
      expect(
        evaluateCampusNavigation(Uri.parse('https://one.ynau.edu.cn/#/index5')),
        NavigationActionPolicy.ALLOW,
      );
      expect(
        evaluateCampusNavigation(Uri.parse('https://jwxt.ynau.edu.cn/DefaultStu')),
        NavigationActionPolicy.ALLOW,
      );
      expect(
        evaluateCampusNavigation(Uri.parse('http://software.ynau.edu.cn/')),
        NavigationActionPolicy.ALLOW,
      );

      for (final Uri blocked in <Uri>[
        Uri.parse('https://evil.com/steal'),
        Uri.parse('https://evil-ynau.edu.cn/login'),
        Uri.parse('https://ynau.edu.cn.evil.com/login'),
        Uri.parse('javascript:alert(1)'),
        Uri.parse('file:///C:/Windows/win.ini'),
        Uri.parse('data:text/html,<h1>phish</h1>'),
        Uri.parse('intent://scan/#Intent;end'),
      ]) {
        expect(
          evaluateCampusNavigation(blocked),
          NavigationActionPolicy.CANCEL,
          reason: '必须拦截非校方/非 HTTP(S) URI: $blocked',
        );
      }
      expect(evaluateCampusNavigation(null), NavigationActionPolicy.CANCEL);
    });

    test('buildCampusUserScripts 所有脚本必须绑定受限校方 allowedOriginRules（禁止 *）', () {
      for (final CampusFetchMode mode in CampusFetchMode.values) {
        final List<UserScript> scripts = buildCampusUserScripts(mode: mode);
        expect(scripts, isNotEmpty);
        for (final UserScript script in scripts) {
          expect(script.allowedOriginRules, isNotEmpty);
          expect(
            script.allowedOriginRules.contains('*'),
            isFalse,
            reason: 'UserScript 禁止通配符 * 注入',
          );
          expect(
            script.allowedOriginRules.every(
              (String rule) => rule.contains('ynau.edu.cn') || rule.contains('ynu.edu.cn'),
            ),
            isTrue,
            reason: 'allowedOriginRules 只允许校方域名: ${script.allowedOriginRules}',
          );
        }
      }
    });

    test('yunongBridge 调用方来源校验：拒绝外域/非法协议/读取失败，放行校方源', () async {
      final List<FetchedPage> fetched = <FetchedPage>[];
      final CampusBridge bridge = CampusBridge(
        onFetched: fetched.add,
        onError: (FetchException _) {},
        minHtmlLength: 0,
        requireTimetableKeyword: false,
      );
      const String payload = '{"type":"timetable","html":"<table/>","path":"/t"}';

      // 外域伪造消息必须拒绝
      expect(
        await handleCampusBridgeCall(
          getUrl: () async => Uri.parse('https://evil.com/phish'),
          rawPayload: payload,
          bridge: bridge,
        ),
        isFalse,
      );
      // javascript: / null / 抛异常必须拒绝
      expect(
        await handleCampusBridgeCall(
          getUrl: () async => Uri.parse('javascript:void(0)'),
          rawPayload: payload,
          bridge: bridge,
        ),
        isFalse,
      );
      expect(
        await handleCampusBridgeCall(
          getUrl: () async => null,
          rawPayload: payload,
          bridge: bridge,
        ),
        isFalse,
      );
      expect(
        await handleCampusBridgeCall(
          getUrl: () async => throw StateError('controller disposed'),
          rawPayload: payload,
          bridge: bridge,
        ),
        isFalse,
      );
      expect(fetched, isEmpty);

      // 校方源放行
      expect(
        await handleCampusBridgeCall(
          getUrl: () async => Uri.parse('https://one.ynau.edu.cn/#/index5'),
          rawPayload: payload,
          bridge: bridge,
        ),
        isTrue,
      );
      expect(fetched, hasLength(1));
    });

    test('活跃 WebView 追踪与 closeActiveWebViewsForSessionClear 优雅释放', () async {
      int closedCount = 0;
      final ActiveWebViewHandle h1 = WebViewSchoolFetcher.registerActiveWebViewForTest(() async {
        closedCount += 1;
      });
      final ActiveWebViewHandle h2 = WebViewSchoolFetcher.registerActiveWebViewForTest(() async {
        closedCount += 1;
      });
      addTearDown(() {
        WebViewSchoolFetcher.unregisterActiveWebViewForTest(h1);
        WebViewSchoolFetcher.unregisterActiveWebViewForTest(h2);
      });

      expect(WebViewSchoolFetcher.activeWebViewCount, greaterThanOrEqualTo(2));
      await WebViewSchoolFetcher.closeActiveWebViewsForSessionClear(
        settleDelay: Duration.zero,
      );
      expect(closedCount, 2);
      expect(WebViewSchoolFetcher.activeWebViewCount, 0);
    });

    testWidgets('PopScope 返回键仅关闭 CampusWebViewPage 并立刻触发单次 CANCELLED（不误 pop 上级页）',
        (WidgetTester tester) async {
      final List<FetchException> errors = <FetchException>[];
      final GlobalKey<NavigatorState> navKey = GlobalKey<NavigatorState>();

      await tester.pumpWidget(MaterialApp(
        navigatorKey: navKey,
        home: const Scaffold(body: Text('主页面还在')),
      ));
      await tester.pumpAndSettle();

      // 用 PopScope 包裹的页面模拟 push（不实际渲染原生 WebView，通过 PopScope 验证退出行为）
      // 直接挂载 CampusWebViewPage 时，Windows 下 _environment 为 null 显示等待文案（不触碰原生通道）。
      navKey.currentState!.push<void>(MaterialPageRoute<void>(
        builder: (BuildContext _) => CampusWebViewPage(
          entryUrl: 'https://ssoo.ynau.edu.cn/lyuapServer/login',
          mode: CampusFetchMode.portalApi,
          onFetched: (FetchedPage _) {},
          onFetchedSchedule: (ScheduleApiResult _) {},
          onError: errors.add,
          webViewOverride: const Center(child: Text('mock webview')),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('登录校务系统'), findsOneWidget);

      // 模拟系统返回键
      await navKey.currentState!.maybePop();
      await tester.pumpAndSettle();

      expect(find.text('主页面还在'), findsOneWidget, reason: '不得误 pop 主页面');
      expect(find.text('登录校务系统'), findsNothing);
      expect(errors, hasLength(1), reason: '必须立刻且仅触发一次 CANCELLED');
      expect(errors.single.code, 'CANCELLED');
    });
  });

  group('portal_api：修复 ReferenceError、防并发探测风暴与禁止空 catch', () {
    test('kPortalScheduleScript 显式定义 autoStart()、具备单飞锁 PROBING 与定时器停止函数', () {
      expect(
        kPortalScheduleScript.contains('function autoStart()'),
        isTrue,
        reason: 'watchStage 调用的 autoStart() 必须已定义，消除 ReferenceError',
      );
      expect(
        kPortalScheduleScript.contains('var PROBING = false;'),
        isTrue,
        reason: 'probeUnprobed 必须有单飞并发锁，防止 500ms rescan 叠加探测风暴',
      );
      expect(kPortalScheduleScript.contains('if (TEMPLATE || PROBING) { return; }'), isTrue);
      expect(kPortalScheduleScript.contains('function stopDiscoveryTimers()'), isTrue);
      expect(kPortalScheduleScript.contains('clearInterval(RESCAN_TIMER)'), isTrue);
      expect(kPortalScheduleScript.contains('clearInterval(WATCH_TIMER)'), isTrue);
      // 禁止残余空 catch {} 静默吞异常（过滤掉 // 行注释后再校验代码本身）
      final String scriptCodeOnly = kPortalScheduleScript
          .split('\n')
          .where((String line) => !line.trimLeft().startsWith('//'))
          .join('\n');
      expect(
        RegExp(r'catch\s*\([^)]*\)\s*\{\s*\}').hasMatch(scriptCodeOnly),
        isFalse,
        reason: 'kPortalScheduleScript 中不允许空 catch {} 静默吞异常',
      );
    });

    test('portal_api.expandWeeks 与 parseTermStart 已接入修复版解析器', () {
      expect(
        expandWeeks('1-8单,2-16双'),
        <int>{1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16},
      );
      expect(parseTermStart('2026-02-31'), isNull);
      expect(parseTermStart('2026-09-07'), DateTime(2026, 9, 7));
    });
  });

  group('session_clear：Windows 锁文件延迟清理与 Android 路径护栏', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('yunong_v2_sec_');
      AppPaths.initDataRoot(
        env: const <String, String>{},
        args: <String>['--data-dir=${temp.path}'],
      );
    });

    tearDown(() {
      AppPaths.initDataRoot(env: const <String, String>{}, args: const <String>[]);
      if (temp.existsSync()) {
        temp.deleteSync(recursive: true);
      }
    });

    test('Windows 文件锁（errno 5 / errno 32）写入 .clear-webview-pending 并在启动时补删', () async {
      final String sep = Platform.pathSeparator;
      final Directory wvDir = Directory(AppPaths.webViewDataDir)..createSync(recursive: true);
      File('${wvDir.path}${sep}Cookies').writeAsStringSync('cookie');
      final File db = File(AppPaths.databasePath)
        ..createSync(recursive: true)
        ..writeAsStringSync('KEEP-DB');

      int beforeDeleteCalls = 0;
      int cookieCalls = 0;
      final CampusSessionClearResult lockedResult = await CampusSessionClearService(
        beforeDelete: () async {
          beforeDeleteCalls += 1;
        },
        deleteDir: (Directory _) async {
          throw FileSystemException(
            'Deletion failed',
            wvDir.path,
            const OSError('Access is denied.', 5),
          );
        },
        clearCookies: () async {
          cookieCalls += 1;
          return true;
        },
        isAndroidOverride: false,
      ).clear();

      expect(beforeDeleteCalls, 1, reason: '删除前必须先关闭活跃 WebView');
      expect(lockedResult.ok, isTrue);
      expect(lockedResult.pending, isTrue, reason: '目录被锁时应标记 pending=true');
      expect(lockedResult.cookiesCleared, isTrue);
      expect(cookieCalls, 1);

      final File marker = File(CampusSessionClearService.pendingMarkerPath());
      expect(marker.existsSync(), isTrue, reason: '必须落盘 .clear-webview-pending 标记');

      // 模拟下次应用启动：WebView2 尚未初始化，执行 clearPendingOnStartup()
      final bool cleaned = await CampusSessionClearService.clearPendingOnStartup();
      expect(cleaned, isTrue);
      expect(wvDir.existsSync(), isFalse, reason: '启动时必须删掉遗留的 webview2 目录');
      expect(marker.existsSync(), isFalse, reason: '清理完成后必须移除标记文件');
      expect(db.readAsStringSync(), 'KEEP-DB', reason: '绝不触碰 SQLite 数据库');
    });

    test('isLockedError 识别 Windows errno 5 / errno 32', () {
      expect(
        CampusSessionClearService.isLockedError(
          const FileSystemException('err', 'p', OSError('Access denied', 5)),
        ),
        isTrue,
      );
      expect(
        CampusSessionClearService.isLockedError(
          const FileSystemException('err', 'p', OSError('Sharing violation', 32)),
        ),
        isTrue,
      );
      expect(
        CampusSessionClearService.isLockedError(
          const FileSystemException('err', 'p', OSError('No such file', 2)),
        ),
        isFalse,
      );
    });

    test('clearPendingOnStartup 拒绝被篡改指向数据根的标记文件', () async {
      final File db = File(AppPaths.databasePath)
        ..createSync(recursive: true)
        ..writeAsStringSync('KEEP-DB');
      final File marker = File(CampusSessionClearService.pendingMarkerPath())
        ..writeAsStringSync(AppPaths.dataDir, flush: true);

      final bool cleaned = await CampusSessionClearService.clearPendingOnStartup();
      expect(cleaned, isFalse);
      expect(marker.existsSync(), isFalse);
      expect(Directory(AppPaths.dataDir).existsSync(), isTrue);
      expect(db.readAsStringSync(), 'KEEP-DB');
    });

    test('Android 路径护栏：webview2 目录不存在或路径不同时仍允许清 Cookie，但仍保护数据根与数据库', () async {
      int cookieCalls = 0;
      final CampusSessionClearResult androidOk = await CampusSessionClearService(
        webViewDataDir: '/data/user/0/cn.ynau.yunong/app_webview',
        databasePath: AppPaths.databasePath,
        isAndroidOverride: true,
        clearCookies: () async {
          cookieCalls += 1;
          return true;
        },
      ).clear();

      expect(androidOk.ok, isTrue);
      expect(androidOk.cookiesCleared, isTrue);
      expect(cookieCalls, 1);

      // Android 上若误传 dataDir 本身，仍必须拦截！
      final CampusSessionClearResult androidBlocked = await CampusSessionClearService(
        webViewDataDir: AppPaths.dataDir,
        databasePath: AppPaths.databasePath,
        isAndroidOverride: true,
        clearCookies: () async {
          cookieCalls += 1;
          return true;
        },
      ).clear();
      expect(androidBlocked.ok, isFalse);
      expect(cookieCalls, 1, reason: '危险路径必须被拒绝');
    });
  });

  group('capture_log：脱敏不误伤课程名 + 覆盖 CAS Cookie 与 HTML PII', () {
    test('保留课程名 name="高等数学"，精确脱敏 CAS 凭据与常见 HTML PII', () {
      const String sample =
          'course name="高等数学" {"name":"大学英语"} '
          'JSESSIONID=ABC123XYZ; CASTGC=TGT-999-abc; MOD_AUTH_CAS=MOD-888; '
          'route=node01_secret; ticket=ST-777-zzz '
          '姓名：张三 名字：李四 studentName="王五" student_name="赵六" realName="钱七" '
          '<td>学号</td><td>20231122</td> '
          '<td>身份证</td><td>53010220040506123X</td> '
          '<td>手机</td><td>13812345678</td>';

      final String out = CaptureLog.sanitize(sample);

      // 课程名原样保留
      expect(out, contains('name="高等数学"'));
      expect(out, contains('"name":"大学英语"'));

      // 全部敏感值不得泄漏
      for (final String secret in <String>[
        'ABC123XYZ',
        'TGT-999-abc',
        'MOD-888',
        'node01_secret',
        'ST-777-zzz',
        '张三',
        '李四',
        '王五',
        '赵六',
        '钱七',
        '20231122',
        '53010220040506123X',
        '13812345678',
      ]) {
        expect(out, isNot(contains(secret)), reason: '敏感字段未脱敏：$secret\n$out');
      }
    });
  });

  group('timetable_page：_editTermStart 持久化与 Release 隐藏调试按钮', () {
    testWidgets('Release 模式（DebugFlags.override = false）严格隐藏调试/样本按钮',
        (WidgetTester tester) async {
      DebugFlags.override = false;
      final _RecordingCore core = _RecordingCore();
      final TimetableService service = TimetableService(core: core, dbPath: '/tmp/rel.db');

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: TimetablePage(service: service)),
      ));
      await tester.pumpAndSettle();

      expect(find.text('导入内置样本'), findsNothing);
      expect(find.text('模拟页面改版'), findsNothing);
      expect(find.text('从剪贴板导入'), findsNothing);
      // 正常功能按钮仍在
      expect(find.text('登录并抓取课表'), findsOneWidget);
      expect(find.text('导出到日历'), findsOneWidget);
    });

    testWidgets('_editTermStart 选择日期后真正调用 setTermStart 持久化并刷新 UI',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final _RecordingCore core = _RecordingCore();
      final TimetableService service = TimetableService(core: core, dbPath: '/tmp/edit.db');

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: TimetablePage(service: service, initialTerm: '2026-2027-1')),
      ));
      await tester.pumpAndSettle();

      // 先点校历建议横幅上的「选择开学日」（走 _editTermStart）
      await tester.tap(find.text('选择开学日'));
      await tester.pumpAndSettle();

      // 在日期选择器里点第 14 天（2026-09-14 周一），然后点确定
      await tester.tap(find.text('14'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      expect(core.savedTermStarts, hasLength(1), reason: '_editTermStart 必须调用 setTermStart 保存');
      expect(core.savedTermStarts.single.$1, '2026-2027-1');
      expect(core.savedTermStarts.single.$2, '2026-09-14');
      expect(find.textContaining('学期开始日 2026-09-14'), findsOneWidget);
    });
  });
}
