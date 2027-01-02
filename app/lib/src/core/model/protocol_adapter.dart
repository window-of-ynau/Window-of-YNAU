// Thin 3-protocol adapter for OpenAI Chat Completions, OpenAI Responses, and
// Anthropic Messages streaming APIs.
//
// Key audit fixes baked in:
// 1. Streamed `partial_json` / `arguments` fragments are accumulated as raw
//    strings per tool call and decoded ONCE upon completion/flush (never
//    decoded fragment-by-fragment).
// 2. OpenAI Responses API tracks `item_id -> call_id` separately so
//    `response.function_call_arguments.delta` NEVER clobbers `call_id` with
//    `item_id`.
// 3. `supportsAnthropicProtocol(baseUrl)` recognizes `api.anthropic.com` AND
//    `/anthropic` endpoints such as `https://api.deepseek.com/anthropic`.

import 'dart:convert';

import '../../l10n/strings.dart';
import '../chat_service.dart';
import 'sse_framer.dart';

/// Returns true if [baseUrl] is compatible with the Anthropic Messages API.
///
/// Explicitly allows:
/// - `api.anthropic.com` / `*.anthropic.com`
/// - Any endpoint with an `/anthropic` path segment (e.g.
///   `https://api.deepseek.com/anthropic`, `https://api.deepseek.com/anthropic/v1`)
/// - Localhost / custom proxy URLs that are not known OpenAI-only root hosts.
///
/// Rejects known OpenAI-only root endpoints (`api.openai.com`,
/// `api.deepseek.com` without `/anthropic`, `api.moonshot.cn` / `api.moonshot.ai`
/// without `/anthropic`).
bool supportsAnthropicProtocol(String baseUrl) {
  final String trimmed = baseUrl.trim();
  if (trimmed.isEmpty) {
    return false;
  }
  final Uri? uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) {
    return false;
  }
  final String host = uri.host.toLowerCase();
  final List<String> segments = uri.pathSegments
      .map((String s) => s.toLowerCase())
      .where((String s) => s.isNotEmpty)
      .toList(growable: false);

  if (host == 'anthropic.com' || host.endsWith('.anthropic.com')) {
    return true;
  }
  if (segments.contains('anthropic')) {
    return true;
  }
  if (host == 'api.openai.com' ||
      host.endsWith('.openai.com') ||
      host == 'api.deepseek.com' ||
      host.endsWith('.deepseek.com') ||
      host == 'api.moonshot.cn' ||
      host == 'api.moonshot.ai' ||
      host.endsWith('.moonshot.cn') ||
      host.endsWith('.moonshot.ai')) {
    return false;
  }
  return true;
}

/// Returns true if [baseUrl] is compatible with the Google Gemini native API.
///
/// Explicitly allows:
/// - `generativelanguage.googleapis.com` / `*.googleapis.com`
/// - Any endpoint with a `/gemini` path segment
/// - Localhost / custom gateway URLs that are not known OpenAI/Anthropic-only roots.
///
/// Rejects known OpenAI/Anthropic-only root endpoints (`api.openai.com`,
/// `api.anthropic.com`, `api.deepseek.com`, `api.moonshot.cn` / `api.moonshot.ai`).
bool supportsGeminiProtocol(String baseUrl) {
  final String trimmed = baseUrl.trim();
  if (trimmed.isEmpty) {
    return false;
  }
  final Uri? uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) {
    return false;
  }
  final String host = uri.host.toLowerCase();
  final List<String> segments = uri.pathSegments
      .map((String s) => s.toLowerCase())
      .where((String s) => s.isNotEmpty)
      .toList(growable: false);

  if (host == 'generativelanguage.googleapis.com' ||
      host == 'googleapis.com' ||
      host.endsWith('.googleapis.com')) {
    return true;
  }
  if (segments.contains('gemini')) {
    return true;
  }
  if (host == 'api.openai.com' ||
      host.endsWith('.openai.com') ||
      host == 'anthropic.com' ||
      host.endsWith('.anthropic.com') ||
      host == 'api.deepseek.com' ||
      host.endsWith('.deepseek.com') ||
      host == 'api.moonshot.cn' ||
      host == 'api.moonshot.ai' ||
      host.endsWith('.moonshot.cn') ||
      host.endsWith('.moonshot.ai')) {
    return false;
  }
  return true;
}

/// Resolves the final streaming endpoint URL for [protocol] and [baseUrl].
Uri resolveProtocolEndpoint(
  ChatProtocol protocol,
  String baseUrl, {
  String? model,
}) {
  final String cleaned = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
  if (protocol == ChatProtocol.gemini) {
    if (cleaned.contains(':streamGenerateContent')) {
      final Uri parsed = Uri.parse(cleaned);
      if (parsed.queryParameters['alt'] == 'sse') {
        return parsed;
      }
      final Map<String, String> nextQuery =
          Map<String, String>.of(parsed.queryParameters)..['alt'] = 'sse';
      return parsed.replace(queryParameters: nextQuery);
    }
    final String resolvedModel =
        (model == null || model.trim().isEmpty) ? 'gemini-2.5-flash' : model.trim();
    final String encodedModel = Uri.encodeComponent(resolvedModel);
    if (cleaned.endsWith('/v1beta') || cleaned.endsWith('/v1')) {
      return Uri.parse(
        '$cleaned/models/$encodedModel:streamGenerateContent?alt=sse',
      );
    }
    return Uri.parse(
      '$cleaned/v1beta/models/$encodedModel:streamGenerateContent?alt=sse',
    );
  }
  final String suffix = switch (protocol) {
    ChatProtocol.completions => '/chat/completions',
    ChatProtocol.responses => '/responses',
    ChatProtocol.anthropic => '/messages',
    ChatProtocol.gemini => throw StateError('Unreachable'),
  };
  if (cleaned.endsWith(suffix)) {
    return Uri.parse(cleaned);
  }
  if (cleaned.endsWith('/v1')) {
    return Uri.parse('$cleaned$suffix');
  }
  return Uri.parse('$cleaned/v1$suffix');
}

/// Tool schema description sent to the upstream model.
class ProtocolToolSpec {
  const ProtocolToolSpec({
    required this.name,
    required this.description,
    required this.parametersSchema,
  });

  final String name;
  final String description;
  final Map<String, dynamic> parametersSchema;
}

/// A completed tool call produced by a model round.
class ProtocolToolCall {
  const ProtocolToolCall({
    required this.id,
    required this.name,
    required this.index,
    required this.argumentsJson,
    required this.arguments,
    this.parseError,
  });

  final String id;
  final String name;
  final int index;
  final String argumentsJson;
  final Map<String, dynamic> arguments;
  final String? parseError;
}

/// A normalized conversation message supporting multi-round tool calls/results.
class ProtocolMessage {
  const ProtocolMessage({
    required this.role,
    required this.content,
    this.toolCalls = const <ProtocolToolCall>[],
    this.toolCallId,
    this.toolName,
    this.isError = false,
  });

  factory ProtocolMessage.system(String content) =>
      ProtocolMessage(role: 'system', content: content);

  factory ProtocolMessage.user(String content) =>
      ProtocolMessage(role: 'user', content: content);

  factory ProtocolMessage.assistant(
    String content, {
    List<ProtocolToolCall> toolCalls = const <ProtocolToolCall>[],
  }) =>
      ProtocolMessage(role: 'assistant', content: content, toolCalls: toolCalls);

  factory ProtocolMessage.tool({
    required String toolCallId,
    required String content,
    String? toolName,
    bool isError = false,
  }) =>
      ProtocolMessage(
        role: 'tool',
        content: content,
        toolCallId: toolCallId,
        toolName: toolName,
        isError: isError,
      );

  final String role;
  final String content;
  final List<ProtocolToolCall> toolCalls;
  final String? toolCallId;
  final String? toolName;
  final bool isError;
}

/// Prepared HTTP request for an upstream model call.
class ProtocolHttpRequest {
  const ProtocolHttpRequest({
    required this.uri,
    required this.headers,
    required this.body,
  });

  final Uri uri;
  final Map<String, String> headers;
  final Map<String, dynamic> body;
}

/// Normalized streaming events emitted across all 3 protocols + cloud proxy.
sealed class ModelStreamEvent {
  const ModelStreamEvent();
}

class ModelMetaEvent extends ModelStreamEvent {
  const ModelMetaEvent({this.requestId, this.model});

  final String? requestId;
  final String? model;
}

class ModelDeltaEvent extends ModelStreamEvent {
  const ModelDeltaEvent(this.text);

  final String text;
}

class ModelToolCallCompleteEvent extends ModelStreamEvent {
  const ModelToolCallCompleteEvent(this.toolCall);

  final ProtocolToolCall toolCall;
}

class ModelUsageEvent extends ModelStreamEvent {
  const ModelUsageEvent({this.promptTokens, this.completionTokens});

  final int? promptTokens;
  final int? completionTokens;
}

class ModelDoneEvent extends ModelStreamEvent {
  const ModelDoneEvent({this.finishReason = 'stop'});

  final String finishReason;
}

class ModelErrorEvent extends ModelStreamEvent {
  const ModelErrorEvent({required this.code, required this.message});

  final String code;
  final String message;
}

/// Stateless request builder + stateful parser factory for the 3 protocols.
class ProtocolAdapter {
  const ProtocolAdapter();

  static const String anthropicApiVersion = '2023-06-01';
  static const int defaultAnthropicMaxTokens = 4096;

  /// Builds the HTTP URI, headers, and JSON body for [protocol].
  ProtocolHttpRequest buildRequest({
    required ChatProtocol protocol,
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<ProtocolMessage> messages,
    List<ProtocolToolSpec> tools = const <ProtocolToolSpec>[],
    String? toolChoice,
    int? maxOutputTokens,
  }) {
    final Uri uri = resolveProtocolEndpoint(protocol, baseUrl, model: model);
    return switch (protocol) {
      ChatProtocol.completions => _buildCompletions(
          uri: uri,
          apiKey: apiKey,
          model: model,
          messages: messages,
          tools: tools,
          toolChoice: toolChoice,
          maxOutputTokens: maxOutputTokens,
        ),
      ChatProtocol.responses => _buildResponses(
          uri: uri,
          apiKey: apiKey,
          model: model,
          messages: messages,
          tools: tools,
          toolChoice: toolChoice,
          maxOutputTokens: maxOutputTokens,
        ),
      ChatProtocol.anthropic => _buildAnthropic(
          uri: uri,
          apiKey: apiKey,
          model: model,
          messages: messages,
          tools: tools,
          toolChoice: toolChoice,
          maxOutputTokens: maxOutputTokens,
        ),
      ChatProtocol.gemini => _buildGemini(
          uri: uri,
          apiKey: apiKey,
          messages: messages,
          tools: tools,
          toolChoice: toolChoice,
          maxOutputTokens: maxOutputTokens,
        ),
    };
  }

  /// Creates a stateful per-round SSE parser for [protocol].
  ProtocolStreamParser createParser(ChatProtocol protocol) => switch (protocol) {
        ChatProtocol.completions => _CompletionsStreamParser(),
        ChatProtocol.responses => _ResponsesStreamParser(),
        ChatProtocol.anthropic => _AnthropicStreamParser(),
        ChatProtocol.gemini => _GeminiStreamParser(),
      };

  ProtocolHttpRequest _buildCompletions({
    required Uri uri,
    required String apiKey,
    required String model,
    required List<ProtocolMessage> messages,
    required List<ProtocolToolSpec> tools,
    required String? toolChoice,
    required int? maxOutputTokens,
  }) {
    final List<Map<String, dynamic>> wireMessages = <Map<String, dynamic>>[];
    for (final ProtocolMessage msg in messages) {
      if (msg.role == 'assistant' && msg.toolCalls.isNotEmpty) {
        wireMessages.add(<String, dynamic>{
          'role': 'assistant',
          'content': msg.content.isEmpty ? null : msg.content,
          'tool_calls': msg.toolCalls
              .map(
                (ProtocolToolCall tc) => <String, dynamic>{
                  'id': tc.id,
                  'type': 'function',
                  'function': <String, dynamic>{
                    'name': tc.name,
                    'arguments': tc.argumentsJson.isEmpty ? '{}' : tc.argumentsJson,
                  },
                },
              )
              .toList(growable: false),
        });
      } else if (msg.role == 'tool') {
        wireMessages.add(<String, dynamic>{
          'role': 'tool',
          'tool_call_id': msg.toolCallId ?? '',
          'content': msg.content,
        });
      } else {
        wireMessages.add(<String, dynamic>{
          'role': msg.role,
          'content': msg.content,
        });
      }
    }

    final Map<String, dynamic> body = <String, dynamic>{
      'model': model,
      'stream': true,
      'stream_options': const <String, dynamic>{'include_usage': true},
      'messages': wireMessages,
      if (maxOutputTokens != null) 'max_tokens': maxOutputTokens,
      if (tools.isNotEmpty)
        'tools': tools
            .map(
              (ProtocolToolSpec tool) => <String, dynamic>{
                'type': 'function',
                'function': <String, dynamic>{
                  'name': tool.name,
                  'description': tool.description,
                  'parameters': tool.parametersSchema,
                },
              },
            )
            .toList(growable: false),
      if (tools.isNotEmpty && toolChoice != null && toolChoice.isNotEmpty)
        'tool_choice': toolChoice,
    };

    return ProtocolHttpRequest(
      uri: uri,
      headers: <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        'Authorization': 'Bearer $apiKey',
      },
      body: body,
    );
  }

  ProtocolHttpRequest _buildResponses({
    required Uri uri,
    required String apiKey,
    required String model,
    required List<ProtocolMessage> messages,
    required List<ProtocolToolSpec> tools,
    required String? toolChoice,
    required int? maxOutputTokens,
  }) {
    final List<String> systemParts = <String>[];
    final List<Map<String, dynamic>> inputItems = <Map<String, dynamic>>[];

    for (final ProtocolMessage msg in messages) {
      if (msg.role == 'system') {
        if (msg.content.isNotEmpty) {
          systemParts.add(msg.content);
        }
        continue;
      }
      if (msg.role == 'assistant') {
        if (msg.content.isNotEmpty) {
          inputItems.add(<String, dynamic>{
            'role': 'assistant',
            'content': msg.content,
          });
        }
        for (final ProtocolToolCall tc in msg.toolCalls) {
          inputItems.add(<String, dynamic>{
            'type': 'function_call',
            'call_id': tc.id,
            'name': tc.name,
            'arguments': tc.argumentsJson.isEmpty ? '{}' : tc.argumentsJson,
          });
        }
        continue;
      }
      if (msg.role == 'tool') {
        inputItems.add(<String, dynamic>{
          'type': 'function_call_output',
          'call_id': msg.toolCallId ?? '',
          'output': msg.content,
        });
        continue;
      }
      inputItems.add(<String, dynamic>{
        'role': msg.role,
        'content': msg.content,
      });
    }

    final Map<String, dynamic> body = <String, dynamic>{
      'model': model,
      'stream': true,
      'input': inputItems,
      if (systemParts.isNotEmpty) 'instructions': systemParts.join('\n\n'),
      if (maxOutputTokens != null) 'max_output_tokens': maxOutputTokens,
      if (tools.isNotEmpty)
        'tools': tools
            .map(
              (ProtocolToolSpec tool) => <String, dynamic>{
                'type': 'function',
                'name': tool.name,
                'description': tool.description,
                'parameters': tool.parametersSchema,
              },
            )
            .toList(growable: false),
      if (tools.isNotEmpty && toolChoice != null && toolChoice.isNotEmpty)
        'tool_choice': toolChoice,
    };

    return ProtocolHttpRequest(
      uri: uri,
      headers: <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        'Authorization': 'Bearer $apiKey',
      },
      body: body,
    );
  }

  ProtocolHttpRequest _buildAnthropic({
    required Uri uri,
    required String apiKey,
    required String model,
    required List<ProtocolMessage> messages,
    required List<ProtocolToolSpec> tools,
    required String? toolChoice,
    required int? maxOutputTokens,
  }) {
    final List<String> systemParts = <String>[];
    final List<Map<String, dynamic>> wireMessages = <Map<String, dynamic>>[];

    for (final ProtocolMessage msg in messages) {
      if (msg.role == 'system') {
        if (msg.content.isNotEmpty) {
          systemParts.add(msg.content);
        }
        continue;
      }
      if (msg.role == 'assistant') {
        if (msg.toolCalls.isEmpty) {
          wireMessages.add(<String, dynamic>{
            'role': 'assistant',
            'content': msg.content,
          });
        } else {
          final List<Map<String, dynamic>> blocks = <Map<String, dynamic>>[
            if (msg.content.isNotEmpty)
              <String, dynamic>{'type': 'text', 'text': msg.content},
            for (final ProtocolToolCall tc in msg.toolCalls)
              <String, dynamic>{
                'type': 'tool_use',
                'id': tc.id,
                'name': tc.name,
                'input': tc.arguments,
              },
          ];
          wireMessages.add(<String, dynamic>{
            'role': 'assistant',
            'content': blocks,
          });
        }
        continue;
      }
      if (msg.role == 'tool') {
        final Map<String, dynamic> toolBlock = <String, dynamic>{
          'type': 'tool_result',
          'tool_use_id': msg.toolCallId ?? '',
          'content': msg.content,
          if (msg.isError) 'is_error': true,
        };
        // Group consecutive tool results into a single user message for Anthropic.
        if (wireMessages.isNotEmpty &&
            wireMessages.last['role'] == 'user' &&
            wireMessages.last['content'] is List<Map<String, dynamic>>) {
          (wireMessages.last['content'] as List<Map<String, dynamic>>).add(toolBlock);
        } else {
          wireMessages.add(<String, dynamic>{
            'role': 'user',
            'content': <Map<String, dynamic>>[toolBlock],
          });
        }
        continue;
      }
      wireMessages.add(<String, dynamic>{
        'role': msg.role,
        'content': msg.content,
      });
    }

    Map<String, dynamic>? anthropicToolChoice;
    if (tools.isNotEmpty && toolChoice != null && toolChoice.isNotEmpty) {
      anthropicToolChoice = switch (toolChoice) {
        'required' || 'any' => const <String, dynamic>{'type': 'any'},
        'auto' => const <String, dynamic>{'type': 'auto'},
        'none' => const <String, dynamic>{'type': 'none'},
        _ => <String, dynamic>{'type': 'tool', 'name': toolChoice},
      };
    }

    final Map<String, dynamic> body = <String, dynamic>{
      'model': model,
      'stream': true,
      'max_tokens': maxOutputTokens ?? defaultAnthropicMaxTokens,
      if (systemParts.isNotEmpty) 'system': systemParts.join('\n\n'),
      'messages': wireMessages,
      if (tools.isNotEmpty)
        'tools': tools
            .map(
              (ProtocolToolSpec tool) => <String, dynamic>{
                'name': tool.name,
                'description': tool.description,
                'input_schema': tool.parametersSchema,
              },
            )
            .toList(growable: false),
      if (anthropicToolChoice != null) 'tool_choice': anthropicToolChoice,
    };

    return ProtocolHttpRequest(
      uri: uri,
      headers: <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        'x-api-key': apiKey,
        'anthropic-version': anthropicApiVersion,
      },
      body: body,
    );
  }

  ProtocolHttpRequest _buildGemini({
    required Uri uri,
    required String apiKey,
    required List<ProtocolMessage> messages,
    required List<ProtocolToolSpec> tools,
    required String? toolChoice,
    required int? maxOutputTokens,
  }) {
    final List<String> systemParts = <String>[];
    final List<Map<String, dynamic>> contents = <Map<String, dynamic>>[];

    bool isFunctionResponseEntry(Map<String, dynamic> entry) {
      if (entry['role'] != 'user') {
        return false;
      }
      final Object? parts = entry['parts'];
      return parts is List<Map<String, dynamic>> &&
          parts.isNotEmpty &&
          parts.every((Map<String, dynamic> p) => p.containsKey('functionResponse'));
    }

    for (final ProtocolMessage msg in messages) {
      if (msg.role == 'system') {
        if (msg.content.isNotEmpty) {
          systemParts.add(msg.content);
        }
        continue;
      }
      if (msg.role == 'assistant' || msg.role == 'model') {
        final List<Map<String, dynamic>> parts = <Map<String, dynamic>>[
          if (msg.content.isNotEmpty) <String, dynamic>{'text': msg.content},
          for (final ProtocolToolCall tc in msg.toolCalls)
            <String, dynamic>{
              'functionCall': <String, dynamic>{
                'name': tc.name,
                'args': tc.arguments,
              },
            },
        ];
        if (parts.isEmpty) {
          parts.add(const <String, dynamic>{'text': ''});
        }
        contents.add(<String, dynamic>{
          'role': 'model',
          'parts': parts,
        });
        continue;
      }
      if (msg.role == 'tool') {
        final String fnName =
            (msg.toolName != null && msg.toolName!.isNotEmpty)
                ? msg.toolName!
                : (msg.toolCallId != null && msg.toolCallId!.isNotEmpty
                    ? msg.toolCallId!
                    : 'tool');
        final Map<String, dynamic> part = <String, dynamic>{
          'functionResponse': <String, dynamic>{
            'name': fnName,
            'response': <String, dynamic>{
              if (msg.isError) 'error': msg.content else 'result': msg.content,
            },
          },
        };
        if (contents.isNotEmpty && isFunctionResponseEntry(contents.last)) {
          (contents.last['parts'] as List<Map<String, dynamic>>).add(part);
        } else {
          contents.add(<String, dynamic>{
            'role': 'user',
            'parts': <Map<String, dynamic>>[part],
          });
        }
        continue;
      }
      contents.add(<String, dynamic>{
        'role': 'user',
        'parts': <Map<String, dynamic>>[
          <String, dynamic>{'text': msg.content},
        ],
      });
    }

    Map<String, dynamic>? toolConfig;
    if (tools.isNotEmpty && toolChoice != null && toolChoice.isNotEmpty) {
      toolConfig = <String, dynamic>{
        'functionCallingConfig': switch (toolChoice) {
          'required' || 'any' => const <String, dynamic>{'mode': 'ANY'},
          'auto' => const <String, dynamic>{'mode': 'AUTO'},
          'none' => const <String, dynamic>{'mode': 'NONE'},
          _ => <String, dynamic>{
              'mode': 'ANY',
              'allowedFunctionNames': <String>[toolChoice],
            },
        },
      };
    }

    final Map<String, dynamic> body = <String, dynamic>{
      if (systemParts.isNotEmpty)
        'systemInstruction': <String, dynamic>{
          'parts': <Map<String, dynamic>>[
            <String, dynamic>{'text': systemParts.join('\n\n')},
          ],
        },
      'contents': contents,
      if (tools.isNotEmpty)
        'tools': <Map<String, dynamic>>[
          <String, dynamic>{
            'functionDeclarations': tools
                .map(
                  (ProtocolToolSpec tool) => <String, dynamic>{
                    'name': tool.name,
                    'description': tool.description,
                    'parameters': tool.parametersSchema,
                  },
                )
                .toList(growable: false),
          },
        ],
      if (toolConfig != null) 'toolConfig': toolConfig,
      if (maxOutputTokens != null)
        'generationConfig': <String, dynamic>{
          'maxOutputTokens': maxOutputTokens,
        },
    };

    return ProtocolHttpRequest(
      uri: uri,
      headers: <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        if (apiKey.isNotEmpty) 'x-goog-api-key': apiKey,
      },
      body: body,
    );
  }
}

/// Stateful per-round SSE stream parser interface.
abstract class ProtocolStreamParser {
  /// Parses a single [SseFrame] into zero or more normalized events.
  List<ModelStreamEvent> parseFrame(SseFrame frame);

  /// Flushes any pending accumulated tool calls and emits a fallback `done`
  /// event if the stream terminated without an explicit done/error marker.
  List<ModelStreamEvent> finish();
}

class _ToolCallBuffer {
  _ToolCallBuffer({
    required this.index,
    this.id = '',
    this.name = '',
    this.fallbackInput,
  });

  final int index;
  String id;
  String name;
  final StringBuffer rawArgs = StringBuffer();
  final Map<String, dynamic>? fallbackInput;
  bool emitted = false;

  ProtocolToolCall finalize() {
    emitted = true;
    final String assembled = rawArgs.toString();
    final String effectiveJson = assembled.isNotEmpty
        ? assembled
        : (fallbackInput != null ? jsonEncode(fallbackInput) : '{}');
    final String resolvedId = id.isNotEmpty ? id : 'call_$index';

    if (effectiveJson.trim().isEmpty) {
      return ProtocolToolCall(
        id: resolvedId,
        name: name,
        index: index,
        argumentsJson: '{}',
        arguments: const <String, dynamic>{},
      );
    }
    try {
      final Object? decoded = jsonDecode(effectiveJson);
      if (decoded is Map<String, dynamic>) {
        return ProtocolToolCall(
          id: resolvedId,
          name: name,
          index: index,
          argumentsJson: effectiveJson,
          arguments: decoded,
        );
      }
      return ProtocolToolCall(
        id: resolvedId,
        name: name,
        index: index,
        argumentsJson: effectiveJson,
        arguments: const <String, dynamic>{},
        parseError: 'Tool arguments must be a JSON object',
      );
    } on FormatException catch (err) {
      return ProtocolToolCall(
        id: resolvedId,
        name: name,
        index: index,
        argumentsJson: effectiveJson,
        arguments: const <String, dynamic>{},
        parseError: err.message,
      );
    }
  }
}

Map<String, dynamic>? _decodeJsonObject(String raw) {
  if (raw.trim().isEmpty) {
    return null;
  }
  try {
    final Object? decoded = jsonDecode(raw);
    return decoded is Map<String, dynamic> ? decoded : null;
  } on FormatException {
    return null;
  }
}

int? _asInt(Object? value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value);
  }
  return null;
}

// ---------------------------------------------------------------------------
// 1. OpenAI Chat Completions parser
// ---------------------------------------------------------------------------

class _CompletionsStreamParser implements ProtocolStreamParser {
  final Map<int, _ToolCallBuffer> _toolBuffers = <int, _ToolCallBuffer>{};
  String? _pendingFinishReason;
  bool _doneEmitted = false;
  bool _errorEmitted = false;

  @override
  List<ModelStreamEvent> parseFrame(SseFrame frame) {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    if (frame.isDone) {
      _flushToolCalls(out);
      if (!_doneEmitted && !_errorEmitted) {
        _doneEmitted = true;
        out.add(ModelDoneEvent(finishReason: _pendingFinishReason ?? 'stop'));
      }
      return out;
    }

    final Map<String, dynamic>? payload = _decodeJsonObject(frame.data);
    if (payload == null) {
      return out;
    }

    final Object? errorObj = payload['error'];
    if (errorObj is Map<String, dynamic>) {
      _errorEmitted = true;
      final String code = (errorObj['code'] as String?) ??
          (errorObj['type'] as String?) ??
          'UPSTREAM_ERROR';
      final String message = (errorObj['message'] as String?) ?? '上游返回错误';
      out.add(ModelErrorEvent(code: code, message: message));
      return out;
    }

    final Object? usageObj = payload['usage'];
    if (usageObj is Map<String, dynamic>) {
      final int? prompt = _asInt(usageObj['prompt_tokens']);
      final int? completion = _asInt(usageObj['completion_tokens']);
      if (prompt != null || completion != null) {
        out.add(ModelUsageEvent(promptTokens: prompt, completionTokens: completion));
      }
    }

    final Object? choicesObj = payload['choices'];
    if (choicesObj is! List<dynamic> || choicesObj.isEmpty) {
      return out;
    }
    final Object? firstChoice = choicesObj.first;
    if (firstChoice is! Map<String, dynamic>) {
      return out;
    }

    final Object? deltaObj = firstChoice['delta'];
    if (deltaObj is Map<String, dynamic>) {
      final Object? content = deltaObj['content'];
      if (content is String && content.isNotEmpty) {
        out.add(ModelDeltaEvent(content));
      }
      final Object? toolCallsObj = deltaObj['tool_calls'];
      if (toolCallsObj is List<dynamic>) {
        for (final Object? rawTc in toolCallsObj) {
          if (rawTc is! Map<String, dynamic>) {
            continue;
          }
          final int index = _asInt(rawTc['index']) ?? _toolBuffers.length;
          final _ToolCallBuffer buf = _toolBuffers.putIfAbsent(
            index,
            () => _ToolCallBuffer(index: index),
          );
          final Object? id = rawTc['id'];
          if (id is String && id.isNotEmpty) {
            buf.id = id;
          }
          final Object? fn = rawTc['function'];
          if (fn is Map<String, dynamic>) {
            final Object? name = fn['name'];
            if (name is String && name.isNotEmpty) {
              buf.name += name;
            }
            // Accumulate raw argument string fragments without jsonDecode!
            final Object? args = fn['arguments'];
            if (args is String && args.isNotEmpty) {
              buf.rawArgs.write(args);
            }
          }
        }
      }
    }

    final Object? finishReason = firstChoice['finish_reason'];
    if (finishReason is String && finishReason.isNotEmpty) {
      _pendingFinishReason = finishReason;
      _flushToolCalls(out);
    }

    return out;
  }

  @override
  List<ModelStreamEvent> finish() {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    _flushToolCalls(out);
    if (!_doneEmitted && !_errorEmitted) {
      _doneEmitted = true;
      out.add(ModelDoneEvent(finishReason: _pendingFinishReason ?? 'stop'));
    }
    return out;
  }

  void _flushToolCalls(List<ModelStreamEvent> out) {
    final List<int> keys = _toolBuffers.keys.toList()..sort();
    for (final int key in keys) {
      final _ToolCallBuffer buf = _toolBuffers[key]!;
      if (!buf.emitted) {
        out.add(ModelToolCallCompleteEvent(buf.finalize()));
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 2. OpenAI Responses API parser
// ---------------------------------------------------------------------------

class _ResponsesStreamParser implements ProtocolStreamParser {
  // Maps `item_id` (e.g. `fc_...`) -> `call_id` (e.g. `call_...`) so
  // `response.function_call_arguments.delta` NEVER clobbers `call_id`.
  final Map<String, String> _itemIdToCallId = <String, String>{};
  final Map<String, _ToolCallBuffer> _buffersByCallId =
      <String, _ToolCallBuffer>{};
  int _nextToolIndex = 0;
  bool _hasToolCalls = false;
  bool _doneEmitted = false;
  bool _errorEmitted = false;

  _ToolCallBuffer _bufferFor({
    String? callId,
    String? itemId,
    String? name,
  }) {
    String resolvedCallId = '';
    if (callId != null && callId.isNotEmpty) {
      resolvedCallId = callId;
      if (itemId != null && itemId.isNotEmpty) {
        _itemIdToCallId[itemId] = resolvedCallId;
      }
    } else if (itemId != null && itemId.isNotEmpty) {
      resolvedCallId = _itemIdToCallId[itemId] ?? itemId;
    } else {
      resolvedCallId = 'call_$_nextToolIndex';
    }

    final _ToolCallBuffer buf = _buffersByCallId.putIfAbsent(
      resolvedCallId,
      () => _ToolCallBuffer(
        index: _nextToolIndex++,
        id: resolvedCallId,
      ),
    );
    // Preserve canonical call_id; never replace with item_id!
    if (callId != null && callId.isNotEmpty) {
      buf.id = callId;
    }
    if (name != null && name.isNotEmpty && buf.name.isEmpty) {
      buf.name = name;
    }
    return buf;
  }

  @override
  List<ModelStreamEvent> parseFrame(SseFrame frame) {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    if (frame.isDone) {
      return finish();
    }

    final Map<String, dynamic>? payload = _decodeJsonObject(frame.data);
    if (payload == null) {
      return out;
    }
    final String eventType =
        (payload['type'] as String?) ?? frame.event ?? '';

    switch (eventType) {
      case 'response.output_text.delta':
        final Object? delta = payload['delta'];
        if (delta is String && delta.isNotEmpty) {
          out.add(ModelDeltaEvent(delta));
        }

      case 'response.output_item.added':
        final Object? item = payload['item'];
        if (item is Map<String, dynamic> && item['type'] == 'function_call') {
          _hasToolCalls = true;
          final String? itemId = item['id'] as String?;
          final String? callId = item['call_id'] as String?;
          final String? name = item['name'] as String?;
          final _ToolCallBuffer buf = _bufferFor(
            callId: callId,
            itemId: itemId,
            name: name,
          );
          final Object? initialArgs = item['arguments'];
          if (initialArgs is String &&
              initialArgs.isNotEmpty &&
              buf.rawArgs.isEmpty) {
            buf.rawArgs.write(initialArgs);
          }
        }

      case 'response.function_call_arguments.delta':
        _hasToolCalls = true;
        final String? itemId = payload['item_id'] as String?;
        final String? callId = payload['call_id'] as String?;
        final _ToolCallBuffer buf = _bufferFor(callId: callId, itemId: itemId);
        // Accumulate raw fragments without jsonDecode!
        final Object? delta = payload['delta'];
        if (delta is String && delta.isNotEmpty) {
          buf.rawArgs.write(delta);
        }

      case 'response.function_call_arguments.done':
        _hasToolCalls = true;
        final String? itemId = payload['item_id'] as String?;
        final String? callId = payload['call_id'] as String?;
        final String? name = payload['name'] as String?;
        final _ToolCallBuffer buf = _bufferFor(
          callId: callId,
          itemId: itemId,
          name: name,
        );
        final Object? args = payload['arguments'];
        if (args is String && args.isNotEmpty && buf.rawArgs.isEmpty) {
          buf.rawArgs.write(args);
        }
        if (!buf.emitted) {
          out.add(ModelToolCallCompleteEvent(buf.finalize()));
        }

      case 'response.output_item.done':
        final Object? item = payload['item'];
        if (item is Map<String, dynamic> && item['type'] == 'function_call') {
          _hasToolCalls = true;
          final String? itemId = item['id'] as String?;
          final String? callId = item['call_id'] as String?;
          final String? name = item['name'] as String?;
          final _ToolCallBuffer buf = _bufferFor(
            callId: callId,
            itemId: itemId,
            name: name,
          );
          final Object? args = item['arguments'];
          if (args is String && args.isNotEmpty && buf.rawArgs.isEmpty) {
            buf.rawArgs.write(args);
          }
          if (!buf.emitted) {
            out.add(ModelToolCallCompleteEvent(buf.finalize()));
          }
        }

      case 'response.completed':
        _flushToolCalls(out);
        final Object? responseObj = payload['response'];
        if (responseObj is Map<String, dynamic>) {
          final Object? usageObj = responseObj['usage'];
          if (usageObj is Map<String, dynamic>) {
            final int? input =
                _asInt(usageObj['input_tokens'] ?? usageObj['prompt_tokens']);
            final int? output = _asInt(
              usageObj['output_tokens'] ?? usageObj['completion_tokens'],
            );
            if (input != null || output != null) {
              out.add(
                ModelUsageEvent(promptTokens: input, completionTokens: output),
              );
            }
          }
        }
        if (!_doneEmitted && !_errorEmitted) {
          _doneEmitted = true;
          out.add(
            ModelDoneEvent(finishReason: _hasToolCalls ? 'tool_calls' : 'stop'),
          );
        }

      case 'response.failed':
      case 'error':
        _errorEmitted = true;
        final Map<String, dynamic>? errObj =
            payload['error'] as Map<String, dynamic>? ??
                ((payload['response'] as Map<String, dynamic>?)?['error']
                    as Map<String, dynamic>?);
        final String code = (errObj?['code'] as String?) ?? 'UPSTREAM_ERROR';
        final String message = (errObj?['message'] as String?) ?? '上游返回错误';
        out.add(ModelErrorEvent(code: code, message: message));

      default:
        break;
    }

    return out;
  }

  @override
  List<ModelStreamEvent> finish() {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    _flushToolCalls(out);
    if (!_doneEmitted && !_errorEmitted) {
      _doneEmitted = true;
      out.add(
        ModelDoneEvent(finishReason: _hasToolCalls ? 'tool_calls' : 'stop'),
      );
    }
    return out;
  }

  void _flushToolCalls(List<ModelStreamEvent> out) {
    final List<_ToolCallBuffer> pending = _buffersByCallId.values
        .where((_ToolCallBuffer b) => !b.emitted)
        .toList()
      ..sort((_ToolCallBuffer a, _ToolCallBuffer b) => a.index.compareTo(b.index));
    for (final _ToolCallBuffer buf in pending) {
      out.add(ModelToolCallCompleteEvent(buf.finalize()));
    }
  }
}

// ---------------------------------------------------------------------------
// 3. Anthropic Messages API parser
// ---------------------------------------------------------------------------

class _AnthropicStreamParser implements ProtocolStreamParser {
  final Map<int, _ToolCallBuffer> _toolBuffers = <int, _ToolCallBuffer>{};
  int? _inputTokens;
  int? _outputTokens;
  String? _stopReason;
  bool _usageEmitted = false;
  bool _doneEmitted = false;
  bool _errorEmitted = false;

  @override
  List<ModelStreamEvent> parseFrame(SseFrame frame) {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    if (frame.isDone) {
      return finish();
    }

    final Map<String, dynamic>? payload = _decodeJsonObject(frame.data);
    if (payload == null) {
      return out;
    }
    final String eventType =
        (payload['type'] as String?) ?? frame.event ?? '';

    switch (eventType) {
      case 'message_start':
        final Object? messageObj = payload['message'];
        if (messageObj is Map<String, dynamic>) {
          final Object? usageObj = messageObj['usage'];
          if (usageObj is Map<String, dynamic>) {
            _inputTokens = _asInt(usageObj['input_tokens']) ?? _inputTokens;
            _outputTokens = _asInt(usageObj['output_tokens']) ?? _outputTokens;
          }
        }

      case 'content_block_start':
        final int index = _asInt(payload['index']) ?? 0;
        final Object? blockObj = payload['content_block'];
        if (blockObj is Map<String, dynamic>) {
          final String? blockType = blockObj['type'] as String?;
          if (blockType == 'tool_use') {
            final String id = (blockObj['id'] as String?) ?? 'toolu_$index';
            final String name = (blockObj['name'] as String?) ?? '';
            final Object? inputObj = blockObj['input'];
            final Map<String, dynamic>? fallback =
                inputObj is Map<String, dynamic> ? inputObj : null;
            _toolBuffers[index] = _ToolCallBuffer(
              index: index,
              id: id,
              name: name,
              fallbackInput: fallback,
            );
          } else if (blockType == 'text') {
            final Object? text = blockObj['text'];
            if (text is String && text.isNotEmpty) {
              out.add(ModelDeltaEvent(text));
            }
          }
        }

      case 'content_block_delta':
        final int index = _asInt(payload['index']) ?? 0;
        final Object? deltaObj = payload['delta'];
        if (deltaObj is Map<String, dynamic>) {
          final String? deltaType = deltaObj['type'] as String?;
          if (deltaType == 'text_delta') {
            final Object? text = deltaObj['text'];
            if (text is String && text.isNotEmpty) {
              out.add(ModelDeltaEvent(text));
            }
          } else if (deltaType == 'input_json_delta') {
            // CRITICAL AUDIT FIX #1: Accumulate raw partial_json string
            // fragments across chunks; NEVER jsonDecode individual chunks.
            final Object? partial = deltaObj['partial_json'];
            if (partial is String && partial.isNotEmpty) {
              final _ToolCallBuffer buf = _toolBuffers.putIfAbsent(
                index,
                () => _ToolCallBuffer(index: index),
              );
              buf.rawArgs.write(partial);
            }
          }
        }

      case 'content_block_stop':
        final int index = _asInt(payload['index']) ?? 0;
        final _ToolCallBuffer? buf = _toolBuffers[index];
        if (buf != null && !buf.emitted) {
          out.add(ModelToolCallCompleteEvent(buf.finalize()));
        }

      case 'message_delta':
        final Object? deltaObj = payload['delta'];
        if (deltaObj is Map<String, dynamic>) {
          final Object? reason = deltaObj['stop_reason'];
          if (reason is String && reason.isNotEmpty) {
            _stopReason = _normalizeAnthropicStopReason(reason);
          }
        }
        final Object? usageObj = payload['usage'];
        if (usageObj is Map<String, dynamic>) {
          _inputTokens = _asInt(usageObj['input_tokens']) ?? _inputTokens;
          _outputTokens = _asInt(usageObj['output_tokens']) ?? _outputTokens;
        }
        if ((_inputTokens != null || _outputTokens != null) && !_usageEmitted) {
          _usageEmitted = true;
          out.add(
            ModelUsageEvent(
              promptTokens: _inputTokens,
              completionTokens: _outputTokens,
            ),
          );
        }

      case 'message_stop':
        _flushToolCalls(out);
        if ((_inputTokens != null || _outputTokens != null) && !_usageEmitted) {
          _usageEmitted = true;
          out.add(
            ModelUsageEvent(
              promptTokens: _inputTokens,
              completionTokens: _outputTokens,
            ),
          );
        }
        if (!_doneEmitted && !_errorEmitted) {
          _doneEmitted = true;
          out.add(ModelDoneEvent(finishReason: _stopReason ?? 'stop'));
        }

      case 'error':
        _errorEmitted = true;
        final Object? errObj = payload['error'];
        final String code = errObj is Map<String, dynamic>
            ? ((errObj['type'] as String?) ?? 'UPSTREAM_ERROR')
            : 'UPSTREAM_ERROR';
        final String message = errObj is Map<String, dynamic>
            ? ((errObj['message'] as String?) ?? '上游返回错误')
            : '上游返回错误';
        out.add(ModelErrorEvent(code: code, message: message));

      default:
        break;
    }

    return out;
  }

  @override
  List<ModelStreamEvent> finish() {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    _flushToolCalls(out);
    if ((_inputTokens != null || _outputTokens != null) && !_usageEmitted) {
      _usageEmitted = true;
      out.add(
        ModelUsageEvent(
          promptTokens: _inputTokens,
          completionTokens: _outputTokens,
        ),
      );
    }
    if (!_doneEmitted && !_errorEmitted) {
      _doneEmitted = true;
      out.add(ModelDoneEvent(finishReason: _stopReason ?? 'stop'));
    }
    return out;
  }

  void _flushToolCalls(List<ModelStreamEvent> out) {
    final List<int> keys = _toolBuffers.keys.toList()..sort();
    for (final int key in keys) {
      final _ToolCallBuffer buf = _toolBuffers[key]!;
      if (!buf.emitted) {
        out.add(ModelToolCallCompleteEvent(buf.finalize()));
      }
    }
  }

  String _normalizeAnthropicStopReason(String raw) => switch (raw) {
        'end_turn' || 'stop_sequence' => 'stop',
        'tool_use' => 'tool_calls',
        'max_tokens' => 'length',
        _ => raw,
      };
}

// ---------------------------------------------------------------------------
// 4. Google Gemini native streaming API parser
// ---------------------------------------------------------------------------

class _GeminiStreamParser implements ProtocolStreamParser {
  int _nextToolIndex = 0;
  bool _hasToolCalls = false;
  String? _pendingFinishReason;
  bool _doneEmitted = false;
  bool _errorEmitted = false;

  @override
  List<ModelStreamEvent> parseFrame(SseFrame frame) {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    if (frame.isDone) {
      return finish();
    }

    final Map<String, dynamic>? payload = _decodeJsonObject(frame.data);
    if (payload == null) {
      return out;
    }

    final Object? errorObj = payload['error'];
    if (errorObj is Map<String, dynamic>) {
      _errorEmitted = true;
      final Object? rawCode = errorObj['status'] ?? errorObj['code'];
      final String code =
          rawCode == null || rawCode.toString().isEmpty
              ? 'UPSTREAM_ERROR'
              : rawCode.toString();
      final String message =
          (errorObj['message'] as String?) ?? ProtocolS.upstreamError;
      out.add(ModelErrorEvent(code: code, message: message));
      return out;
    }

    final Object? candidatesObj = payload['candidates'];
    if (candidatesObj is List<dynamic> && candidatesObj.isNotEmpty) {
      final Object? firstCandidate = candidatesObj.first;
      if (firstCandidate is Map<String, dynamic>) {
        final Object? contentObj = firstCandidate['content'];
        if (contentObj is Map<String, dynamic>) {
          final Object? partsObj = contentObj['parts'];
          if (partsObj is List<dynamic>) {
            for (final Object? rawPart in partsObj) {
              if (rawPart is! Map<String, dynamic>) {
                continue;
              }
              final Object? text = rawPart['text'];
              if (text is String && text.isNotEmpty) {
                out.add(ModelDeltaEvent(text));
              }
              final Object? fnCall = rawPart['functionCall'];
              if (fnCall is Map<String, dynamic>) {
                _hasToolCalls = true;
                final int index = _nextToolIndex++;
                final String name = (fnCall['name'] as String?) ?? '';
                final String? rawId = fnCall['id'] as String?;
                final String id =
                    (rawId != null && rawId.isNotEmpty)
                        ? rawId
                        : 'gemini_call_$index';
                final Object? rawArgs = fnCall['args'];
                final Map<String, dynamic> argsMap =
                    rawArgs is Map<String, dynamic>
                        ? rawArgs
                        : const <String, dynamic>{};
                out.add(
                  ModelToolCallCompleteEvent(
                    ProtocolToolCall(
                      id: id,
                      name: name,
                      index: index,
                      argumentsJson: jsonEncode(argsMap),
                      arguments: argsMap,
                    ),
                  ),
                );
              }
            }
          }
        }

        final Object? finishReason = firstCandidate['finishReason'];
        if (finishReason is String && finishReason.isNotEmpty) {
          _pendingFinishReason = _normalizeGeminiFinishReason(finishReason);
        }
      }
    }

    final Object? usageObj = payload['usageMetadata'];
    if (usageObj is Map<String, dynamic>) {
      final int? prompt = _asInt(usageObj['promptTokenCount']);
      final int? completion = _asInt(usageObj['candidatesTokenCount']);
      if (prompt != null || completion != null) {
        out.add(
          ModelUsageEvent(
            promptTokens: prompt,
            completionTokens: completion,
          ),
        );
      }
    }

    return out;
  }

  @override
  List<ModelStreamEvent> finish() {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    if (!_doneEmitted && !_errorEmitted) {
      _doneEmitted = true;
      final String reason =
          _hasToolCalls ? 'tool_calls' : (_pendingFinishReason ?? 'stop');
      out.add(ModelDoneEvent(finishReason: reason));
    }
    return out;
  }

  String _normalizeGeminiFinishReason(String raw) {
    if (_hasToolCalls) {
      return 'tool_calls';
    }
    return switch (raw.toUpperCase()) {
      'STOP' => 'stop',
      'MAX_TOKENS' => 'length',
      'SAFETY' ||
      'RECITATION' ||
      'BLOCKLIST' ||
      'PROHIBITED_CONTENT' =>
        'content_filter',
      _ => raw.toLowerCase(),
    };
  }
}
