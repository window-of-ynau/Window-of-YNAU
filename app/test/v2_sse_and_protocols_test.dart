import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/model/protocol_adapter.dart';
import 'package:yunong/src/core/model/sse_framer.dart';

Stream<List<int>> _chunkedBytes(List<int> allBytes, int chunkSize) async* {
  for (int i = 0; i < allBytes.length; i += chunkSize) {
    final int end =
        (i + chunkSize < allBytes.length) ? i + chunkSize : allBytes.length;
    yield allBytes.sublist(i, end);
  }
}

void main() {
  group('SseFramer', () {
    test('preserves multi-byte UTF-8 CJK and emoji split across 1-byte chunks',
        () async {
      const String payload =
          'event: delta\r\nid: 42\r\ndata: 云南农业大学🌾课表查询\r\n\r\n'
          ': keepalive comment\n'
          '\n'
          'data: 第一行\n'
          'data: 第二行🎉\n\n'
          'data: [DONE]\n\n';
      final List<int> bytes = <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(payload)];

      final List<SseFrame> frames = await _chunkedBytes(bytes, 1)
          .transform(const SseFramer())
          .toList();

      expect(frames, hasLength(3));
      expect(frames[0].event, 'delta');
      expect(frames[0].id, '42');
      expect(frames[0].data, '云南农业大学🌾课表查询');
      expect(frames[0].isDone, isFalse);

      expect(frames[1].event, isNull);
      expect(frames[1].id, '42');
      expect(frames[1].data, '第一行\n第二行🎉');

      expect(frames[2].data, '[DONE]');
      expect(frames[2].isDone, isTrue);
    });

    test('handles trailing event without final blank line on EOF', () async {
      final List<int> bytes = utf8.encode('data: {"ok":true}');
      final List<SseFrame> frames = await _chunkedBytes(bytes, 3)
          .transform(const SseFramer())
          .toList();
      expect(frames, hasLength(1));
      expect(frames.single.data, '{"ok":true}');
    });

    test('enforces maxLineBytes guard with LINE_TOO_LONG', () async {
      final String oversized = 'data: ${'a' * 128}\n\n';
      final Stream<SseFrame> stream = _chunkedBytes(utf8.encode(oversized), 16)
          .transform(const SseFramer(maxLineBytes: 64, maxEventBytes: 1024));

      await expectLater(
        stream.toList(),
        throwsA(
          isA<SseFrameException>()
              .having((SseFrameException e) => e.code, 'code', 'LINE_TOO_LONG'),
        ),
      );
    });

    test('enforces maxEventBytes guard with PAYLOAD_TOO_LARGE', () async {
      final String multiLine =
          'data: ${'x' * 40}\ndata: ${'y' * 40}\ndata: ${'z' * 40}\n\n';
      final Stream<SseFrame> stream = _chunkedBytes(utf8.encode(multiLine), 10)
          .transform(const SseFramer(maxLineBytes: 128, maxEventBytes: 80));

      await expectLater(
        stream.toList(),
        throwsA(
          isA<SseFrameException>().having(
            (SseFrameException e) => e.code,
            'code',
            'PAYLOAD_TOO_LARGE',
          ),
        ),
      );
    });
  });

  group('Audit Fix #3: DeepSeek Anthropic URL compatibility', () {
    test('supportsAnthropicProtocol recognizes Anthropic & /anthropic URLs',
        () {
      expect(supportsAnthropicProtocol('https://api.anthropic.com'), isTrue);
      expect(
        supportsAnthropicProtocol('https://api.deepseek.com/anthropic'),
        isTrue,
      );
      expect(
        supportsAnthropicProtocol('https://api.deepseek.com/anthropic/'),
        isTrue,
      );
      expect(
        supportsAnthropicProtocol('https://api.deepseek.com/anthropic/v1'),
        isTrue,
      );
      expect(supportsAnthropicProtocol('http://127.0.0.1:18801'), isTrue);

      // Known OpenAI-only root URLs without `/anthropic` must be rejected.
      expect(supportsAnthropicProtocol('https://api.deepseek.com'), isFalse);
      expect(supportsAnthropicProtocol('https://api.openai.com'), isFalse);
      expect(supportsAnthropicProtocol('https://api.moonshot.cn'), isFalse);
    });

    test('resolveProtocolEndpoint appends /v1/messages cleanly for DeepSeek',
        () {
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.anthropic,
          'https://api.deepseek.com/anthropic',
        ).toString(),
        'https://api.deepseek.com/anthropic/v1/messages',
      );
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.completions,
          'https://api.deepseek.com/v1',
        ).toString(),
        'https://api.deepseek.com/v1/chat/completions',
      );
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.responses,
          'https://api.openai.com',
        ).toString(),
        'https://api.openai.com/v1/responses',
      );
    });
  });

  group('ProtocolAdapter request building (3 protocols)', () {
    const ProtocolAdapter adapter = ProtocolAdapter();
    final List<ProtocolToolSpec> tools = <ProtocolToolSpec>[
      const ProtocolToolSpec(
        name: 'timetable_query',
        description: '查询课表',
        parametersSchema: <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'week': <String, dynamic>{'type': 'integer'},
          },
        },
      ),
    ];
    final List<ProtocolMessage> messages = <ProtocolMessage>[
      ProtocolMessage.system('你是助手'),
      ProtocolMessage.user('第8周有什么课'),
      ProtocolMessage.assistant(
        '',
        toolCalls: const <ProtocolToolCall>[
          ProtocolToolCall(
            id: 'call_42',
            name: 'timetable_query',
            index: 0,
            argumentsJson: '{"week":8}',
            arguments: <String, dynamic>{'week': 8},
          ),
        ],
      ),
      ProtocolMessage.tool(
        toolCallId: 'call_42',
        toolName: 'timetable_query',
        content: '周一高数',
      ),
    ];

    test('builds OpenAI Completions multi-turn tool request', () {
      final ProtocolHttpRequest req = adapter.buildRequest(
        protocol: ChatProtocol.completions,
        baseUrl: 'https://api.deepseek.com',
        apiKey: 'sk-test',
        model: 'deepseek-flash',
        messages: messages,
        tools: tools,
      );
      expect(req.uri.toString(), 'https://api.deepseek.com/v1/chat/completions');
      expect(req.headers['Authorization'], 'Bearer sk-test');
      final List<dynamic> wireMsgs = req.body['messages'] as List<dynamic>;
      expect(wireMsgs, hasLength(4));
      expect((wireMsgs[2] as Map<String, dynamic>)['tool_calls'], isNotEmpty);
      expect((wireMsgs[3] as Map<String, dynamic>)['tool_call_id'], 'call_42');
    });

    test('builds OpenAI Responses multi-turn function_call_output request', () {
      final ProtocolHttpRequest req = adapter.buildRequest(
        protocol: ChatProtocol.responses,
        baseUrl: 'https://api.openai.com',
        apiKey: 'sk-test',
        model: 'GPT6.1Sol',
        messages: messages,
        tools: tools,
      );
      expect(req.uri.toString(), 'https://api.openai.com/v1/responses');
      expect(req.body['instructions'], '你是助手');
      final List<dynamic> input = req.body['input'] as List<dynamic>;
      expect((input[1] as Map<String, dynamic>)['type'], 'function_call');
      expect((input[1] as Map<String, dynamic>)['call_id'], 'call_42');
      expect(
        (input[2] as Map<String, dynamic>)['type'],
        'function_call_output',
      );
      expect((input[2] as Map<String, dynamic>)['call_id'], 'call_42');
    });

    test('builds Anthropic Messages multi-turn tool_use/tool_result request',
        () {
      final ProtocolHttpRequest req = adapter.buildRequest(
        protocol: ChatProtocol.anthropic,
        baseUrl: 'https://api.deepseek.com/anthropic',
        apiKey: 'sk-ant',
        model: 'deepseek-flash',
        messages: messages,
        tools: tools,
        toolChoice: 'required',
      );
      expect(
        req.uri.toString(),
        'https://api.deepseek.com/anthropic/v1/messages',
      );
      expect(req.headers['x-api-key'], 'sk-ant');
      expect(req.headers['anthropic-version'], '2023-06-01');
      expect(req.body['system'], '你是助手');
      expect(req.body['tool_choice'], const <String, dynamic>{'type': 'any'});
      final List<dynamic> wireMsgs = req.body['messages'] as List<dynamic>;
      expect(wireMsgs, hasLength(3));
      final Map<String, dynamic> toolResultMsg =
          wireMsgs[2] as Map<String, dynamic>;
      expect(toolResultMsg['role'], 'user');
      final List<dynamic> blocks = toolResultMsg['content'] as List<dynamic>;
      expect((blocks.single as Map<String, dynamic>)['type'], 'tool_result');
      expect(
        (blocks.single as Map<String, dynamic>)['tool_use_id'],
        'call_42',
      );
    });
  });

  group('Audit Fix #1: Streamed partial_json accumulation across all 3 protocols',
      () {
    const ProtocolAdapter adapter = ProtocolAdapter();

    // Split mid-number (12 + 3), mid-bool (tr + ue), mid-quotes, mid-CJK.
    const List<String> fragmentedJson = <String>[
      '{"qu',
      'ery": "云南',
      '农大 课表", "limit": 12',
      '3, "exact": tr',
      'ue, "note": "带 \\"引号\\" 的文本"}',
    ];

    test('OpenAI Completions accumulates raw fragments before jsonDecode', () {
      final ProtocolStreamParser parser =
          adapter.createParser(ChatProtocol.completions);
      final List<ModelStreamEvent> events = <ModelStreamEvent>[];

      for (int i = 0; i < fragmentedJson.length; i++) {
        events.addAll(
          parser.parseFrame(
            SseFrame(
              data: jsonEncode(<String, dynamic>{
                'choices': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'index': 0,
                    'delta': <String, dynamic>{
                      'tool_calls': <Map<String, dynamic>>[
                        <String, dynamic>{
                          'index': 0,
                          if (i == 0) 'id': 'call_comp_1',
                          'function': <String, dynamic>{
                            if (i == 0) 'name': 'memory_search',
                            'arguments': fragmentedJson[i],
                          },
                        },
                      ],
                    },
                    'finish_reason': null,
                  },
                ],
              }),
            ),
          ),
        );
      }

      // Nothing emitted until finish_reason / [DONE].
      expect(events.whereType<ModelToolCallCompleteEvent>(), isEmpty);

      events.addAll(
        parser.parseFrame(
          SseFrame(
            data: jsonEncode(<String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': const <String, dynamic>{},
                  'finish_reason': 'tool_calls',
                },
              ],
            }),
          ),
        ),
      );
      events.addAll(parser.parseFrame(const SseFrame(data: '[DONE]')));

      final ModelToolCallCompleteEvent tc =
          events.whereType<ModelToolCallCompleteEvent>().single;
      expect(tc.toolCall.id, 'call_comp_1');
      expect(tc.toolCall.name, 'memory_search');
      expect(tc.toolCall.parseError, isNull);
      expect(tc.toolCall.arguments['query'], '云南农大 课表');
      expect(tc.toolCall.arguments['limit'], 123);
      expect(tc.toolCall.arguments['exact'], isTrue);
      expect(tc.toolCall.arguments['note'], '带 "引号" 的文本');
    });

    test('Anthropic input_json_delta accumulates raw partial_json fragments',
        () {
      final ProtocolStreamParser parser =
          adapter.createParser(ChatProtocol.anthropic);
      final List<ModelStreamEvent> events = <ModelStreamEvent>[];

      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'message_start',
            data: jsonEncode(<String, dynamic>{
              'type': 'message_start',
              'message': <String, dynamic>{
                'usage': <String, dynamic>{'input_tokens': 55},
              },
            }),
          ),
        ),
      );
      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'content_block_start',
            data: jsonEncode(<String, dynamic>{
              'type': 'content_block_start',
              'index': 0,
              'content_block': <String, dynamic>{
                'type': 'tool_use',
                'id': 'toolu_01ABC',
                'name': 'memory_search',
                'input': const <String, dynamic>{},
              },
            }),
          ),
        ),
      );

      for (final String frag in fragmentedJson) {
        events.addAll(
          parser.parseFrame(
            SseFrame(
              event: 'content_block_delta',
              data: jsonEncode(<String, dynamic>{
                'type': 'content_block_delta',
                'index': 0,
                'delta': <String, dynamic>{
                  'type': 'input_json_delta',
                  'partial_json': frag,
                },
              }),
            ),
          ),
        );
      }

      // Not decoded mid-stream.
      expect(events.whereType<ModelToolCallCompleteEvent>(), isEmpty);

      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'content_block_stop',
            data: jsonEncode(<String, dynamic>{
              'type': 'content_block_stop',
              'index': 0,
            }),
          ),
        ),
      );
      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'message_delta',
            data: jsonEncode(<String, dynamic>{
              'type': 'message_delta',
              'delta': <String, dynamic>{'stop_reason': 'tool_use'},
              'usage': <String, dynamic>{'output_tokens': 19},
            }),
          ),
        ),
      );
      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'message_stop',
            data: jsonEncode(<String, dynamic>{'type': 'message_stop'}),
          ),
        ),
      );

      final ModelToolCallCompleteEvent tc =
          events.whereType<ModelToolCallCompleteEvent>().single;
      expect(tc.toolCall.id, 'toolu_01ABC');
      expect(tc.toolCall.name, 'memory_search');
      expect(tc.toolCall.parseError, isNull);
      expect(tc.toolCall.arguments['query'], '云南农大 课表');
      expect(tc.toolCall.arguments['limit'], 123);
      expect(tc.toolCall.arguments['exact'], isTrue);
      expect(tc.toolCall.arguments['note'], '带 "引号" 的文本');

      final ModelUsageEvent usage = events.whereType<ModelUsageEvent>().single;
      expect(usage.promptTokens, 55);
      expect(usage.completionTokens, 19);

      final ModelDoneEvent done = events.whereType<ModelDoneEvent>().single;
      expect(done.finishReason, 'tool_calls');
    });

    test(
        'Audit Fix #2: OpenAI Responses preserves call_id when item_id != call_id '
        'and accumulates split argument deltas', () {
      final ProtocolStreamParser parser =
          adapter.createParser(ChatProtocol.responses);
      final List<ModelStreamEvent> events = <ModelStreamEvent>[];

      // 1) output_item.added gives BOTH `id` (item_id) and `call_id`.
      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'response.output_item.added',
            data: jsonEncode(<String, dynamic>{
              'type': 'response.output_item.added',
              'item': <String, dynamic>{
                'id': 'fc_item_999',
                'type': 'function_call',
                'call_id': 'call_real_123',
                'name': 'timetable_query',
                'arguments': '',
              },
            }),
          ),
        ),
      );

      // 2) Deltas ONLY carry `item_id` (no `call_id`) and split mid-number!
      const List<String> respFragments = <String>[
        '{"term":"2026-2027-1",',
        '"week": 1',
        '2, "weekday": 3}',
      ];
      for (final String frag in respFragments) {
        events.addAll(
          parser.parseFrame(
            SseFrame(
              event: 'response.function_call_arguments.delta',
              data: jsonEncode(<String, dynamic>{
                'type': 'response.function_call_arguments.delta',
                'item_id': 'fc_item_999',
                'delta': frag,
              }),
            ),
          ),
        );
      }

      // 3) arguments.done carries only item_id.
      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'response.function_call_arguments.done',
            data: jsonEncode(<String, dynamic>{
              'type': 'response.function_call_arguments.done',
              'item_id': 'fc_item_999',
              'arguments': '{"term":"2026-2027-1","week": 12, "weekday": 3}',
            }),
          ),
        ),
      );

      // 4) output_item.done + response.completed must NOT duplicate the tool call.
      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'response.output_item.done',
            data: jsonEncode(<String, dynamic>{
              'type': 'response.output_item.done',
              'item': <String, dynamic>{
                'id': 'fc_item_999',
                'type': 'function_call',
                'call_id': 'call_real_123',
                'name': 'timetable_query',
                'arguments': '{"term":"2026-2027-1","week": 12, "weekday": 3}',
              },
            }),
          ),
        ),
      );
      events.addAll(
        parser.parseFrame(
          SseFrame(
            event: 'response.completed',
            data: jsonEncode(<String, dynamic>{
              'type': 'response.completed',
              'response': <String, dynamic>{
                'usage': <String, dynamic>{
                  'input_tokens': 30,
                  'output_tokens': 14,
                },
              },
            }),
          ),
        ),
      );

      final List<ModelToolCallCompleteEvent> calls =
          events.whereType<ModelToolCallCompleteEvent>().toList();
      expect(calls, hasLength(1));
      expect(
        calls.single.toolCall.id,
        'call_real_123',
        reason: 'call_id must NEVER be clobbered by item_id fc_item_999',
      );
      expect(calls.single.toolCall.name, 'timetable_query');
      expect(calls.single.toolCall.parseError, isNull);
      expect(calls.single.toolCall.arguments['term'], '2026-2027-1');
      expect(calls.single.toolCall.arguments['week'], 12);
      expect(calls.single.toolCall.arguments['weekday'], 3);

      final ModelUsageEvent usage = events.whereType<ModelUsageEvent>().single;
      expect(usage.promptTokens, 30);
      expect(usage.completionTokens, 14);
    });
  });
}
