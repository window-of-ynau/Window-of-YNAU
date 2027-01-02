import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:yunong/src/chat/chat_settings_section.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/model/model_client.dart';
import 'package:yunong/src/core/model/protocol_adapter.dart';
import 'package:yunong/src/core/model/sse_framer.dart';

class _FakeGeminiHttpClient extends http.BaseClient {
  _FakeGeminiHttpClient({required this.sseChunks});

  final List<String> sseChunks;
  http.BaseRequest? lastRequest;
  String? lastBody;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    lastRequest = request;
    if (request is http.Request) {
      lastBody = request.body;
    }
    final Stream<List<int>> stream =
        Stream<List<int>>.fromIterable(sseChunks.map(utf8.encode));
    return http.StreamedResponse(
      stream,
      200,
      headers: const <String, String>{
        'content-type': 'text/event-stream; charset=utf-8',
      },
    );
  }
}

void main() {
  group('Google Gemini protocol URL & compatibility helpers', () {
    test('supportsGeminiProtocol accepts Google, /gemini, and custom gateways',
        () {
      expect(
        supportsGeminiProtocol('https://generativelanguage.googleapis.com'),
        isTrue,
      );
      expect(
        supportsGeminiProtocol(
          'https://generativelanguage.googleapis.com/v1beta',
        ),
        isTrue,
      );
      expect(
        supportsGeminiProtocol('https://us-central1-aiplatform.googleapis.com'),
        isTrue,
      );
      expect(
        supportsGeminiProtocol('https://proxy.example.com/gemini'),
        isTrue,
      );
      expect(
        supportsGeminiProtocol('https://api.deepseek.com/gemini/v1beta'),
        isTrue,
      );
      expect(supportsGeminiProtocol('http://127.0.0.1:8080'), isTrue);
      expect(supportsGeminiProtocol('https://gateway.internal.local'), isTrue);
    });

    test('supportsGeminiProtocol rejects empty, invalid, and OpenAI/Anthropic roots',
        () {
      expect(supportsGeminiProtocol(''), isFalse);
      expect(supportsGeminiProtocol('   '), isFalse);
      expect(supportsGeminiProtocol('not-a-valid-url'), isFalse);
      expect(supportsGeminiProtocol('https://api.openai.com'), isFalse);
      expect(supportsGeminiProtocol('https://api.anthropic.com'), isFalse);
      expect(supportsGeminiProtocol('https://api.deepseek.com'), isFalse);
      expect(supportsGeminiProtocol('https://api.moonshot.cn'), isFalse);
      expect(supportsGeminiProtocol('https://api.moonshot.ai'), isFalse);
    });

    test('resolveProtocolEndpoint resolves Google official, /v1beta, /v1, custom, and pre-formed URLs',
        () {
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.gemini,
          'https://generativelanguage.googleapis.com',
          model: 'gemini-2.5-pro',
        ).toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse',
      );
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.gemini,
          'https://generativelanguage.googleapis.com/',
        ).toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse',
      );
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.gemini,
          'https://generativelanguage.googleapis.com/v1beta',
          model: 'gemini-2.5-flash',
        ).toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse',
      );
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.gemini,
          'https://generativelanguage.googleapis.com/v1/',
          model: 'gemini-2.0-flash',
        ).toString(),
        'https://generativelanguage.googleapis.com/v1/models/gemini-2.0-flash:streamGenerateContent?alt=sse',
      );
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.gemini,
          'https://gateway.example.com/gemini',
          model: 'models/gemini 2.5',
        ).toString(),
        'https://gateway.example.com/gemini/v1beta/models/models%2Fgemini%202.5:streamGenerateContent?alt=sse',
      );
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.gemini,
          'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent',
        ).toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse',
      );
      expect(
        resolveProtocolEndpoint(
          ChatProtocol.gemini,
          'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse&foo=1',
        ).toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse&foo=1',
      );
    });
  });

  group('ProtocolAdapter.buildRequest for ChatProtocol.gemini', () {
    const ProtocolAdapter adapter = ProtocolAdapter();

    test('builds headers, systemInstruction, multi-turn contents with functionCall/functionResponse, tools, and generationConfig',
        () {
      final List<ProtocolToolSpec> tools = <ProtocolToolSpec>[
        const ProtocolToolSpec(
          name: 'timetable_query',
          description: 'Query timetable courses',
          parametersSchema: <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'week': <String, dynamic>{'type': 'integer'},
            },
            'required': <String>['week'],
          },
        ),
      ];
      final List<ProtocolMessage> messages = <ProtocolMessage>[
        ProtocolMessage.system('System rule 1'),
        ProtocolMessage.system('System rule 2'),
        ProtocolMessage.user('What classes do I have in week 8?'),
        ProtocolMessage.assistant(
          'Let me check.',
          toolCalls: const <ProtocolToolCall>[
            ProtocolToolCall(
              id: 'gemini_call_0',
              name: 'timetable_query',
              index: 0,
              argumentsJson: '{"week":8}',
              arguments: <String, dynamic>{'week': 8},
            ),
          ],
        ),
        ProtocolMessage.tool(
          toolCallId: 'gemini_call_0',
          toolName: 'timetable_query',
          content: 'Monday Calculus',
        ),
      ];

      final ProtocolHttpRequest req = adapter.buildRequest(
        protocol: ChatProtocol.gemini,
        baseUrl: 'https://generativelanguage.googleapis.com',
        apiKey: 'AIzaTestSecretKey12345',
        model: 'gemini-2.5-flash',
        messages: messages,
        tools: tools,
        toolChoice: 'required',
        maxOutputTokens: 2048,
      );

      expect(
        req.uri.toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse',
      );
      expect(req.headers['Content-Type'], 'application/json');
      expect(req.headers['Accept'], 'text/event-stream');
      expect(req.headers['x-goog-api-key'], 'AIzaTestSecretKey12345');
      expect(req.headers.containsKey('Authorization'), isFalse);

      expect(req.body['systemInstruction'], <String, dynamic>{
        'parts': <Map<String, dynamic>>[
          <String, dynamic>{'text': 'System rule 1\n\nSystem rule 2'},
        ],
      });

      final List<dynamic> contents = req.body['contents'] as List<dynamic>;
      expect(contents, hasLength(3));

      expect(contents[0], <String, dynamic>{
        'role': 'user',
        'parts': <Map<String, dynamic>>[
          <String, dynamic>{'text': 'What classes do I have in week 8?'},
        ],
      });

      expect(contents[1], <String, dynamic>{
        'role': 'model',
        'parts': <Map<String, dynamic>>[
          <String, dynamic>{'text': 'Let me check.'},
          <String, dynamic>{
            'functionCall': <String, dynamic>{
              'name': 'timetable_query',
              'args': <String, dynamic>{'week': 8},
            },
          },
        ],
      });

      expect(contents[2], <String, dynamic>{
        'role': 'user',
        'parts': <Map<String, dynamic>>[
          <String, dynamic>{
            'functionResponse': <String, dynamic>{
              'name': 'timetable_query',
              'response': <String, dynamic>{'result': 'Monday Calculus'},
            },
          },
        ],
      });

      final List<dynamic> reqTools = req.body['tools'] as List<dynamic>;
      expect(reqTools, hasLength(1));
      final List<dynamic> decls =
          (reqTools.single as Map<String, dynamic>)['functionDeclarations']
              as List<dynamic>;
      expect(decls, hasLength(1));
      expect((decls.single as Map<String, dynamic>)['name'], 'timetable_query');

      expect(req.body['toolConfig'], <String, dynamic>{
        'functionCallingConfig': <String, dynamic>{'mode': 'ANY'},
      });
      expect(req.body['generationConfig'], <String, dynamic>{
        'maxOutputTokens': 2048,
      });
    });

    test('omits x-goog-api-key header when apiKey is empty', () {
      final ProtocolHttpRequest req = adapter.buildRequest(
        protocol: ChatProtocol.gemini,
        baseUrl: 'https://proxy.example.com/gemini',
        apiKey: '',
        model: 'gemini-2.5-flash',
        messages: <ProtocolMessage>[ProtocolMessage.user('hi')],
      );
      expect(req.headers.containsKey('x-goog-api-key'), isFalse);
      expect(req.body.containsKey('systemInstruction'), isFalse);
      expect(req.body.containsKey('tools'), isFalse);
      expect(req.body.containsKey('generationConfig'), isFalse);
    });
  });

  group('ProtocolAdapter.createParser(ChatProtocol.gemini)', () {
    const ProtocolAdapter adapter = ProtocolAdapter();

    test('parses streaming text deltas, usageMetadata, and STOP finishReason',
        () {
      final ProtocolStreamParser parser =
          adapter.createParser(ChatProtocol.gemini);
      final List<ModelStreamEvent> events = <ModelStreamEvent>[];

      events.addAll(
        parser.parseFrame(
          SseFrame(
            data: jsonEncode(<String, dynamic>{
              'candidates': <Map<String, dynamic>>[
                <String, dynamic>{
                  'content': <String, dynamic>{
                    'role': 'model',
                    'parts': <Map<String, dynamic>>[
                      <String, dynamic>{'text': 'Hello '},
                    ],
                  },
                },
              ],
            }),
          ),
        ),
      );
      events.addAll(
        parser.parseFrame(
          SseFrame(
            data: jsonEncode(<String, dynamic>{
              'candidates': <Map<String, dynamic>>[
                <String, dynamic>{
                  'content': <String, dynamic>{
                    'role': 'model',
                    'parts': <Map<String, dynamic>>[
                      <String, dynamic>{'text': 'Gemini!'},
                    ],
                  },
                  'finishReason': 'STOP',
                },
              ],
              'usageMetadata': <String, dynamic>{
                'promptTokenCount': 18,
                'candidatesTokenCount': 7,
              },
            }),
          ),
        ),
      );
      events.addAll(parser.finish());

      final String text = events
          .whereType<ModelDeltaEvent>()
          .map((ModelDeltaEvent e) => e.text)
          .join();
      expect(text, 'Hello Gemini!');

      final ModelUsageEvent usage = events.whereType<ModelUsageEvent>().single;
      expect(usage.promptTokens, 18);
      expect(usage.completionTokens, 7);

      final ModelDoneEvent done = events.whereType<ModelDoneEvent>().single;
      expect(done.finishReason, 'stop');
    });

    test('parses functionCall parts and emits tool_calls finishReason', () {
      final ProtocolStreamParser parser =
          adapter.createParser(ChatProtocol.gemini);
      final List<ModelStreamEvent> events = <ModelStreamEvent>[];

      events.addAll(
        parser.parseFrame(
          SseFrame(
            data: jsonEncode(<String, dynamic>{
              'candidates': <Map<String, dynamic>>[
                <String, dynamic>{
                  'content': <String, dynamic>{
                    'role': 'model',
                    'parts': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'functionCall': <String, dynamic>{
                          'name': 'timetable_query',
                          'args': <String, dynamic>{'week': 8, 'weekday': 1},
                        },
                      },
                    ],
                  },
                  'finishReason': 'STOP',
                },
              ],
            }),
          ),
        ),
      );
      events.addAll(parser.finish());

      final ModelToolCallCompleteEvent tcEvent =
          events.whereType<ModelToolCallCompleteEvent>().single;
      expect(tcEvent.toolCall.name, 'timetable_query');
      expect(tcEvent.toolCall.id, 'gemini_call_0');
      expect(tcEvent.toolCall.arguments, <String, dynamic>{
        'week': 8,
        'weekday': 1,
      });

      final ModelDoneEvent done = events.whereType<ModelDoneEvent>().single;
      expect(done.finishReason, 'tool_calls');
    });

    test('maps MAX_TOKENS finishReason to length', () {
      final ProtocolStreamParser parser =
          adapter.createParser(ChatProtocol.gemini);
      final List<ModelStreamEvent> events = <ModelStreamEvent>[
        ...parser.parseFrame(
          SseFrame(
            data: jsonEncode(<String, dynamic>{
              'candidates': <Map<String, dynamic>>[
                <String, dynamic>{
                  'content': <String, dynamic>{
                    'parts': <Map<String, dynamic>>[
                      <String, dynamic>{'text': 'truncated'},
                    ],
                  },
                  'finishReason': 'MAX_TOKENS',
                },
              ],
            }),
          ),
        ),
        ...parser.finish(),
      ];

      expect(
        events.whereType<ModelDoneEvent>().single.finishReason,
        'length',
      );
    });

    test('parses Gemini error payload and suppresses done event', () {
      final ProtocolStreamParser parser =
          adapter.createParser(ChatProtocol.gemini);
      final List<ModelStreamEvent> events = <ModelStreamEvent>[
        ...parser.parseFrame(
          SseFrame(
            data: jsonEncode(<String, dynamic>{
              'error': <String, dynamic>{
                'code': 403,
                'status': 'PERMISSION_DENIED',
                'message': 'API key not valid.',
              },
            }),
          ),
        ),
        ...parser.finish(),
      ];

      final ModelErrorEvent err = events.whereType<ModelErrorEvent>().single;
      expect(err.code, 'PERMISSION_DENIED');
      expect(err.message, 'API key not valid.');
      expect(events.whereType<ModelDoneEvent>(), isEmpty);
    });
  });

  group('ModelClient & ChatSettingsSection Gemini integration', () {
    test('ChatSettingsSection.protocolLabel and ChatProtocol.gemini metadata',
        () {
      expect(ChatProtocol.gemini.wire, 'gemini_generate');
      expect(ChatProtocol.gemini.label, 'Google Gemini');
      expect(
        ChatSettingsSection.protocolLabel('gemini_generate'),
        'Google Gemini',
      );
      expect(
        ChatSettingsController.protocolLabel('gemini_generate'),
        'Google Gemini',
      );
    });

    test('ModelClient.streamDirect streams Gemini SSE and rejects OpenAI-only URL',
        () async {
      final _FakeGeminiHttpClient fakeClient = _FakeGeminiHttpClient(
        sseChunks: <String>[
          'data: ${jsonEncode(<String, dynamic>{
            'candidates': <Map<String, dynamic>>[
              <String, dynamic>{
                'content': <String, dynamic>{
                  'parts': <Map<String, dynamic>>[
                    <String, dynamic>{'text': 'Hi from Gemini'},
                  ],
                },
                'finishReason': 'STOP',
              },
            ],
            'usageMetadata': <String, dynamic>{
              'promptTokenCount': 5,
              'candidatesTokenCount': 3,
            },
          })}\n\n',
        ],
      );
      final ModelClient client = ModelClient(clientFactory: () => fakeClient);

      final List<ModelStreamEvent> okEvents = await client
          .streamDirect(
            protocol: ChatProtocol.gemini,
            baseUrl: 'https://generativelanguage.googleapis.com',
            apiKey: 'AIzaFakeKey1234567890',
            model: 'gemini-2.5-flash',
            messages: <ProtocolMessage>[ProtocolMessage.user('hello')],
          )
          .toList();

      expect(
        fakeClient.lastRequest?.url.toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse',
      );
      expect(
        fakeClient.lastRequest?.headers['x-goog-api-key'],
        'AIzaFakeKey1234567890',
      );
      expect(
        okEvents.whereType<ModelDeltaEvent>().map((ModelDeltaEvent e) => e.text).join(),
        'Hi from Gemini',
      );
      expect(okEvents.whereType<ModelDoneEvent>().single.finishReason, 'stop');

      final List<ModelStreamEvent> badUrlEvents = await client
          .streamDirect(
            protocol: ChatProtocol.gemini,
            baseUrl: 'https://api.openai.com',
            apiKey: 'AIzaFakeKey1234567890',
            model: 'gemini-2.5-flash',
            messages: <ProtocolMessage>[ProtocolMessage.user('hello')],
          )
          .toList();

      expect(badUrlEvents.whereType<ModelErrorEvent>().single.code, 'BAD_INPUT');
    });
  });
}
