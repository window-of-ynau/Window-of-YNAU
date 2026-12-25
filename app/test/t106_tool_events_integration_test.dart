// t106（v2 纯 Dart）：进程内 Mock SSE 上游 + 真实 DartChatBackend + 真实 personal.db，
// 零 Rust DLL、零 skip 验证工具事件顺序、call_id 配对、终态、失败码与空结果路径。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/chat/tool_call_card.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/memory_service.dart';

Future<HttpServer> _startToolMockServer({required String mode}) async {
  final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((HttpRequest request) async {
    final String bodyText = await utf8.decoder.bind(request).join();
    final Map<String, dynamic> body =
        jsonDecode(bodyText) as Map<String, dynamic>;
    final List<dynamic> messages =
        (body['messages'] as List<dynamic>?) ?? const <dynamic>[];
    final bool hasToolResult = messages.any(
      (dynamic m) => m is Map<String, dynamic> && m['role'] == 'tool',
    );

    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');

    if (!hasToolResult) {
      // Round 1: emit a tool_call
      final String argsJson = mode == 'tool-fail'
          ? '{"query":""}'
          : '{"query":"雨伞"}';
      final Map<String, dynamic> callChunk = <String, dynamic>{
        'id': 'chatcmpl-round1',
        'object': 'chat.completion.chunk',
        'choices': <Map<String, dynamic>>[
          <String, dynamic>{
            'index': 0,
            'delta': <String, dynamic>{
              'tool_calls': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'id': 'call_1',
                  'type': 'function',
                  'function': <String, dynamic>{
                    'name': 'memory_search',
                    'arguments': argsJson,
                  },
                },
              ],
            },
            'finish_reason': null,
          },
        ],
      };
      request.response.write('data: ${jsonEncode(callChunk)}\n\n');
      request.response.write(
        'data: ${jsonEncode(<String, dynamic>{
          'id': 'chatcmpl-round1',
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

    // Round 2: stream final answer tokens + done
    final Map<String, dynamic> toolMsg = messages
        .whereType<Map<String, dynamic>>()
        .lastWhere((Map<String, dynamic> m) => m['role'] == 'tool');
    final String toolContent = (toolMsg['content'] as String?) ?? '';
    final List<String> replyParts = toolContent.contains('黑色')
        ? const <String>['根据', '你的', '本地', '记忆', '，', '雨伞', '是', '黑色的。']
        : const <String>['本地', '记忆', '里', '暂时', '没有', '找到', '相关', '记录。'];

    for (final String piece in replyParts) {
      request.response.write(
        'data: ${jsonEncode(<String, dynamic>{
          'id': 'chatcmpl-round2',
          'object': 'chat.completion.chunk',
          'choices': <Map<String, dynamic>>[
            <String, dynamic>{
              'index': 0,
              'delta': <String, dynamic>{'content': piece},
              'finish_reason': null,
            },
          ],
        })}\n\n',
      );
    }
    request.response.write(
      'data: ${jsonEncode(<String, dynamic>{
        'id': 'chatcmpl-round2',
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
  return server;
}

Future<List<String>> _runOnce({
  required String mode,
  required String dbFile,
}) async {
  final HttpServer server = await _startToolMockServer(mode: mode);
  addTearDown(() => server.close(force: true));

  final String request = ChatRequestDto(
    channel: ChatChannel.byok,
    model: 'deepseek-flash',
    protocol: ChatProtocol.completions,
    apiKey: 'sk-test-t106-key',
    baseUrl: 'http://127.0.0.1:${server.port}',
    dbPath: dbFile,
    messages: <ChatTurn>[ChatTurn.user('帮我查一下雨伞是什么颜色')],
  ).toJson();

  final ChatBackend backend = createDefaultChatBackend(defaultDbPath: dbFile);
  final List<String> raw = <String>[];
  final Completer<void> done = Completer<void>();

  final int handle = backend.start(request, (String chunkJson) {
    raw.add(chunkJson);
    final String? type = jsonTypeOf(chunkJson);
    if ((type == 'done' || type == 'error') && !done.isCompleted) {
      done.complete();
    }
    return true;
  });
  expect(handle, greaterThan(0));
  await done.future.timeout(const Duration(seconds: 15));
  backend.cancel(handle);
  return raw;
}

void main() {
  tearDown(() {
    PersonalDatabasePool.closeAll();
  });

  test('纯 Dart + Mock SSE（tool 模式）：tool_call → tool_result → delta → done，配对且终态', () async {
    final Directory dbDir = Directory.systemTemp.createTempSync('t106-db');
    addTearDown(() {
      PersonalDatabasePool.closeAll();
      if (dbDir.existsSync()) {
        dbDir.deleteSync(recursive: true);
      }
    });

    final String dbFile = '${dbDir.path}${Platform.pathSeparator}personal.db';
    final MemoryService memory = MemoryService(dbPath: dbFile);
    await memory.save(kind: MemoryKind.note, title: '雨伞', content: '雨伞是黑色的');

    final List<String> raw = await _runOnce(mode: 'tool', dbFile: dbFile);
    final List<ChatEvent> events = raw.map(ChatEvent.fromJsonString).toList();
    final List<ChatEvent> calls =
        events.where((ChatEvent e) => e.kind == ChatEventKind.toolCall).toList();
    final List<ChatEvent> results =
        events.where((ChatEvent e) => e.kind == ChatEventKind.toolResult).toList();

    expect(calls, isNotEmpty);
    expect(results, isNotEmpty);

    for (final ChatEvent call in calls) {
      final int callIndex = events.indexOf(call);
      final int resultIndex = events.indexWhere(
        (ChatEvent e) =>
            e.kind == ChatEventKind.toolResult && e.toolCallId == call.toolCallId,
      );
      expect(resultIndex, greaterThan(callIndex));

      final ChatEvent result = results.firstWhere(
        (ChatEvent e) => e.toolCallId == call.toolCallId,
      );
      expect(result.toolOk, isTrue);
      expect(result.toolSummary, isNotNull);
      expect(result.toolSummary!, contains('找到'));
      expect(result.toolSummary!, isNot(contains('没搜到')));
    }

    final int deltaCount =
        events.where((ChatEvent e) => e.kind == ChatEventKind.delta).length;
    expect(events.length, greaterThanOrEqualTo(10));
    expect(deltaCount, greaterThanOrEqualTo(5));
    expect(events.any((ChatEvent e) => e.kind == ChatEventKind.done), isTrue);
  });

  test('纯 Dart + Mock SSE（tool-fail 模式）：ok=false、code=BAD_ARGS、中文文案', () async {
    final Directory dbDir = Directory.systemTemp.createTempSync('t106-db-fail');
    addTearDown(() {
      PersonalDatabasePool.closeAll();
      if (dbDir.existsSync()) {
        dbDir.deleteSync(recursive: true);
      }
    });

    final String dbFile = '${dbDir.path}${Platform.pathSeparator}personal.db';
    final List<String> raw = await _runOnce(mode: 'tool-fail', dbFile: dbFile);
    final List<ChatEvent> events = raw.map(ChatEvent.fromJsonString).toList();
    final ChatEvent result = events.firstWhere(
      (ChatEvent e) => e.kind == ChatEventKind.toolResult,
    );
    expect(result.toolOk, isFalse);
    expect(result.errorCode, 'BAD_ARGS');
    final String text =
        toolFailureText(result.errorCode, fallback: result.toolSummary);
    expect(text, contains('参数'));
    expect(text.contains('BAD_ARGS'), isFalse);
  });

  test('空结果路径（不种记忆）返回没搜到且以 done 结束', () async {
    final Directory dbDir = Directory.systemTemp.createTempSync('t110-empty');
    addTearDown(() {
      PersonalDatabasePool.closeAll();
      if (dbDir.existsSync()) {
        dbDir.deleteSync(recursive: true);
      }
    });

    final String dbFile = '${dbDir.path}${Platform.pathSeparator}personal.db';
    final List<String> raw = await _runOnce(mode: 'tool', dbFile: dbFile);
    final List<ChatEvent> events = raw.map(ChatEvent.fromJsonString).toList();
    final ChatEvent result =
        events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.toolResult);
    expect(result.toolOk, isTrue);
    expect(result.toolSummary, contains('没搜到'));
    expect(events.any((ChatEvent e) => e.kind == ChatEventKind.done), isTrue);
  });
}

String? jsonTypeOf(String chunk) {
  final RegExpMatch? m = RegExp(r'"type"\s*:\s*"([a-z_]+)"').firstMatch(chunk);
  return m?.group(1);
}
