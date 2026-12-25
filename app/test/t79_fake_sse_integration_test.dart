// t79 端到端投递验证（v2 纯 Dart）：进程内 dart:io Mock SSE 上游 + 真实 DartChatBackend，
// 验证零 Rust DLL、零 skip 下完整收到 meta → delta → done。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/chat_service.dart';

Future<HttpServer> _startFakeSseServer() async {
  final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((HttpRequest request) async {
    await utf8.decoder.bind(request).join();
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    const List<String> parts = <String>['你好', '，', '欢迎', '使用', '纯 Dart 引擎！'];
    for (final String chunk in parts) {
      final String payload = jsonEncode(<String, dynamic>{
        'id': 'chatcmpl-t79',
        'object': 'chat.completion.chunk',
        'choices': <Map<String, dynamic>>[
          <String, dynamic>{
            'index': 0,
            'delta': <String, dynamic>{'content': chunk},
            'finish_reason': null,
          },
        ],
      });
      request.response.write('data: $payload\n\n');
    }
    request.response.write(
      'data: ${jsonEncode(<String, dynamic>{
        'id': 'chatcmpl-t79',
        'object': 'chat.completion.chunk',
        'choices': <Map<String, dynamic>>[
          <String, dynamic>{
            'index': 0,
            'delta': <String, dynamic>{},
            'finish_reason': 'stop',
          },
        ],
        'usage': <String, dynamic>{
          'prompt_tokens': 12,
          'completion_tokens': 9,
        },
      })}\n\n',
    );
    request.response.write('data: [DONE]\n\n');
    await request.response.close();
  });
  return server;
}

void main() {
  test('进程内 Mock SSE 上游：纯 Dart 全链路收到 meta + delta + usage + done（零 skip）', () async {
    final HttpServer server = await _startFakeSseServer();
    addTearDown(() => server.close(force: true));

    final String request = ChatRequestDto(
      channel: ChatChannel.byok,
      model: 'deepseek-flash',
      protocol: ChatProtocol.completions,
      apiKey: 'sk-test-t79-key',
      baseUrl: 'http://127.0.0.1:${server.port}',
      messages: <ChatTurn>[ChatTurn.user('你好')],
    ).toJson();

    final ChatBackend backend = createDefaultChatBackend(persistTurns: false);
    final List<Map<String, dynamic>> chunks = <Map<String, dynamic>>[];
    final Completer<void> done = Completer<void>();

    final int handle = backend.start(request, (String chunkJson) {
      final Object? decoded = jsonDecode(chunkJson);
      if (decoded is Map<String, dynamic>) {
        chunks.add(decoded);
        final String? type = decoded['type'] as String?;
        if (type == 'done' && !done.isCompleted) {
          done.complete();
        } else if (type == 'error' && !done.isCompleted) {
          done.completeError(StateError('收到 error 帧: $decoded'));
        }
      }
      return true;
    });

    expect(handle, greaterThan(0));
    await done.future.timeout(const Duration(seconds: 10));

    final List<Map<String, dynamic>> deltas =
        chunks.where((Map<String, dynamic> c) => c['type'] == 'delta').toList();
    expect(deltas, hasLength(5));
    expect(
      deltas.map((Map<String, dynamic> c) => c['text']).join(),
      '你好，欢迎使用纯 Dart 引擎！',
    );
    expect(
      chunks.any((Map<String, dynamic> c) => c['type'] == 'meta'),
      isTrue,
    );
    expect(
      chunks.any((Map<String, dynamic> c) => c['type'] == 'usage'),
      isTrue,
    );
    expect(
      chunks.any((Map<String, dynamic> c) => c['type'] == 'done'),
      isTrue,
    );
    backend.cancel(handle);
  });
}
