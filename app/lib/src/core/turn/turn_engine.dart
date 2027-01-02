// Pure-Dart multi-round Turn Engine implementing `ChatBackend`.
//
// Emits the exact chunk JSON wire format expected by `ChatEvent.fromJsonString`
// and verified by t104/t106:
//   - {"type":"meta","request_id":...,"model":...,"channel":...,"tools_enabled":...,"tools":[...]}
//   - {"type":"delta","text":...}
//   - {"type":"tool_call","call_id":...,"index":...,"name":...,"args":...}
//   - {"type":"tool_result","call_id":...,"ok":...,"summary":...,"code":...}
//   - {"type":"usage","prompt_tokens":...,"completion_tokens":...}
//   - {"type":"done","finish":...}
//   - {"type":"error","code":...,"message":...}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../l10n/strings.dart';
import '../chat_service.dart';
import '../db/personal_database.dart';
import '../kb/kb_engine.dart';
import '../memory/learner_memory_engine.dart';
import '../model/model_client.dart';
import '../model/protocol_adapter.dart';
import 'context_compactor.dart';
import 'tool_registry.dart';

/// Chunk callback matching `ChatBackend.start`.
typedef ChatChunkCallback = bool Function(String chunkJson);

/// Optional async resolver for looking up secrets (API keys / cloud tokens)
/// by storage key name without passing plaintext inside DTOs.
typedef SecretResolver = Future<String?> Function(String secretKey);

/// Optional persistence hook so `PersonalDatabase` (Worktree 1) can record
/// turns and monotonic `seq` events cleanly once wired.
abstract class TurnPersistenceHook {
  Future<void> onTurnStart({
    required String sessionId,
    required String turnId,
    required String model,
    required String channel,
  });

  Future<void> onEvent({
    required String sessionId,
    required String turnId,
    required int seq,
    required Map<String, dynamic> event,
  });

  Future<void> onTurnFinish({
    required String sessionId,
    required String turnId,
    required String status,
    String? finishReason,
    String? errorCode,
  });
}

class _ActiveTurn {
  _ActiveTurn({required this.cancelToken});

  final CancelToken cancelToken;
  bool cancelled = false;
  bool terminated = false;
}

class _LazyTurnBlobStore implements MemoryBlobStore {
  _LazyTurnBlobStore({required this.dbPath});

  final String? dbPath;
  MemoryBlobStore? _delegate;

  MemoryBlobStore _resolve({required bool forWrite}) {
    final MemoryBlobStore? existing = _delegate;
    if (existing != null) {
      return existing;
    }
    final String? trimmed = dbPath?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      final bool canUseFileDb = trimmed == ':memory:' ||
          PersonalDatabasePool.isOpen(trimmed) ||
          File(trimmed).existsSync() ||
          (forWrite && File(trimmed).parent.existsSync());
      if (canUseFileDb) {
        try {
          _delegate = PersonalDbBlobStore(PersonalDatabasePool.open(trimmed));
          return _delegate!;
        } on Object {
          // Fall back to ephemeral in-memory blob store if disk DB cannot open.
        }
      }
    }
    _delegate = InMemoryBlobStore();
    return _delegate!;
  }

  @override
  void put({
    required String id,
    String? turnId,
    required String content,
  }) =>
      _resolve(forWrite: true).put(id: id, turnId: turnId, content: content);

  @override
  String? get(String id) => _resolve(forWrite: false).get(id);

  @override
  bool delete(String id) => _resolve(forWrite: false).delete(id);

  @override
  List<String> listIds({String? turnId, int limit = 100}) =>
      _resolve(forWrite: false).listIds(turnId: turnId, limit: limit);
}

/// Pure-Dart `ChatBackend` powering the v2 multi-round streaming turn engine.
class DartChatBackend implements ChatBackend {
  DartChatBackend({
    ModelClient? modelClient,
    ToolRegistry? toolRegistry,
    this.toolExecutor,
    this.secretResolver,
    this.persistenceHook,
    this.kbEngineProvider,
    this.dcpConfig,
    this.enableLearnerMemoryContext = true,
    this.maxToolRounds = 6,
    this.toolTimeout = const Duration(seconds: 15),
    this.isDesktop = true,
    this.alwaysEnableTools = false,
  })  : _modelClient = modelClient ?? ModelClient(),
        _toolRegistry = toolRegistry ?? BuiltinTools.createDefaultRegistry();

  final ModelClient _modelClient;
  final ToolRegistry _toolRegistry;
  final ToolExecutor? toolExecutor;
  final SecretResolver? secretResolver;
  final TurnPersistenceHook? persistenceHook;
  final KbPackEngine? Function()? kbEngineProvider;
  final DcpConfig? dcpConfig;
  final bool enableLearnerMemoryContext;
  final int maxToolRounds;
  final Duration toolTimeout;
  final bool isDesktop;
  final bool alwaysEnableTools;

  int _nextHandle = 1;
  final Map<int, _ActiveTurn> _active = <int, _ActiveTurn>{};

  @override
  int start(String requestJson, ChatChunkCallback onChunk) {
    final int handle = _nextHandle++;
    final _ActiveTurn turn = _ActiveTurn(cancelToken: CancelToken());
    _active[handle] = turn;
    unawaited(
      Future<void>.microtask(() => _runTurn(handle, turn, requestJson, onChunk)),
    );
    return handle;
  }

  @override
  void cancel(int handle) {
    final _ActiveTurn? turn = _active.remove(handle);
    if (turn == null) {
      return;
    }
    turn.cancelled = true;
    turn.cancelToken.cancel();
  }

  Future<void> _runTurn(
    int handle,
    _ActiveTurn turn,
    String requestJson,
    ChatChunkCallback onChunk,
  ) async {
    int seq = 0;
    String sessionId = '';
    String turnId = '';
    bool startedPersistence = false;

    Future<bool> emit(Map<String, dynamic> payload) async {
      if (turn.cancelled || turn.terminated) {
        return false;
      }
      final String? type = payload['type'] as String?;
      final bool isTerminal = type == 'done' || type == 'error';
      if (isTerminal) {
        turn.terminated = true;
      }
      seq += 1;
      if (persistenceHook != null && sessionId.isNotEmpty && turnId.isNotEmpty) {
        try {
          await persistenceHook!.onEvent(
            sessionId: sessionId,
            turnId: turnId,
            seq: seq,
            event: Map<String, dynamic>.unmodifiable(payload),
          );
        } on Object {
          // Persistence errors must never crash an active chat stream.
        }
      }
      if (turn.cancelled) {
        return false;
      }
      final bool keepGoing = onChunk(jsonEncode(payload));
      if (!keepGoing) {
        turn.cancelled = true;
        turn.cancelToken.cancel();
        return false;
      }
      return !turn.terminated;
    }

    Future<void> finishPersistence({
      required String status,
      String? finishReason,
      String? errorCode,
    }) async {
      if (!startedPersistence ||
          persistenceHook == null ||
          sessionId.isEmpty ||
          turnId.isEmpty) {
        return;
      }
      try {
        await persistenceHook!.onTurnFinish(
          sessionId: sessionId,
          turnId: turnId,
          status: status,
          finishReason: finishReason,
          errorCode: errorCode,
        );
      } on Object {
        // Ignore persistence finish errors.
      }
    }

    try {
      final Object? decoded;
      try {
        decoded = jsonDecode(requestJson);
      } on FormatException {
        await emit(const <String, dynamic>{
          'type': 'error',
          'code': 'BAD_INPUT',
          'message': '请求 JSON 格式无效',
        });
        return;
      }
      if (decoded is! Map<String, dynamic>) {
        await emit(const <String, dynamic>{
          'type': 'error',
          'code': 'BAD_INPUT',
          'message': '请求体必须是 JSON 对象',
        });
        return;
      }

      final String channelWire = (decoded['channel'] as String?) ?? 'byok';
      final String protocolWire =
          (decoded['protocol'] as String?) ?? ChatProtocol.completions.wire;
      final ChatProtocol protocol = _parseProtocol(protocolWire);
      final String model = ((decoded['model'] as String?) ?? '').trim();
      final String? dbPath = (decoded['db_path'] as String?)?.trim();
      final String? baseUrl = (decoded['base_url'] as String?)?.trim();
      final String? cloudBaseUrl =
          (decoded['cloud_base_url'] as String?)?.trim();
      final String? secretKey = (decoded['secret_key'] as String?)?.trim();
      final String? inlineApiKey = (decoded['api_key'] as String?)?.trim();
      final String? inlineCloudToken =
          (decoded['cloud_token'] as String?)?.trim();
      String? toolChoice = (decoded['tool_choice'] as String?)?.trim();
      final int? maxOutputTokens = _intOf(decoded['max_output_tokens']);

      sessionId = (decoded['session_id'] as String?) ?? '';
      turnId = (decoded['turn_id'] as String?) ?? 'turn_$handle';
      final String requestId =
          'req_${DateTime.now().microsecondsSinceEpoch}_$handle';

      if (model.isEmpty) {
        await emit(const <String, dynamic>{
          'type': 'error',
          'code': 'BAD_INPUT',
          'message': '未指定模型名称',
        });
        return;
      }

      final List<ProtocolMessage> messages = _parseMessages(decoded['messages']);
      if (messages.isEmpty) {
        await emit(const <String, dynamic>{
          'type': 'error',
          'code': 'BAD_INPUT',
          'message': '对话消息列表不能为空',
        });
        return;
      }

      final bool toolsRequested = alwaysEnableTools ||
          (dbPath != null && dbPath.isNotEmpty) ||
          decoded['tools_enabled'] == true;
      final List<ProtocolToolSpec> activeTools = toolsRequested
          ? _toolRegistry.protocolSpecs(isDesktop: isDesktop)
          : const <ProtocolToolSpec>[];
      final List<String> activeToolNames = activeTools
          .map((ProtocolToolSpec t) => t.name)
          .toList(growable: false);

      if (persistenceHook != null && sessionId.isNotEmpty && turnId.isNotEmpty) {
        startedPersistence = true;
        try {
          await persistenceHook!.onTurnStart(
            sessionId: sessionId,
            turnId: turnId,
            model: model,
            channel: channelWire,
          );
        } on Object {
          // Best effort.
        }
      }

      // 1) Emit initial meta frame.
      final bool metaOk = await emit(<String, dynamic>{
        'type': 'meta',
        'request_id': requestId,
        'model': model,
        'channel': channelWire,
        'tools_enabled': activeTools.isNotEmpty,
        'tools': activeToolNames,
      });
      if (!metaOk) {
        await finishPersistence(status: 'cancelled', errorCode: 'CANCELLED');
        return;
      }

      // 2) Cloud proxy branch.
      if (channelWire == ChatChannel.cloud.wire) {
        String? cloudToken = inlineCloudToken;
        if ((cloudToken == null || cloudToken.isEmpty) &&
            secretResolver != null) {
          cloudToken = await secretResolver!('auth_access_token');
        }
        if (turn.cancelled) {
          await finishPersistence(status: 'cancelled', errorCode: 'CANCELLED');
          return;
        }
        if (cloudToken == null || cloudToken.isEmpty) {
          await emit(const <String, dynamic>{
            'type': 'error',
            'code': 'UNAUTHORIZED',
            'message': '未登录套餐账号或访问令牌为空',
          });
          await finishPersistence(status: 'error', errorCode: 'UNAUTHORIZED');
          return;
        }
        final String effectiveCloudUrl =
            (cloudBaseUrl != null && cloudBaseUrl.isNotEmpty)
                ? cloudBaseUrl
                : (baseUrl ?? '');
        await _runCloudStream(
          turn: turn,
          cloudBaseUrl: effectiveCloudUrl,
          cloudToken: cloudToken,
          requestBody: decoded,
          emit: emit,
          finishPersistence: finishPersistence,
        );
        return;
      }

      // 3) BYOK direct branch + multi-round tool loop.
      String? apiKey = inlineApiKey;
      if ((apiKey == null || apiKey.isEmpty) && secretResolver != null) {
        apiKey = await secretResolver!(
          (secretKey != null && secretKey.isNotEmpty)
              ? secretKey
              : 'byok_api_key',
        );
      }
      if (turn.cancelled) {
        await finishPersistence(status: 'cancelled', errorCode: 'CANCELLED');
        return;
      }
      if (apiKey == null || apiKey.isEmpty) {
        await emit(const <String, dynamic>{
          'type': 'error',
          'code': 'UNAUTHORIZED',
          'message': '未配置 API Key',
        });
        await finishPersistence(status: 'error', errorCode: 'UNAUTHORIZED');
        return;
      }

      final String effectiveBaseUrl =
          (baseUrl != null && baseUrl.isNotEmpty)
              ? baseUrl
              : _defaultBaseUrlFor(protocol);

      if (protocol == ChatProtocol.anthropic &&
          !supportsAnthropicProtocol(effectiveBaseUrl)) {
        await emit(const <String, dynamic>{
          'type': 'error',
          'code': 'BAD_INPUT',
          'message': '当前服务地址不支持 Anthropic Messages 协议',
        });
        await finishPersistence(status: 'error', errorCode: 'BAD_INPUT');
        return;
      }
      if (protocol == ChatProtocol.gemini &&
          !supportsGeminiProtocol(effectiveBaseUrl)) {
        await emit(const <String, dynamic>{
          'type': 'error',
          'code': 'BAD_INPUT',
          'message': ProtocolS.geminiUnsupportedBaseUrl,
        });
        await finishPersistence(status: 'error', errorCode: 'BAD_INPUT');
        return;
      }

      int? totalPromptTokens;
      int? totalCompletionTokens;
      final List<ProtocolMessage> conversation =
          List<ProtocolMessage>.of(messages);

      // Inject compact L3/L2 learner memory context into the leading system prompt
      // only when a real database exists and contains non-empty learner context.
      if (enableLearnerMemoryContext &&
          dbPath != null &&
          dbPath.isNotEmpty &&
          (PersonalDatabasePool.isOpen(dbPath) || File(dbPath).existsSync())) {
        try {
          final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
          final String learnerPrompt =
              LearnerMemoryEngine(db).buildPromptContext(maxChars: 1000);
          if (learnerPrompt.isNotEmpty) {
            _injectLearnerContext(conversation, learnerPrompt);
          }
        } on Object {
          // Best-effort prompt enrichment; never fail a turn on DB read error.
        }
      }

      final _LazyTurnBlobStore turnBlobStore = _LazyTurnBlobStore(dbPath: dbPath);
      final DcpContextCompactor compactor = DcpContextCompactor(
        config: dcpConfig ?? const DcpConfig(),
        blobStore: turnBlobStore,
      );
      int assistantRoundsSinceCompact = conversation
          .where((ProtocolMessage m) => m.role == 'assistant')
          .length;

      for (int round = 0; round < maxToolRounds; round++) {
        if (turn.cancelled) {
          await finishPersistence(status: 'cancelled', errorCode: 'CANCELLED');
          return;
        }

        // Deterministic 0-LLM DSH-DCP pruning & compaction before outbound request.
        List<DcpMessage> dcpMessages = conversation
            .map((ProtocolMessage m) => _toDcpMessage(m, turnId: turnId))
            .toList(growable: false);

        final DcpCompactionResult pruned = compactor.pruneOversizedToolOutputs(
          dcpMessages,
          turnId: turnId,
        );
        if (pruned.compacted) {
          dcpMessages = pruned.messages;
          conversation
            ..clear()
            ..addAll(dcpMessages.map(_fromDcpMessage));
        }

        final bool compactByPressure =
            compactor.shouldCompactByPressure(dcpMessages);
        final bool compactByRound = !compactByPressure &&
            compactor.shouldCompactByRound(assistantRoundsSinceCompact);
        if (compactByPressure || compactByRound) {
          final DcpCompactionResult compacted = compactor.compact(
            dcpMessages,
            force: compactByRound,
            turnId: turnId,
            triggerReason: compactByPressure ? 'pressure' : 'round',
          );
          if (compacted.compacted) {
            assistantRoundsSinceCompact = 0;
            conversation
              ..clear()
              ..addAll(compacted.messages.map(_fromDcpMessage));
          }
        }

        final StringBuffer roundText = StringBuffer();
        final List<ProtocolToolCall> roundToolCalls = <ProtocolToolCall>[];
        String roundFinish = 'stop';
        bool roundHadError = false;
        String? roundErrorCode;

        final Stream<ModelStreamEvent> stream = _modelClient.streamDirect(
          protocol: protocol,
          baseUrl: effectiveBaseUrl,
          apiKey: apiKey,
          model: model,
          messages: conversation,
          tools: activeTools,
          toolChoice: round == 0 ? toolChoice : null,
          maxOutputTokens: maxOutputTokens,
          cancelToken: turn.cancelToken,
        );

        await for (final ModelStreamEvent event in stream) {
          if (turn.cancelled) {
            await finishPersistence(
              status: 'cancelled',
              errorCode: 'CANCELLED',
            );
            return;
          }
          switch (event) {
            case ModelMetaEvent():
              break;
            case ModelDeltaEvent(:final String text):
              roundText.write(text);
              final bool ok = await emit(<String, dynamic>{
                'type': 'delta',
                'text': text,
              });
              if (!ok) {
                await finishPersistence(
                  status: 'cancelled',
                  errorCode: 'CANCELLED',
                );
                return;
              }
            case ModelToolCallCompleteEvent(:final ProtocolToolCall toolCall):
              roundToolCalls.add(toolCall);
            case ModelUsageEvent(
                :final int? promptTokens,
                :final int? completionTokens,
              ):
              if (promptTokens != null) {
                totalPromptTokens = (totalPromptTokens ?? 0) + promptTokens;
              }
              if (completionTokens != null) {
                totalCompletionTokens =
                    (totalCompletionTokens ?? 0) + completionTokens;
              }
            case ModelDoneEvent(:final String finishReason):
              roundFinish = finishReason;
            case ModelErrorEvent(:final String code, :final String message):
              roundHadError = true;
              roundErrorCode = code;
              await emit(<String, dynamic>{
                'type': 'error',
                'code': code,
                'message': message,
              });
          }
          if (roundHadError || turn.terminated || turn.cancelled) {
            break;
          }
        }

        if (turn.cancelled) {
          await finishPersistence(status: 'cancelled', errorCode: 'CANCELLED');
          return;
        }
        if (roundHadError) {
          await finishPersistence(status: 'error', errorCode: roundErrorCode);
          return;
        }

        // No tool calls in this round → emit aggregated usage + terminal done.
        if (roundToolCalls.isEmpty) {
          if (totalPromptTokens != null || totalCompletionTokens != null) {
            final bool ok = await emit(<String, dynamic>{
              'type': 'usage',
              if (totalPromptTokens != null) 'prompt_tokens': totalPromptTokens,
              if (totalCompletionTokens != null)
                'completion_tokens': totalCompletionTokens,
            });
            if (!ok) {
              await finishPersistence(
                status: 'cancelled',
                errorCode: 'CANCELLED',
              );
              return;
            }
          }
          await emit(<String, dynamic>{
            'type': 'done',
            'finish': roundFinish,
          });
          await finishPersistence(status: 'done', finishReason: roundFinish);
          return;
        }

        // Tool calls requested → execute each tool and continue to next round.
        conversation.add(
          ProtocolMessage.assistant(
            roundText.toString(),
            toolCalls: roundToolCalls,
          ),
        );
        assistantRoundsSinceCompact += 1;

        final ToolExecutionContext execContext = ToolExecutionContext(
          cancelToken: turn.cancelToken,
          dbPath: dbPath,
          sessionId: sessionId.isEmpty ? null : sessionId,
          turnId: turnId,
          blobStore: turnBlobStore,
          kbEngine: kbEngineProvider?.call(),
        );

        for (final ProtocolToolCall tc in roundToolCalls) {
          if (turn.cancelled) {
            await finishPersistence(
              status: 'cancelled',
              errorCode: 'CANCELLED',
            );
            return;
          }
          final bool callEmitted = await emit(<String, dynamic>{
            'type': 'tool_call',
            'call_id': tc.id,
            'index': tc.index,
            'name': tc.name,
            'args': tc.parseError == null ? tc.arguments : tc.argumentsJson,
          });
          if (!callEmitted) {
            await finishPersistence(
              status: 'cancelled',
              errorCode: 'CANCELLED',
            );
            return;
          }

          final ToolExecutionResult result;
          if (tc.parseError != null) {
            result = const ToolExecutionResult.failure(
              errorCode: 'BAD_ARGS',
              summary: '工具参数 JSON 格式无效',
            );
          } else {
            result = await _toolRegistry
                .execute(
                  tc.name,
                  tc.arguments,
                  execContext,
                  fallbackExecutor: toolExecutor,
                  isDesktop: isDesktop,
                )
                .timeout(
                  toolTimeout,
                  onTimeout: () => const ToolExecutionResult.failure(
                    errorCode: 'TIMEOUT',
                    summary: '工具执行超时，已放弃本次结果',
                  ),
                );
          }

          if (turn.cancelled) {
            await finishPersistence(
              status: 'cancelled',
              errorCode: 'CANCELLED',
            );
            return;
          }

          final bool resultEmitted = await emit(<String, dynamic>{
            'type': 'tool_result',
            'call_id': tc.id,
            'ok': result.ok,
            'summary': result.summary,
            if (result.errorCode != null) 'code': result.errorCode,
          });
          if (!resultEmitted) {
            await finishPersistence(
              status: 'cancelled',
              errorCode: 'CANCELLED',
            );
            return;
          }

          conversation.add(
            ProtocolMessage.tool(
              toolCallId: tc.id,
              toolName: tc.name,
              content: result.toModelOutput(),
              isError: !result.ok,
            ),
          );
        }

        // Prevent forced tool_choice=required from looping forever on round 2+.
        toolChoice = null;
      }

      // Exceeded maxToolRounds without a final assistant text turn.
      await emit(const <String, dynamic>{
        'type': 'error',
        'code': 'ROUND_LIMIT',
        'message': '工具调用轮次已达上限',
      });
      await finishPersistence(status: 'error', errorCode: 'ROUND_LIMIT');
    } on Object catch (err) {
      if (!turn.cancelled && !turn.terminated) {
        await emit(<String, dynamic>{
          'type': 'error',
          'code': 'INTERNAL',
          'message': sanitizeUpstreamError(err.toString()),
        });
        await finishPersistence(status: 'error', errorCode: 'INTERNAL');
      }
    } finally {
      _active.remove(handle);
    }
  }

  Future<void> _runCloudStream({
    required _ActiveTurn turn,
    required String cloudBaseUrl,
    required String cloudToken,
    required Map<String, dynamic> requestBody,
    required Future<bool> Function(Map<String, dynamic> payload) emit,
    required Future<void> Function({
      required String status,
      String? finishReason,
      String? errorCode,
    }) finishPersistence,
  }) async {
    // Strip any local-only secrets before forwarding to our cloud server.
    final Map<String, dynamic> sanitizedBody =
        Map<String, dynamic>.of(requestBody)
          ..remove('api_key')
          ..remove('secret_key')
          ..remove('cloud_token');

    bool hadTerminal = false;
    final Stream<ModelStreamEvent> stream = _modelClient.streamCloud(
      cloudBaseUrl: cloudBaseUrl,
      cloudToken: cloudToken,
      requestBody: sanitizedBody,
      cancelToken: turn.cancelToken,
    );

    await for (final ModelStreamEvent event in stream) {
      if (turn.cancelled) {
        await finishPersistence(status: 'cancelled', errorCode: 'CANCELLED');
        return;
      }
      switch (event) {
        case ModelMetaEvent():
          break;
        case ModelDeltaEvent(:final String text):
          final bool ok = await emit(<String, dynamic>{
            'type': 'delta',
            'text': text,
          });
          if (!ok) {
            await finishPersistence(status: 'cancelled', errorCode: 'CANCELLED');
            return;
          }
        case ModelUsageEvent(
            :final int? promptTokens,
            :final int? completionTokens,
          ):
          await emit(<String, dynamic>{
            'type': 'usage',
            if (promptTokens != null) 'prompt_tokens': promptTokens,
            if (completionTokens != null) 'completion_tokens': completionTokens,
          });
        case ModelDoneEvent(:final String finishReason):
          hadTerminal = true;
          await emit(<String, dynamic>{
            'type': 'done',
            'finish': finishReason,
          });
          await finishPersistence(status: 'done', finishReason: finishReason);
        case ModelErrorEvent(:final String code, :final String message):
          hadTerminal = true;
          await emit(<String, dynamic>{
            'type': 'error',
            'code': code,
            'message': message,
          });
          await finishPersistence(status: 'error', errorCode: code);
        case ModelToolCallCompleteEvent():
          break;
      }
      if (hadTerminal || turn.cancelled) {
        break;
      }
    }

    if (!hadTerminal && !turn.cancelled && !turn.terminated) {
      await emit(const <String, dynamic>{
        'type': 'done',
        'finish': 'stop',
      });
      await finishPersistence(status: 'done', finishReason: 'stop');
    }
  }

  ChatProtocol _parseProtocol(String wire) => switch (wire) {
        'openai_responses' => ChatProtocol.responses,
        'anthropic_messages' => ChatProtocol.anthropic,
        'gemini_generate' => ChatProtocol.gemini,
        _ => ChatProtocol.completions,
      };

  String _defaultBaseUrlFor(ChatProtocol protocol) => switch (protocol) {
        ChatProtocol.anthropic => 'https://api.anthropic.com',
        ChatProtocol.gemini => 'https://generativelanguage.googleapis.com',
        ChatProtocol.completions || ChatProtocol.responses =>
          'https://api.openai.com',
      };

  List<ProtocolMessage> _parseMessages(Object? raw) {
    if (raw is! List<dynamic>) {
      return const <ProtocolMessage>[];
    }
    final List<ProtocolMessage> out = <ProtocolMessage>[];
    for (final Object? item in raw) {
      if (item is! Map<String, dynamic>) {
        continue;
      }
      final String role = ((item['role'] as String?) ?? 'user').trim();
      final String content = (item['content'] as String?) ?? '';
      final String? toolCallId =
          (item['tool_call_id'] as String?) ?? (item['toolCallId'] as String?);
      final String? toolName = (item['tool_name'] as String?) ??
          (item['toolName'] as String?) ??
          (item['name'] as String?);
      final bool isError = item['is_error'] == true || item['isError'] == true;
      out.add(
        ProtocolMessage(
          role: role,
          content: content,
          toolCallId: toolCallId,
          toolName: toolName,
          isError: isError,
        ),
      );
    }
    return out;
  }

  void _injectLearnerContext(
    List<ProtocolMessage> conversation,
    String learnerContext,
  ) {
    for (int i = 0; i < conversation.length; i++) {
      final ProtocolMessage msg = conversation[i];
      if (msg.role != 'system') {
        break;
      }
      if (!msg.content.trimLeft().startsWith(kDcpCheckpointHeader)) {
        final String merged = msg.content.trim().isEmpty
            ? learnerContext
            : '${msg.content.trimRight()}\n\n$learnerContext';
        conversation[i] = ProtocolMessage.system(merged);
        return;
      }
    }
    conversation.insert(0, ProtocolMessage.system(learnerContext));
  }

  DcpMessage _toDcpMessage(ProtocolMessage msg, {String? turnId}) {
    return DcpMessage(
      role: msg.role,
      content: msg.content,
      toolCallId: msg.toolCallId,
      toolName: msg.toolName,
      toolCalls: msg.toolCalls
          .map(
            (ProtocolToolCall tc) => <String, dynamic>{
              'id': tc.id,
              'index': tc.index,
              'type': 'function',
              'function': <String, dynamic>{
                'name': tc.name,
                'arguments': tc.argumentsJson,
              },
            },
          )
          .toList(growable: false),
      isError: msg.isError,
      turnId: turnId,
    );
  }

  ProtocolMessage _fromDcpMessage(DcpMessage msg) {
    final List<ProtocolToolCall> calls = <ProtocolToolCall>[];
    for (int i = 0; i < msg.toolCalls.length; i++) {
      final Map<String, dynamic> raw = msg.toolCalls[i];
      final Object? fn = raw['function'];
      final String id = (raw['id'] as String?) ?? 'call_$i';
      final int index = (raw['index'] as num?)?.toInt() ?? i;
      String name = (raw['name'] as String?) ?? '';
      String argsJson = '{}';
      if (fn is Map) {
        name = (fn['name'] as String?) ?? name;
        final Object? rawArgs = fn['arguments'];
        if (rawArgs is String) {
          argsJson = rawArgs;
        } else if (rawArgs != null) {
          argsJson = jsonEncode(rawArgs);
        }
      } else if (raw.containsKey('arguments')) {
        final Object? rawArgs = raw['arguments'];
        if (rawArgs is String) {
          argsJson = rawArgs;
        } else if (rawArgs != null) {
          argsJson = jsonEncode(rawArgs);
        }
      }
      Map<String, dynamic> parsedArgs = const <String, dynamic>{};
      String? parseError;
      try {
        final Object? decoded = jsonDecode(argsJson);
        if (decoded is Map<String, dynamic>) {
          parsedArgs = decoded;
        }
      } on Object catch (err) {
        parseError = err.toString();
      }
      calls.add(
        ProtocolToolCall(
          id: id,
          name: name,
          index: index,
          argumentsJson: argsJson,
          arguments: parsedArgs,
          parseError: parseError,
        ),
      );
    }
    return ProtocolMessage(
      role: msg.role,
      content: msg.content,
      toolCalls: calls,
      toolCallId: msg.toolCallId,
      toolName: msg.toolName,
      isError: msg.isError,
    );
  }

  int? _intOf(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    return null;
  }
}
