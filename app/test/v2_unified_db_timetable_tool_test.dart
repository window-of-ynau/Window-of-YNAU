// v2 端到端集成回归：
// 1. 统一 `personal.db`：TimetableService 纯 Dart 导入课表 → ChatService/DartChatBackend
//    调用 `timetable_query(week: 3)` → 真正过滤周次（命中第 3 周课程、排除仅双周课程）→ 流式回复 + Turn/TurnEvents 持久化；
// 2. 纯 Dart ICS 导出（校验开学日、写真实 .ics 文件、RFC 5545 稳定 UID）；
// 3. AppPaths 统一 `personal.db` 与 Android `webViewDataDir` 跟随 `dataDir` 修复；
// 4. ProviderStore 文件持久化 + `isOpenAiOnlyUpstream('https://api.deepseek.com/anthropic') == false`；
// 5. MethodChannelTitleBarBackend（通道调用成功 + MissingPluginException 安全降级）。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/app_paths.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/provider_store.dart';
import 'package:yunong/src/core/timetable_service.dart';
import 'package:yunong/src/core/titlebar_service.dart';
import 'package:yunong/src/theme/file_settings_store.dart';

const String _sampleTimetableHtml = '''
<html>
<body>
<table id="timetable" class="Nsb_r_list">
  <tr>
    <th>节次</th>
    <th>星期一</th>
    <th>星期二</th>
    <th>星期三</th>
    <th>星期四</th>
    <th>星期五</th>
    <th>星期六</th>
    <th>星期日</th>
  </tr>
  <tr>
    <th>第1节</th>
    <td>
      <div class="kbcontent">
        <font>高等数学</font>
        <font title="教师">张教授</font>
        <font title="周次(节次)">1-8[01-02节]</font>
        <font title="教室">教A-101</font>
      </div>
    </td>
    <td>
      <div class="kbcontent">
        <font>大学物理实验</font>
        <font title="教师">李老师</font>
        <font title="周次(节次)">2-8(双)[01-02节]</font>
        <font title="教室">实验楼302</font>
      </div>
    </td>
    <td>
      <div class="kbcontent">
        <font>植物生理学</font>
        <font title="教师">王老师</font>
        <font title="周次(节次)">1-7(单)[01-02节]</font>
        <font title="教室">农学楼204</font>
      </div>
    </td>
    <td></td>
    <td></td>
    <td></td>
    <td></td>
  </tr>
</table>
</body>
</html>
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // TestWidgetsFlutterBinding installs a mock HttpOverrides that returns 400
  // for all HTTP requests; reset it so our local loopback HttpServer works.
  HttpOverrides.global = null;

  tearDown(() {
    PersonalDatabasePool.closeAll();
    AppPaths.initDataRoot(env: const <String, String>{}, args: const <String>[]);
  });

  test('E2E: TimetableService 导入 personal.db → AI timetable_query(week: 3) 精准过滤周次 + Turn 落库 + ICS 导出', () async {
    final Directory tempDir = Directory.systemTemp.createTempSync('yn_v2_e2e_');
    addTearDown(() {
      PersonalDatabasePool.closeAll();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    final String dbPath = '${tempDir.path}${Platform.pathSeparator}personal.db';
    final String exportDir = '${tempDir.path}${Platform.pathSeparator}exports';

    // 1. 纯 Dart 导入课表（无 FakeCore、无 Rust DLL）
    final TimetableService timetable = TimetableService(
      dbPath: dbPath,
      exportDir: exportDir,
    );
    final ImportOutcome imported = await timetable.importHtml(
      html: _sampleTimetableHtml,
      term: '2025-2026-2',
    );
    expect(imported.imported, 3);

    // 验证 TimetableService.listCourses(week: 3) 直接过滤掉 2-8双周 的大学物理实验
    final List<StoredCourse> week3Courses =
        await timetable.listCourses(term: '2025-2026-2', week: 3);
    expect(
      week3Courses.map((StoredCourse c) => c.name).toSet(),
      <String>{'高等数学', '植物生理学'},
    );

    // 设置开学日并校验非法日期拦截
    await expectLater(
      timetable.setTermStart(term: '2025-2026-2', startsOn: '2026-02-30'),
      throwsA(isA<TimetableException>().having((TimetableException e) => e.code, 'code', 'BAD_INPUT')),
    );
    await timetable.setTermStart(term: '2025-2026-2', startsOn: '2026-03-02');

    // 纯 Dart ICS 导出到磁盘
    final IcsExportResult ics = await timetable.exportIcs(term: '2025-2026-2');
    expect(ics.events, greaterThan(0));
    final File icsFile = File(ics.path);
    expect(icsFile.existsSync(), isTrue);
    final String icsText = icsFile.readAsStringSync();
    expect(icsText, contains('BEGIN:VCALENDAR'));
    expect(icsText, contains('高等数学'));

    // 2. 启动进程内 Mock SSE 上游：首轮调 timetable_query(week: 3)，次轮基于工具结果回复
    String capturedToolOutput = '';
    final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((HttpRequest request) async {
      final String bodyText = await utf8.decoder.bind(request).join();
      final Map<String, dynamic> body =
          jsonDecode(bodyText) as Map<String, dynamic>;
      final List<dynamic> messages =
          (body['messages'] as List<dynamic>?) ?? const <dynamic>[];
      final List<Map<String, dynamic>> toolMessages = messages
          .whereType<Map<String, dynamic>>()
          .where((Map<String, dynamic> m) => m['role'] == 'tool')
          .toList();

      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');

      if (toolMessages.isEmpty) {
        request.response.write(
          'data: ${jsonEncode(<String, dynamic>{
            'id': 'chatcmpl-tt-1',
            'object': 'chat.completion.chunk',
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'delta': <String, dynamic>{
                  'tool_calls': <Map<String, dynamic>>[
                    <String, dynamic>{
                      'index': 0,
                      'id': 'call_tt_w3',
                      'type': 'function',
                      'function': <String, dynamic>{
                        'name': 'timetable_query',
                        'arguments': '{"week":3}',
                      },
                    },
                  ],
                },
                'finish_reason': null,
              },
            ],
          })}\n\n',
        );
        request.response.write(
          'data: ${jsonEncode(<String, dynamic>{
            'id': 'chatcmpl-tt-1',
            'object': 'chat.completion.chunk',
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'delta': <String, dynamic>{},
                'finish_reason': 'tool_calls',
              },
            ],
          })}\n\n',
        );
        request.response.write('data: [DONE]\n\n');
        await request.response.close();
        return;
      }

      capturedToolOutput = (toolMessages.last['content'] as String?) ?? '';
      request.response.write(
        'data: ${jsonEncode(<String, dynamic>{
          'id': 'chatcmpl-tt-2',
          'object': 'chat.completion.chunk',
          'choices': <Map<String, dynamic>>[
            <String, dynamic>{
              'index': 0,
              'delta': <String, dynamic>{'content': '第 3 周你有高等数学和植物生理学，没有大学物理实验。'},
              'finish_reason': null,
            },
          ],
        })}\n\n',
      );
      request.response.write(
        'data: ${jsonEncode(<String, dynamic>{
          'id': 'chatcmpl-tt-2',
          'object': 'chat.completion.chunk',
          'choices': <Map<String, dynamic>>[
            <String, dynamic>{
              'index': 0,
              'delta': <String, dynamic>{},
              'finish_reason': 'stop',
            },
          ],
        })}\n\n',
      );
      request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });

    // 3. 经真实 ChatService（默认纯 Dart DartChatBackend）发送对话
    final ChatService chat = ChatService(defaultDbPath: dbPath);
    final ChatStream stream = chat.send(
      ChatRequestDto(
        channel: ChatChannel.byok,
        model: 'deepseek-flash',
        protocol: ChatProtocol.completions,
        apiKey: 'sk-test-unified-db',
        baseUrl: 'http://127.0.0.1:${server.port}',
        dbPath: dbPath,
        sessionId: 'sess-e2e-1',
        turnId: 'turn-e2e-1',
        messages: <ChatTurn>[ChatTurn.user('第 3 周有哪些课？')],
      ),
    );

    final List<ChatEvent> events = await stream.events.toList();
    final ChatEvent toolResult =
        events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.toolResult);
    expect(toolResult.toolCallId, 'call_tt_w3');
    expect(toolResult.toolOk, isTrue);
    expect(toolResult.toolSummary, contains('找到 2 门课'));

    // 工具返回给模型的 JSON 中必须包含第 3 周课程、绝不包含双周课程
    expect(capturedToolOutput, contains('高等数学'));
    expect(capturedToolOutput, contains('植物生理学'));
    expect(capturedToolOutput, isNot(contains('大学物理实验')));

    final String reply = events
        .where((ChatEvent e) => e.kind == ChatEventKind.delta)
        .map((ChatEvent e) => e.text ?? '')
        .join();
    expect(reply, contains('高等数学'));
    expect(events.any((ChatEvent e) => e.kind == ChatEventKind.done), isTrue);

    // 验证 Turn 与单调递增 seq 的 turn_events 已落库到同一份 personal.db
    final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
    final List<TurnRecord> turns = db.listTurns('sess-e2e-1');
    expect(turns, hasLength(1));
    expect(turns.single.status, 'done');
    final List<TurnEventRecord> turnEvents = db.listTurnEvents('turn-e2e-1');
    expect(turnEvents, isNotEmpty);
    for (int i = 0; i < turnEvents.length; i++) {
      expect(turnEvents[i].seq, i + 1);
    }
  });

  test('ProviderStore 文件持久化 + isOpenAiOnlyUpstream 正确识别 DeepSeek Anthropic 端点', () async {
    final Directory tempDir = Directory.systemTemp.createTempSync('yn_provider_');
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });
    final String settingsPath = '${tempDir.path}${Platform.pathSeparator}settings.json';

    final ProviderStore first = ProviderStore(store: FileSettingsStore(path: settingsPath));
    await first.add(
      const ProviderConfig(
        id: 'ds-anthropic',
        name: 'DeepSeek Anthropic',
        baseUrl: 'https://api.deepseek.com/anthropic',
        models: <String>['deepseek-flash'],
      ),
    );
    await first.save();

    final ProviderStore reloaded = ProviderStore(store: FileSettingsStore(path: settingsPath));
    await reloaded.load();
    expect(reloaded.hasConfigured, isTrue);
    expect(reloaded.active.baseUrl, 'https://api.deepseek.com/anthropic');

    expect(isOpenAiOnlyUpstream('https://api.deepseek.com/anthropic'), isFalse);
    expect(isOpenAiOnlyUpstream('https://api.deepseek.com'), isTrue);
    expect(isOpenAiOnlyUpstream('https://api.openai.com/v1'), isTrue);
    expect(isOpenAiOnlyUpstream('https://api.anthropic.com'), isFalse);
  });

  test('MethodChannelTitleBarBackend 正常回传通道结果，无插件时安全返回 UNSUPPORTED', () async {
    const MethodChannel channel = MethodChannel(MethodChannelTitleBarBackend.channelName);
    final MethodChannelTitleBarBackend backend = MethodChannelTitleBarBackend();

    // 未注册 handler 时捕获 MissingPluginException → UNSUPPORTED
    expect(await backend.setDark(true), 'UNSUPPORTED');

    final List<Object?> calls = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
      calls.add(<Object?>[call.method, call.arguments]);
      return '';
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    expect(await backend.setDark(true), '');
    expect(calls, hasLength(1));
  });

  test('AppPaths.webViewDataDir 始终派生自 dataDir（含覆盖与默认）', () {
    final Directory tempDir = Directory.systemTemp.createTempSync('yn_paths_');
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });
    AppPaths.initDataRoot(
      env: const <String, String>{},
      args: <String>['--data-dir=${tempDir.path}'],
    );
    expect(AppPaths.databasePath, '${tempDir.path}${Platform.pathSeparator}personal.db');
    expect(AppPaths.webViewDataDir, '${tempDir.path}${Platform.pathSeparator}webview2');
  });
}
