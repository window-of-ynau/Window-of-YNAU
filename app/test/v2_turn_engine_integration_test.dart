import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/model/model_client.dart';
import 'package:yunong/src/core/turn/tool_registry.dart';
import 'package:yunong/src/core/turn/turn_engine.dart';

class _RecordingPersistenceHook implements TurnPersistenceHook {
  bool started = false;
  String? finishedStatus;
  final List<int> seqs = <int>[];
  final List<Map<String, dynamic>> events = <Map<String, dynamic>>[];

  @override
  Future<void> onTurnStart({
    required String sessionId,
    required String turnId,
    required String model,
    required String channel,
  }) async {
    started = true;
  }

  @override
  Future<void> onEvent({
    required String sessionId,
    required String turnId,
    required int seq,
    required Map<String, dynamic> event,
  }) async {
    seqs.add(seq);
    events.add(event);
  }

  @override
  Future<void> onTurnFinish({
    required String sessionId,
    required String turnId,
    required String status,
    String? finishReason,
    String? errorCode,
  }) async {
    finishedStatus = status;
  }
}

Future<List<ChatEvent>> _collectTurn(
  DartChatBackend backend,
  ChatRequestDto request,
) async {
  final Completer<void> done = Completer<void>();
  final List<ChatEvent> events = <ChatEvent>[];
  final int handle = backend.start(request.toJson(), (String chunkJson) {
    final ChatEvent event = ChatEvent.fromJsonString(chunkJson);
    events.add(event);
    if (event.isTerminal && !done.isCompleted) {
      done.complete();
    }
    return true;
  });
  expect(handle, greaterThan(0));
  await done.future.timeout(const Duration(seconds: 10));
  return events;
}

void _setSseHeaders(HttpResponse response) {
  response.statusCode = 200;
  response.headers.contentType =
      ContentType('text', 'event-stream', charset: 'utf-8');
}

void main() {
  group('DartChatBackend + local HttpServer SSE integration', () {
    late HttpServer server;
    late String baseUrl;
    late Future<void> Function(HttpRequest req) handler;

    setUp(() async {
      handler = (HttpRequest req) async {
        req.response.statusCode = 404;
        await req.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';
      unawaited(
        server.forEach((HttpRequest req) async {
          await handler(req);
        }),
      );
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('plain streaming emits meta -> delta -> usage -> done with monotonic seq',
        () async {
      handler = (HttpRequest req) async {
        expect(req.uri.path, '/v1/chat/completions');
        expect(req.headers.value('authorization'), 'Bearer sk-plain-secret');
        _setSseHeaders(req.response);
        req.response.write(
          'data: ${jsonEncode(<String, dynamic>{
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'delta': <String, dynamic>{'content': '你好，'},
                'finish_reason': null,
              },
            ],
          })}\n\n',
        );
        req.response.write(
          'data: ${jsonEncode(<String, dynamic>{
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'delta': <String, dynamic>{'content': '云农！'},
                'finish_reason': null,
              },
            ],
          })}\n\n',
        );
        req.response.write(
          'data: ${jsonEncode(<String, dynamic>{
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'delta': const <String, dynamic>{},
                'finish_reason': 'stop',
              },
            ],
            'usage': <String, dynamic>{
              'prompt_tokens': 12,
              'completion_tokens': 8,
            },
          })}\n\n',
        );
        req.response.write('data: [DONE]\n\n');
        await req.response.close();
      };

      final _RecordingPersistenceHook hook = _RecordingPersistenceHook();
      final DartChatBackend backend = DartChatBackend(persistenceHook: hook);

      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          protocol: ChatProtocol.completions,
          apiKey: 'sk-plain-secret',
          baseUrl: baseUrl,
          sessionId: 'sess_1',
          turnId: 'turn_1',
          messages: <ChatTurn>[ChatTurn.user('打个招呼')],
        ),
      );

      expect(events.first.kind, ChatEventKind.meta);
      expect(events.first.toolsEnabled, isFalse);
      final String text = events
          .where((ChatEvent e) => e.kind == ChatEventKind.delta)
          .map((ChatEvent e) => e.text ?? '')
          .join();
      expect(text, '你好，云农！');

      final ChatEvent usage =
          events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.usage);
      expect(usage.promptTokens, 12);
      expect(usage.completionTokens, 8);

      expect(events.last.kind, ChatEventKind.done);
      expect(events.last.finishReason, 'stop');

      // Verify persistence hook recorded monotonic seq 1..N.
      expect(hook.started, isTrue);
      expect(hook.finishedStatus, 'done');
      expect(hook.seqs, List<int>.generate(events.length, (int i) => i + 1));
    });

    test(
        'multi-round tool loop (found result): tool_call -> tool_result -> round 2 delta -> done',
        () async {
      int round = 0;
      Map<String, dynamic>? round2Body;

      handler = (HttpRequest req) async {
        round += 1;
        final String rawBody = await utf8.decoder.bind(req).join();
        final Map<String, dynamic> body =
            jsonDecode(rawBody) as Map<String, dynamic>;

        _setSseHeaders(req.response);

        if (round == 1) {
          expect(body['tools'], isNotEmpty);
          req.response.write(
            'data: ${jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{
                    'tool_calls': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'index': 0,
                        'id': 'call_1',
                        'function': <String, dynamic>{
                          'name': 'memory_search',
                          'arguments': '{"query":"雨',
                        },
                      },
                    ],
                  },
                  'finish_reason': null,
                },
              ],
            })}\n\n',
          );
          req.response.write(
            'data: ${jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{
                    'tool_calls': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'index': 0,
                        'function': <String, dynamic>{
                          'arguments': '伞","limit":5}',
                        },
                      },
                    ],
                  },
                  'finish_reason': 'tool_calls',
                },
              ],
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
        } else {
          round2Body = body;
          req.response.write(
            'data: ${jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{'content': '你的雨伞是黑色的。'},
                  'finish_reason': 'stop',
                },
              ],
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
        }
        await req.response.close();
      };

      final DartChatBackend backend = DartChatBackend(
        toolExecutor: (
          String name,
          Map<String, dynamic> args,
          ToolExecutionContext ctx,
        ) async {
          expect(name, 'memory_search');
          expect(args['query'], '雨伞');
          expect(args['limit'], 5);
          return const ToolExecutionResult.success(
            summary: '找到 1 条',
            data: <Map<String, String>>[
              <String, String>{'title': '雨伞', 'content': '雨伞是黑色的'},
            ],
          );
        },
      );

      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          protocol: ChatProtocol.completions,
          apiKey: 'sk-test-tool',
          baseUrl: baseUrl,
          dbPath: '/tmp/yunong.db',
          messages: <ChatTurn>[ChatTurn.user('我的雨伞是什么颜色')],
        ),
      );

      expect(round, 2);
      expect(events.first.kind, ChatEventKind.meta);
      expect(events.first.toolsEnabled, isTrue);
      expect(events.first.tools, containsAll(<String>['memory_search', 'timetable_query']));

      final int callIdx =
          events.indexWhere((ChatEvent e) => e.kind == ChatEventKind.toolCall);
      final int resIdx = events
          .indexWhere((ChatEvent e) => e.kind == ChatEventKind.toolResult);
      final int deltaIdx =
          events.indexWhere((ChatEvent e) => e.kind == ChatEventKind.delta);

      expect(callIdx, greaterThan(0));
      expect(resIdx, greaterThan(callIdx));
      expect(deltaIdx, greaterThan(resIdx));

      expect(events[callIdx].toolCallId, 'call_1');
      expect(events[callIdx].toolName, 'memory_search');
      expect(events[callIdx].toolArgs, contains('雨伞'));

      expect(events[resIdx].toolCallId, 'call_1');
      expect(events[resIdx].toolOk, isTrue);
      expect(events[resIdx].toolSummary, '找到 1 条');
      expect(events[resIdx].errorCode, isNull);

      expect(events[deltaIdx].text, '你的雨伞是黑色的。');
      expect(events.last.kind, ChatEventKind.done);

      // Verify round 2 received the tool message back.
      final List<dynamic> r2Messages = round2Body!['messages'] as List<dynamic>;
      expect(
        r2Messages.any(
          (dynamic m) =>
              m is Map<String, dynamic> &&
              m['role'] == 'tool' &&
              m['tool_call_id'] == 'call_1',
        ),
        isTrue,
      );
    });

    test('multi-round tool loop (empty result) still completes with done',
        () async {
      int round = 0;
      handler = (HttpRequest req) async {
        round += 1;
        await utf8.decoder.bind(req).join();
        _setSseHeaders(req.response);
        if (round == 1) {
          req.response.write(
            'data: ${jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{
                    'tool_calls': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'index': 0,
                        'id': 'call_empty',
                        'function': <String, dynamic>{
                          'name': 'memory_search',
                          'arguments': '{"query":"不存在的物品"}',
                        },
                      },
                    ],
                  },
                  'finish_reason': 'tool_calls',
                },
              ],
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
        } else {
          req.response.write(
            'data: ${jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{'content': '没有找到相关记录。'},
                  'finish_reason': 'stop',
                },
              ],
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
        }
        await req.response.close();
      };

      final DartChatBackend backend = DartChatBackend(
        toolExecutor: (_, __, ___) async => const ToolExecutionResult.success(
          summary: '没搜到相关记忆',
          data: <Object?>[],
        ),
      );

      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          apiKey: 'sk-test',
          baseUrl: baseUrl,
          dbPath: '/tmp/empty.db',
          messages: <ChatTurn>[ChatTurn.user('找一下不存在的东西')],
        ),
      );

      final ChatEvent result =
          events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.toolResult);
      expect(result.toolOk, isTrue);
      expect(result.toolSummary, contains('没搜到'));
      expect(events.last.kind, ChatEventKind.done);
    });

    test('BAD_ARGS tool failure returns ok:false, code:BAD_ARGS, and finishes cleanly',
        () async {
      int round = 0;
      handler = (HttpRequest req) async {
        round += 1;
        await utf8.decoder.bind(req).join();
        _setSseHeaders(req.response);
        if (round == 1) {
          // Deliberately omit required `query` argument.
          req.response.write(
            'data: ${jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{
                    'tool_calls': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'index': 0,
                        'id': 'call_bad',
                        'function': <String, dynamic>{
                          'name': 'memory_search',
                          'arguments': '{}',
                        },
                      },
                    ],
                  },
                  'finish_reason': 'tool_calls',
                },
              ],
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
        } else {
          req.response.write(
            'data: ${jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{'content': '请提供你要查询的关键词。'},
                  'finish_reason': 'stop',
                },
              ],
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
        }
        await req.response.close();
      };

      bool executorCalled = false;
      final DartChatBackend backend = DartChatBackend(
        toolExecutor: (_, __, ___) async {
          executorCalled = true;
          return const ToolExecutionResult.success(summary: 'should not run');
        },
      );

      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          apiKey: 'sk-test',
          baseUrl: baseUrl,
          dbPath: '/tmp/yunong.db',
          messages: <ChatTurn>[ChatTurn.user('帮我查记忆')],
        ),
      );

      expect(executorCalled, isFalse);
      final ChatEvent result =
          events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.toolResult);
      expect(result.toolCallId, 'call_bad');
      expect(result.toolOk, isFalse);
      expect(result.errorCode, 'BAD_ARGS');
      expect(events.last.kind, ChatEventKind.done);
    });

    test('mid-stream cancel(handle) aborts cleanly and emits zero further frames',
        () async {
      final Completer<void> serverCanFinish = Completer<void>();

      handler = (HttpRequest req) async {
        _setSseHeaders(req.response);
        req.response.bufferOutput = false;
        req.response.write(
          'data: ${jsonEncode(<String, dynamic>{
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'delta': <String, dynamic>{'content': '第一段'},
                'finish_reason': null,
              },
            ],
          })}\n\n',
        );
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 250));
        try {
          req.response.write(
            'data: ${jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{'content': '不应到达的第二段'},
                  'finish_reason': 'stop',
                },
              ],
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
          await req.response.close();
        } on Object {
          // Expected when client closes socket on cancel.
        }
        if (!serverCanFinish.isCompleted) {
          serverCanFinish.complete();
        }
      };

      final DartChatBackend backend = DartChatBackend();
      final List<ChatEvent> received = <ChatEvent>[];
      final Completer<void> gotFirstDelta = Completer<void>();
      bool cancelled = false;
      int framesAfterCancel = 0;

      late final int handle;
      handle = backend.start(
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          apiKey: 'sk-test-cancel',
          baseUrl: baseUrl,
          messages: <ChatTurn>[ChatTurn.user('慢速流')],
        ).toJson(),
        (String chunkJson) {
          if (cancelled) {
            framesAfterCancel += 1;
            return false;
          }
          final ChatEvent event = ChatEvent.fromJsonString(chunkJson);
          received.add(event);
          if (event.kind == ChatEventKind.delta && !gotFirstDelta.isCompleted) {
            cancelled = true;
            backend.cancel(handle);
            gotFirstDelta.complete();
          }
          return true;
        },
      );

      await gotFirstDelta.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(framesAfterCancel, 0);
      expect(
        received.where((ChatEvent e) => e.kind == ChatEventKind.delta).length,
        1,
      );
      expect(
        received.any((ChatEvent e) => e.kind == ChatEventKind.done),
        isFalse,
      );
    });

    test('HTTP 500 with echoed API key maps to sanitized error without leaking key',
        () async {
      const String secretKey = 'sk-super-secret-value-987654';
      handler = (HttpRequest req) async {
        req.response.statusCode = 500;
        req.response.headers.set('content-type', 'application/json');
        req.response.write(
          jsonEncode(<String, dynamic>{
            'error': <String, dynamic>{
              'message': 'Upstream failed for key $secretKey with Bearer $secretKey',
            },
          }),
        );
        await req.response.close();
      };

      final DartChatBackend backend = DartChatBackend();
      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          apiKey: secretKey,
          baseUrl: baseUrl,
          messages: <ChatTurn>[ChatTurn.user('触发 500')],
        ),
      );

      final ChatEvent err = events.last;
      expect(err.kind, ChatEventKind.error);
      expect(err.errorCode, 'UPSTREAM_ERROR');
      expect(err.errorMessage, isNotNull);
      expect(err.errorMessage!, isNot(contains(secretKey)));
      expect(err.errorMessage!, contains('[REDACTED]'));
    });

    test('non-SSE 200 HTML response maps to sanitized error without raw HTML',
        () async {
      handler = (HttpRequest req) async {
        req.response.statusCode = 200;
        req.response.headers.set('content-type', 'text/html; charset=utf-8');
        req.response.write('<!DOCTYPE html><html><body>502 Bad Gateway</body></html>');
        await req.response.close();
      };

      final DartChatBackend backend = DartChatBackend();
      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          apiKey: 'sk-html-test',
          baseUrl: baseUrl,
          messages: <ChatTurn>[ChatTurn.user('返回网页')],
        ),
      );

      final ChatEvent err = events.last;
      expect(err.kind, ChatEventKind.error);
      expect(err.errorCode, 'UPSTREAM_ERROR');
      expect(err.errorMessage, isNot(contains('<html')));
      expect(err.errorMessage, isNot(contains('<!DOCTYPE')));
    });

    test('Cloud Plan channel posts to /api/v1/chat/stream with Bearer and strips local keys',
        () async {
      String? seenAuth;
      Map<String, dynamic>? seenBody;

      handler = (HttpRequest req) async {
        expect(req.uri.path, '/api/v1/chat/stream');
        seenAuth = req.headers.value('authorization');
        final String raw = await utf8.decoder.bind(req).join();
        seenBody = jsonDecode(raw) as Map<String, dynamic>;

        _setSseHeaders(req.response);
        req.response.write('data: {"type":"delta","text":"云端回复"}\n\n');
        req.response.write(
          'data: {"type":"usage","prompt_tokens":5,"completion_tokens":3}\n\n',
        );
        req.response.write('data: {"type":"done","finish":"stop"}\n\n');
        await req.response.close();
      };

      final DartChatBackend backend = DartChatBackend();
      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.cloud,
          model: 'deepseek-flash',
          apiKey: 'sk-must-never-go-to-cloud',
          cloudToken: 'jwt-cloud-token',
          cloudBaseUrl: baseUrl,
          messages: <ChatTurn>[ChatTurn.user('你好云端')],
        ),
      );

      expect(seenAuth, 'Bearer jwt-cloud-token');
      expect(seenBody!.containsKey('api_key'), isFalse);
      expect(seenBody!.containsKey('cloud_token'), isFalse);
      expect(
        events
            .where((ChatEvent e) => e.kind == ChatEventKind.delta)
            .map((ChatEvent e) => e.text)
            .join(),
        '云端回复',
      );
      expect(events.last.kind, ChatEventKind.done);
    });

    test('persistent idle timeout aborts stalled SSE stream cleanly', () async {
      handler = (HttpRequest req) async {
        _setSseHeaders(req.response);
        req.response.bufferOutput = false;
        req.response.write(
          'data: ${jsonEncode(<String, dynamic>{
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'delta': <String, dynamic>{'content': '开头'},
                'finish_reason': null,
              },
            ],
          })}\n\n',
        );
        await req.response.flush();
        // Stall longer than idle timeout.
        await Future<void>.delayed(const Duration(milliseconds: 500));
        try {
          await req.response.close();
        } on Object {
          // Ignore close after client abort.
        }
      };

      final DartChatBackend backend = DartChatBackend(
        modelClient: ModelClient(
          timeouts: const ModelTimeouts(
            connect: Duration(seconds: 2),
            firstByte: Duration(seconds: 2),
            idle: Duration(milliseconds: 120),
          ),
        ),
      );

      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          apiKey: 'sk-idle-test',
          baseUrl: baseUrl,
          messages: <ChatTurn>[ChatTurn.user('卡住')],
        ),
      );

      expect(events.last.kind, ChatEventKind.error);
      expect(events.last.errorCode, 'UPSTREAM_TIMEOUT');
    });

    test(
        'Anthropic protocol end-to-end tool loop over /anthropic URL with split partial_json',
        () async {
      int round = 0;
      handler = (HttpRequest req) async {
        round += 1;
        expect(req.uri.path, '/anthropic/v1/messages');
        expect(req.headers.value('x-api-key'), 'sk-ant-e2e');
        final Map<String, dynamic> body =
            jsonDecode(await utf8.decoder.bind(req).join())
                as Map<String, dynamic>;
        _setSseHeaders(req.response);
        if (round == 1) {
          req.response.write(
            'event: content_block_start\n'
            'data: ${jsonEncode(<String, dynamic>{
              'type': 'content_block_start',
              'index': 0,
              'content_block': <String, dynamic>{
                'type': 'tool_use',
                'id': 'toolu_e2e_1',
                'name': 'timetable_query',
                'input': const <String, dynamic>{},
              },
            })}\n\n',
          );
          req.response.write(
            'event: content_block_delta\n'
            'data: ${jsonEncode(<String, dynamic>{
              'type': 'content_block_delta',
              'index': 0,
              'delta': <String, dynamic>{
                'type': 'input_json_delta',
                'partial_json': '{"term":"2026-2027-1","week":1',
              },
            })}\n\n',
          );
          req.response.write(
            'event: content_block_delta\n'
            'data: ${jsonEncode(<String, dynamic>{
              'type': 'content_block_delta',
              'index': 0,
              'delta': <String, dynamic>{
                'type': 'input_json_delta',
                'partial_json': '0,"weekday":2}',
              },
            })}\n\n',
          );
          req.response.write(
            'event: content_block_stop\n'
            'data: {"type":"content_block_stop","index":0}\n\n',
          );
          req.response.write(
            'event: message_delta\n'
            'data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}\n\n',
          );
          req.response.write(
            'event: message_stop\n'
            'data: {"type":"message_stop"}\n\n',
          );
        } else {
          final List<dynamic> msgs = body['messages'] as List<dynamic>;
          final Map<String, dynamic> lastMsg =
              msgs.last as Map<String, dynamic>;
          expect(lastMsg['role'], 'user');
          final List<dynamic> blocks = lastMsg['content'] as List<dynamic>;
          expect(
            (blocks.single as Map<String, dynamic>)['tool_use_id'],
            'toolu_e2e_1',
          );
          req.response.write(
            'event: content_block_delta\n'
            'data: ${jsonEncode(<String, dynamic>{
              'type': 'content_block_delta',
              'index': 0,
              'delta': <String, dynamic>{
                'type': 'text_delta',
                'text': '第10周周二有植物学。',
              },
            })}\n\n',
          );
          req.response.write(
            'event: message_delta\n'
            'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}\n\n',
          );
          req.response.write(
            'event: message_stop\n'
            'data: {"type":"message_stop"}\n\n',
          );
        }
        await req.response.close();
      };

      final DartChatBackend backend = DartChatBackend(
        toolExecutor: (
          String name,
          Map<String, dynamic> args,
          ToolExecutionContext ctx,
        ) async {
          expect(name, 'timetable_query');
          expect(args['term'], '2026-2027-1');
          expect(args['week'], 10);
          expect(args['weekday'], 2);
          return const ToolExecutionResult.success(summary: '找到 1 门课');
        },
      );

      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'deepseek-flash',
          protocol: ChatProtocol.anthropic,
          apiKey: 'sk-ant-e2e',
          baseUrl: '$baseUrl/anthropic',
          dbPath: '/tmp/yunong.db',
          messages: <ChatTurn>[ChatTurn.user('第10周周二有什么课')],
        ),
      );

      expect(round, 2);
      final ChatEvent call =
          events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.toolCall);
      expect(call.toolCallId, 'toolu_e2e_1');
      final ChatEvent res =
          events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.toolResult);
      expect(res.toolCallId, 'toolu_e2e_1');
      expect(res.toolOk, isTrue);
      expect(events.last.kind, ChatEventKind.done);
    });

    test(
        'OpenAI Responses end-to-end tool loop preserves call_id when item_id differs',
        () async {
      int round = 0;
      handler = (HttpRequest req) async {
        round += 1;
        expect(req.uri.path, '/v1/responses');
        final Map<String, dynamic> body =
            jsonDecode(await utf8.decoder.bind(req).join())
                as Map<String, dynamic>;
        _setSseHeaders(req.response);
        if (round == 1) {
          req.response.write(
            'event: response.output_item.added\n'
            'data: ${jsonEncode(<String, dynamic>{
              'type': 'response.output_item.added',
              'item': <String, dynamic>{
                'id': 'fc_item_xyz',
                'type': 'function_call',
                'call_id': 'call_real_777',
                'name': 'memory_search',
                'arguments': '',
              },
            })}\n\n',
          );
          req.response.write(
            'event: response.function_call_arguments.delta\n'
            'data: ${jsonEncode(<String, dynamic>{
              'type': 'response.function_call_arguments.delta',
              'item_id': 'fc_item_xyz',
              'delta': '{"query":"图书馆"}',
            })}\n\n',
          );
          req.response.write(
            'event: response.function_call_arguments.done\n'
            'data: ${jsonEncode(<String, dynamic>{
              'type': 'response.function_call_arguments.done',
              'item_id': 'fc_item_xyz',
              'arguments': '{"query":"图书馆"}',
            })}\n\n',
          );
          req.response.write(
            'event: response.completed\n'
            'data: {"type":"response.completed","response":{}}\n\n',
          );
        } else {
          final List<dynamic> input = body['input'] as List<dynamic>;
          final Map<String, dynamic> outputItem = input.firstWhere(
            (dynamic item) =>
                item is Map<String, dynamic> &&
                item['type'] == 'function_call_output',
          ) as Map<String, dynamic>;
          expect(outputItem['call_id'], 'call_real_777');
          req.response.write(
            'event: response.output_text.delta\n'
            'data: {"type":"response.output_text.delta","delta":"图书馆晚上10点闭馆。"}\n\n',
          );
          req.response.write(
            'event: response.completed\n'
            'data: {"type":"response.completed","response":{}}\n\n',
          );
        }
        await req.response.close();
      };

      final DartChatBackend backend = DartChatBackend(
        toolExecutor: (_, __, ___) async =>
            const ToolExecutionResult.success(summary: '找到 1 条'),
      );

      final List<ChatEvent> events = await _collectTurn(
        backend,
        ChatRequestDto(
          channel: ChatChannel.byok,
          model: 'GPT6.1Sol',
          protocol: ChatProtocol.responses,
          apiKey: 'sk-resp-e2e',
          baseUrl: baseUrl,
          dbPath: '/tmp/yunong.db',
          messages: <ChatTurn>[ChatTurn.user('图书馆几点闭馆')],
        ),
      );

      expect(round, 2);
      final ChatEvent call =
          events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.toolCall);
      expect(call.toolCallId, 'call_real_777');
      final ChatEvent res =
          events.firstWhere((ChatEvent e) => e.kind == ChatEventKind.toolResult);
      expect(res.toolCallId, 'call_real_777');
      expect(events.last.kind, ChatEventKind.done);
    });
  });
}
