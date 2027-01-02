// 流式对话与工具调用服务（v2 纯 Dart：零 FFI、零原生 DLL）。
//
// 默认后端为纯 Dart [DartChatBackend]，统一对接：
// - `PersonalDatabasePool`（统一 `personal.db`）：`timetable_query`（真正按 week/weekday 过滤）、
//   `memory_search`（FTS5 + CJK 回退）、`memory_save`（写入并同步 FTS5）；
// - `DartSearchBackend`：`web_search`（诚实报告未配置或走 BYOK/云端代理）；
// - `PersonalDbTurnPersistenceHook`：把 Turn 与单调递增 `seq` 事件落 `personal.db`；
// - `SecretService`：按 `secretKey` 在端侧安全存储中解析凭据明文（绝不进日志/UI）。

import 'dart:async';
import 'dart:convert';

import 'app_paths.dart';
import 'db/personal_database.dart';
import 'kb/kb_engine.dart';
import 'search/dart_search_backend.dart';
import 'secret_service.dart';
import 'turn/tool_registry.dart';
import 'turn/turn_engine.dart';

/// 通道：BYOK 直连厂商 / 套餐代理。
enum ChatChannel {
  byok('byok', 'BYOK 直连'),
  cloud('cloud', '套餐通道');

  const ChatChannel(this.wire, this.label);

  /// 协议线名（不要改）
  final String wire;
  final String label;
}

/// 协议（四协议之一）。
enum ChatProtocol {
  completions('openai_completions', 'OpenAI Completions'),
  responses('openai_responses', 'OpenAI Responses'),
  anthropic('anthropic_messages', 'Anthropic Messages'),
  gemini('gemini_generate', 'Google Gemini');

  const ChatProtocol(this.wire, this.label);

  final String wire;
  final String label;
}

/// 一条对话消息（发请求用）。
class ChatTurn {
  const ChatTurn({required this.role, required this.content});

  factory ChatTurn.user(String content) => ChatTurn(role: 'user', content: content);
  factory ChatTurn.assistant(String content) =>
      ChatTurn(role: 'assistant', content: content);

  final String role;
  final String content;

  Map<String, dynamic> toJson() => <String, dynamic>{'role': role, 'content': content};
}

/// 一次流式请求。
class ChatRequestDto {
  const ChatRequestDto({
    required this.channel,
    required this.model,
    required this.messages,
    this.protocol = ChatProtocol.completions,
    this.apiKey,
    this.secretKey,
    this.dataDir,
    this.dbPath,
    this.toolChoice,
    this.cloudToken,
    this.baseUrl,
    this.cloudBaseUrl,
    this.maxOutputTokens,
    this.sessionId,
    this.turnId,
  });

  final ChatChannel channel;
  final String model;
  final List<ChatTurn> messages;
  final ChatProtocol protocol;

  /// BYOK 的 Key（**仅测试/命令行**用；App 走 [secretKey] 由安全存储读取）
  final String? apiKey;

  /// 安全存储里的 key 名（如 `byok_api_key` / `provider_<id>`）
  final String? secretKey;

  /// 应用数据目录
  final String? dataDir;

  /// 统一个人数据库 `personal.db` 的**文件路径**（给出后自动启用本地工具）。
  final String? dbPath;

  /// 调试开关 —— `required` 时强制模型调用至少一个工具。
  final String? toolChoice;

  /// 套餐通道的访问令牌
  final String? cloudToken;
  final String? baseUrl;
  final String? cloudBaseUrl;
  final int? maxOutputTokens;
  final String? sessionId;
  final String? turnId;

  String toJson() => jsonEncode(<String, dynamic>{
        'channel': channel.wire,
        'protocol': protocol.wire,
        'model': model,
        'messages': messages.map((ChatTurn turn) => turn.toJson()).toList(),
        if (secretKey != null && secretKey!.isNotEmpty) 'secret_key': secretKey,
        if (dataDir != null && dataDir!.isNotEmpty) 'data_dir': dataDir,
        if (dbPath != null && dbPath!.isNotEmpty) 'db_path': dbPath,
        if (toolChoice != null && toolChoice!.isNotEmpty) 'tool_choice': toolChoice,
        if (apiKey != null && apiKey!.isNotEmpty) 'api_key': apiKey,
        if (cloudToken != null && cloudToken!.isNotEmpty) 'cloud_token': cloudToken,
        if (baseUrl != null && baseUrl!.isNotEmpty) 'base_url': baseUrl,
        if (cloudBaseUrl != null && cloudBaseUrl!.isNotEmpty) 'cloud_base_url': cloudBaseUrl,
        if (maxOutputTokens != null) 'max_output_tokens': maxOutputTokens,
        if (sessionId != null) 'session_id': sessionId,
        if (turnId != null) 'turn_id': turnId,
      });
}

/// 流式事件种类（与 `Chunk` 的 `type` 一一对应）。
enum ChatEventKind { meta, delta, toolCall, toolResult, usage, done, error, ping, unknown }

/// 一条流式事件。
class ChatEvent {
  const ChatEvent({
    required this.kind,
    this.text,
    this.requestId,
    this.model,
    this.channel,
    this.errorCode,
    this.errorMessage,
    this.promptTokens,
    this.completionTokens,
    this.finishReason,
    this.toolCallId,
    this.toolName,
    this.toolArgs,
    this.toolOk,
    this.toolSummary,
    this.toolsEnabled,
    this.tools,
  });

  final ChatEventKind kind;
  final String? text;
  final String? requestId;
  final String? model;
  final String? channel;
  final String? errorCode;
  final String? errorMessage;
  final int? promptTokens;
  final int? completionTokens;
  final String? finishReason;

  // ---- 工具调用（t102）----
  /// 同一次调用的 started/completed 用同一个 id 配对。
  final String? toolCallId;

  /// 工具名（如 `timetable_query`）。
  final String? toolName;

  /// 参数 JSON 原文（UI 折叠展示，不做结构假设）。
  final String? toolArgs;

  /// 结果是否成功；失败时 [errorCode]/[errorMessage] 会带上原因。
  final bool? toolOk;

  /// 结果的一句话摘要（如「找到 2 门课」），不含大段 JSON。
  final String? toolSummary;

  /// meta 帧里的工具状态（t122：判断“没挂工具”还是“模型不调用”）。
  final bool? toolsEnabled;
  final List<String>? tools;

  bool get isTerminal => kind == ChatEventKind.done || kind == ChatEventKind.error;

  /// 解析一条 Chunk JSON（容错：未知字段/未知类型不崩）。
  factory ChatEvent.fromJsonString(String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return const ChatEvent(kind: ChatEventKind.unknown);
    }
    if (decoded is! Map<String, dynamic>) {
      return const ChatEvent(kind: ChatEventKind.unknown);
    }
    final String? type = decoded['type'] as String?;
    final Object? usage = decoded['usage'];
    return ChatEvent(
      kind: _kindOf(type),
      text: decoded['text'] as String?,
      requestId: decoded['request_id'] as String?,
      model: decoded['model'] as String?,
      channel: (decoded['channel'] as String?) ??
          ((decoded['channel'] as Map<dynamic, dynamic>?)?['channel'] as String?),
      errorCode: (decoded['code'] as String?) ?? _codeOf(decoded['code']),
      errorMessage: decoded['message'] as String?,
      promptTokens: _intOf(
        decoded['prompt_tokens'] ?? (usage is Map ? usage['prompt_tokens'] : null),
      ),
      completionTokens: _intOf(
        decoded['completion_tokens'] ?? (usage is Map ? usage['completion_tokens'] : null),
      ),
      finishReason: decoded['finish'] as String? ?? decoded['reason'] as String?,
      toolCallId: (decoded['call_id'] as String?) ?? (decoded['id'] as String?),
      toolName: decoded['name'] as String?,
      toolArgs: _toolArgsText(decoded['args'] ?? decoded['arguments']),
      toolOk: decoded['ok'] is bool ? decoded['ok'] as bool : null,
      toolSummary: decoded['summary'] as String?,
      toolsEnabled: decoded['tools_enabled'] is bool ? decoded['tools_enabled'] as bool : null,
      tools: decoded['tools'] is List
          ? (decoded['tools'] as List<dynamic>)
              .map((dynamic item) => item is Map ? '${item['name'] ?? ''}' : '$item')
              .where((String name) => name.isNotEmpty)
              .toList(growable: false)
          : null,
    );
  }

  static ChatEventKind _kindOf(String? type) => switch (type) {
        'meta' => ChatEventKind.meta,
        'delta' => ChatEventKind.delta,
        'tool_call' => ChatEventKind.toolCall,
        'tool_result' => ChatEventKind.toolResult,
        'usage' => ChatEventKind.usage,
        'done' => ChatEventKind.done,
        'error' => ChatEventKind.error,
        'ping' => ChatEventKind.ping,
        _ => ChatEventKind.unknown,
      };

  static String? _codeOf(Object? value) {
    if (value == null) {
      return null;
    }
    return value is String ? value : value.toString();
  }

  static int? _intOf(Object? value) {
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
}

/// 错误码 → 用户可读文案（**不显示原始错误串**）。
String describeChatError(String? code) => switch (code) {
      'UNAUTHORIZED' => '还没填 API Key / 套餐令牌：请在设置里填写后重试',
      'TOKEN_EXPIRED' => '登录已过期，请重新登录',
      'QUOTA_EXCEEDED' => '套餐已到期或额度用完',
      'RATE_LIMITED' => '请求太频繁，请稍后再试',
      'CONCURRENCY_LIMIT' => '上一条回复还没结束，请先停止再发',
      'MESSAGE_TOO_LARGE' => '这一条内容太长了，请精简后再发',
      'UPSTREAM_TIMEOUT' => '上游响应超时，请重试',
      'UPSTREAM_ERROR' => '模型服务暂时不可用，请稍后重试',
      'CANCELLED' => '已停止生成',
      _ => '出错了，请稍后重试',
    };

/// 一次对话的运行时诊断（**内存对象**，供界面读取；不打印日志、绝不含 Key 明文）。
class ChatDiagnostics {
  bool sendCalled = false;
  String channel = '';
  String model = '';
  String baseUrl = '';
  String protocol = '';
  int? handle;
  bool callbackRegistered = false;
  String? callbackError;
  int eventsReceived = 0;
  String? lastEventKind;
  int deltaCount = 0;
  int lastDeltaLength = 0;
  String mergedText = '';
  String? lastError;
  DateTime? finishedAt;
  DateTime? startedAt;

  /// 界面横幅（3 秒无事件时显示）。
  String get banner =>
      '对话没有启动 · 通道=$channel · handle=${handle ?? "-"} · '
      '回调注册=${callbackRegistered ? "成功" : "失败${callbackError == null ? "" : "($callbackError)"}"} · '
      '已收到事件=$eventsReceived · 最后错误=${lastError ?? "无"}';

  /// 复制给开发者的完整诊断（不含任何凭据）。
  String toClipboardText() => <String>[
        'send_called=$sendCalled',
        'channel=$channel',
        'model=$model',
        'base_url=$baseUrl',
        'protocol=$protocol',
        'handle=${handle ?? "-"}',
        'callback_registered=$callbackRegistered',
        'callback_error=${callbackError ?? "-"}',
        'events_received=$eventsReceived',
        'last_event=${lastEventKind ?? "-"}',
        'last_error=${lastError ?? "-"}',
        'started_at=${startedAt?.toIso8601String() ?? "-"}',
        'finished_at=${finishedAt?.toIso8601String() ?? "-"}',
      ].join(' | ');
}

/// 一次对话的句柄（事件流 + 取消）。
class ChatStream {
  ChatStream._(
    this._events,
    this._handle,
    this._backend,
    this._onClose,
    this.diagnostics,
  );

  final ChatDiagnostics diagnostics;
  final Stream<ChatEvent> _events;
  final int _handle;
  final ChatBackend _backend;
  final void Function() _onClose;

  Stream<ChatEvent> get events => _events;

  /// 停止生成（不再消费上游；幂等）。
  void cancel() {
    if (_handle > 0) {
      _backend.cancel(_handle);
    }
    _onClose();
  }
}

/// 对话引擎后端抽象（生产默认纯 Dart [DartChatBackend]，测试可注入 fake）。
abstract class ChatBackend {
  /// 发起流；`onChunk` 由后端在收到每个 Chunk 时调用（返回 true 表示继续）。
  int start(String requestJson, bool Function(String chunkJson) onChunk);

  void cancel(int handle);
}

/// 基于 `personal.db` 的纯 Dart 内置工具执行器。
///
/// 统一读取 `PersonalDatabasePool.open(dbPath)`：
/// - `timetable_query(term?, week?, weekday?)`：真实过滤 `weeks_json` 与 `weekday`；
/// - `memory_search(query, limit?)`：FTS5 + CJK 子串/缩写检索；
/// - `memory_save(kind?, title, content, source?)`：写入 `memory_items` 并同步 `personal_fts`；
/// - `web_search(query, max_results?)`：委托 [DartSearchBackend]。
ToolExecutor createPersonalDbToolExecutor({
  DartSearchBackend? searchBackend,
  String? defaultDbPath,
}) {
  final DartSearchBackend effectiveSearch =
      searchBackend ?? DartSearchBackend.fixed(const SearchConfig());

  return (
    String toolName,
    Map<String, dynamic> args,
    ToolExecutionContext context,
  ) async {
    final String effectiveDbPath =
        (context.dbPath != null && context.dbPath!.trim().isNotEmpty)
            ? context.dbPath!.trim()
            : (defaultDbPath ?? AppPaths.databasePath);

    switch (toolName) {
      case 'timetable_query':
        return _executeTimetableQuery(effectiveDbPath, args);
      case 'memory_search':
        return _executeMemorySearch(effectiveDbPath, args);
      case 'memory_save':
        return _executeMemorySave(effectiveDbPath, args);
      case 'web_search':
        return _executeWebSearch(effectiveSearch, args);
      default:
        return ToolExecutionResult.failure(
          errorCode: 'NOT_ALLOWED',
          summary: '不支持的工具：$toolName',
        );
    }
  };
}

ToolExecutionResult _executeTimetableQuery(
  String dbPath,
  Map<String, dynamic> args,
) {
  final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
  String term = ((args['term'] as String?) ?? '').trim();
  final int? week = (args['week'] as num?)?.toInt();
  final int? weekday = (args['weekday'] as num?)?.toInt();

  if (term.isEmpty) {
    final List<TermRecord> terms = db.listTerms();
    if (terms.isEmpty) {
      return const ToolExecutionResult.success(
        summary: '没搜到相关课程（尚未导入课表）',
        data: <String, dynamic>{'courses': <dynamic>[]},
      );
    }
    term = terms.first.term;
  }

  final List<CourseRecord> courses = db.queryCourses(
    term: term,
    week: week,
    weekday: weekday,
  );
  if (courses.isEmpty) {
    return ToolExecutionResult.success(
      summary: '没搜到相关课程',
      data: <String, dynamic>{
        'term': term,
        if (week != null) 'week': week,
        if (weekday != null) 'weekday': weekday,
        'courses': <dynamic>[],
      },
    );
  }

  const List<String> weekdayLabels = <String>['一', '二', '三', '四', '五', '六', '日'];
  final List<String> previewParts = courses.take(3).map((CourseRecord c) {
    final String day = weekdayLabels[(c.weekday - 1).clamp(0, 6)];
    final String roomPart = c.room.isEmpty ? '' : '@${c.room}';
    return '${c.name}(周$day 第${c.startSection}-${c.endSection}节$roomPart)';
  }).toList(growable: false);
  final String suffix = courses.length > 3 ? ' 等' : '';

  return ToolExecutionResult.success(
    summary: '找到 ${courses.length} 门课：${previewParts.join('、')}$suffix',
    data: <String, dynamic>{
      'term': term,
      if (week != null) 'week': week,
      if (weekday != null) 'weekday': weekday,
      'courses': courses
          .map((CourseRecord c) => <String, dynamic>{
                'id': c.id,
                'name': c.name,
                'weekday': c.weekday,
                'start_section': c.startSection,
                'end_section': c.endSection,
                'room': c.room,
                'teacher': c.teacher,
                'weeks': c.weeks,
                'raw_weeks': c.rawWeeks,
              })
          .toList(growable: false),
    },
  );
}

ToolExecutionResult _executeMemorySearch(
  String dbPath,
  Map<String, dynamic> args,
) {
  final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
  final String query = ((args['query'] as String?) ?? '').trim();
  final int limit = ((args['limit'] as num?)?.toInt() ?? 5).clamp(1, 50);

  final List<PersonalSearchHit> hits = db.searchPersonalFts(
    query,
    limit: limit,
    sourceTypes: const <String>{'memory'},
  );
  if (hits.isEmpty) {
    return const ToolExecutionResult.success(
      summary: '没搜到相关记忆',
      data: <String, dynamic>{'hits': <dynamic>[]},
    );
  }
  return ToolExecutionResult.success(
    summary: '找到 ${hits.length} 条记忆',
    data: <String, dynamic>{
      'hits': hits
          .map((PersonalSearchHit h) => <String, dynamic>{
                'id': h.numericId,
                'title': h.title,
                'snippet': h.snippet,
                'score': h.score,
              })
          .toList(growable: false),
    },
  );
}

ToolExecutionResult _executeMemorySave(
  String dbPath,
  Map<String, dynamic> args,
) {
  final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
  final String kind = ((args['kind'] as String?) ?? 'note').trim();
  final String title = ((args['title'] as String?) ?? '').trim();
  final String content = ((args['content'] as String?) ?? '').trim();
  final String source = ((args['source'] as String?) ?? 'assistant').trim();

  final int id = db.insertMemoryItem(
    kind: kind,
    title: title,
    content: content,
    source: source.isEmpty ? 'assistant' : source,
  );
  return ToolExecutionResult.success(
    summary: '已保存记忆「$title」',
    data: <String, dynamic>{
      'id': id,
      'kind': kind,
      'title': title,
    },
  );
}

Future<ToolExecutionResult> _executeWebSearch(
  DartSearchBackend searchBackend,
  Map<String, dynamic> args,
) async {
  final String query = ((args['query'] as String?) ?? '').trim();
  final int maxResults = ((args['max_results'] as num?)?.toInt() ?? 5).clamp(1, 10);
  try {
    final WebSearchResponse response = await searchBackend.search(
      query,
      maxResults: maxResults,
    );
    if (response.hits.isEmpty) {
      return ToolExecutionResult.success(
        summary: '没搜到相关网页',
        data: response.toJson(),
      );
    }
    return ToolExecutionResult.success(
      summary: '找到 ${response.hits.length} 条网页结果',
      data: response.toJson(),
    );
  } on SearchBackendException catch (err) {
    return ToolExecutionResult.failure(
      errorCode: err.code,
      summary: err.message,
    );
  }
}

/// 将 Turn 与单调 `seq` 事件流持久化到统一 `personal.db` 的钩子实现。
class PersonalDbTurnPersistenceHook implements TurnPersistenceHook {
  PersonalDbTurnPersistenceHook({String? Function()? dbPathResolver})
      : _dbPathResolver = dbPathResolver;

  final String? Function()? _dbPathResolver;

  PersonalDatabase? _openIfConfigured() {
    final String? path = _dbPathResolver?.call();
    if (path == null || path.trim().isEmpty) {
      return null;
    }
    return PersonalDatabasePool.open(path.trim());
  }

  @override
  Future<void> onTurnStart({
    required String sessionId,
    required String turnId,
    required String model,
    required String channel,
  }) async {
    final PersonalDatabase? db = _openIfConfigured();
    if (db == null) {
      return;
    }
    if (db.getSession(sessionId) == null) {
      db.upsertSession(id: sessionId, title: '');
    }
    try {
      db.createTurn(
        id: turnId,
        sessionId: sessionId,
        userText: '',
        status: 'running',
        model: model,
        protocol: channel,
      );
    } on Object {
      db.updateTurnStatus(turnId: turnId, status: 'running');
    }
  }

  @override
  Future<void> onEvent({
    required String sessionId,
    required String turnId,
    required int seq,
    required Map<String, dynamic> event,
  }) async {
    final PersonalDatabase? db = _openIfConfigured();
    if (db == null) {
      return;
    }
    final String kind = (event['type'] as String?) ?? 'event';
    db.appendTurnEvent(turnId: turnId, kind: kind, payload: event);
  }

  @override
  Future<void> onTurnFinish({
    required String sessionId,
    required String turnId,
    required String status,
    String? finishReason,
    String? errorCode,
  }) async {
    final PersonalDatabase? db = _openIfConfigured();
    if (db == null) {
      return;
    }
    db.updateTurnStatus(turnId: turnId, status: status);
  }
}

/// 构造默认纯 Dart [DartChatBackend]（已接通 `personal.db` 工具、Turn 持久化与安全存储凭据解析）。
DartChatBackend createDefaultChatBackend({
  SecretService? secrets,
  DartSearchBackend? searchBackend,
  String? defaultDbPath,
  bool persistTurns = true,
  KbPackEngine? Function()? kbEngineProvider,
}) {
  final SecretService effectiveSecrets = secrets ?? SecretService();
  String? activeDbPath = defaultDbPath;

  final DartChatBackend inner = DartChatBackend(
    toolExecutor: createPersonalDbToolExecutor(
      searchBackend: searchBackend,
      defaultDbPath: defaultDbPath,
    ),
    secretResolver: (String secretKey) => effectiveSecrets.get(secretKey),
    persistenceHook: persistTurns
        ? PersonalDbTurnPersistenceHook(
            dbPathResolver: () => activeDbPath,
          )
        : null,
    kbEngineProvider: kbEngineProvider,
  );
  // 若需要按单次请求动态绑定 db_path 进行 Turn 持久化，可在 ChatService 中同步 activeDbPath。
  return _DbAwareDartChatBackend(
    delegate: inner,
    onDbPath: (String? dbPath) {
      if (dbPath != null && dbPath.trim().isNotEmpty) {
        activeDbPath = dbPath.trim();
      }
    },
  );
}

class _DbAwareDartChatBackend extends DartChatBackend {
  _DbAwareDartChatBackend({
    required DartChatBackend delegate,
    required this.onDbPath,
  }) : _delegate = delegate;

  final DartChatBackend _delegate;
  final void Function(String? dbPath) onDbPath;

  @override
  int start(String requestJson, ChatChunkCallback onChunk) {
    try {
      final Object? decoded = jsonDecode(requestJson);
      if (decoded is Map<String, dynamic>) {
        onDbPath(decoded['db_path'] as String?);
      }
    } on FormatException {
      // Malformed JSON handled by delegate.
    }
    return _delegate.start(requestJson, onChunk);
  }

  @override
  void cancel(int handle) => _delegate.cancel(handle);
}

/// 对话服务：UI 只依赖它。
class ChatService {
  ChatService({
    ChatBackend? backend,
    SecretService? secrets,
    DartSearchBackend? searchBackend,
    String? defaultDbPath,
    KbPackEngine? Function()? kbEngineProvider,
  }) : _backend = backend ??
            createDefaultChatBackend(
              secrets: secrets,
              searchBackend: searchBackend,
              defaultDbPath: defaultDbPath,
              kbEngineProvider: kbEngineProvider,
            );

  final ChatBackend _backend;

  /// 发起一次流式对话。
  ChatStream send(ChatRequestDto request) {
    final ChatDiagnostics diag = ChatDiagnostics()
      ..sendCalled = true
      ..channel = request.channel.wire
      ..model = request.model
      ..baseUrl = request.baseUrl ?? '(空)'
      ..protocol = request.protocol.wire
      ..startedAt = DateTime.now();
    final StreamController<ChatEvent> controller = StreamController<ChatEvent>();
    void close() {
      if (!controller.isClosed) {
        unawaited(controller.close());
      }
    }

    int handle = 0;
    try {
      handle = _backend.start(request.toJson(), (String chunkJson) {
        final ChatEvent event = ChatEvent.fromJsonString(chunkJson);
        diag.eventsReceived += 1;
        diag.lastEventKind = event.kind.name;
        if (event.kind == ChatEventKind.delta) {
          diag.deltaCount += 1;
          diag.lastDeltaLength = (event.text ?? '').length;
          diag.mergedText += event.text ?? '';
        }
        if (event.kind == ChatEventKind.error) {
          diag.lastError = event.errorCode ?? event.errorMessage ?? 'error';
        }
        if (!controller.isClosed) {
          controller.add(event);
        }
        if (event.isTerminal) {
          diag.finishedAt = DateTime.now();
          if (handle > 0) {
            _backend.cancel(handle);
          }
          close();
          return false;
        }
        return true;
      });
      diag.callbackRegistered = handle > 0;
    } on Object catch (err) {
      diag.callbackRegistered = false;
      diag.callbackError = err.runtimeType.toString();
      diag.lastError = '${err.runtimeType}: $err';
      diag.finishedAt = DateTime.now();
      if (!controller.isClosed) {
        controller.add(ChatEvent(
          kind: ChatEventKind.error,
          errorCode: 'INTERNAL',
          errorMessage: diag.lastError,
        ));
      }
      close();
      return ChatStream._(controller.stream, 0, _backend, close, diag);
    } finally {
      diag.handle = handle;
    }

    if (handle <= 0) {
      diag.lastError ??= '对话引擎返回无效句柄 $handle';
      diag.finishedAt = DateTime.now();
      if (!controller.isClosed) {
        controller.add(const ChatEvent(
          kind: ChatEventKind.error,
          errorCode: 'INTERNAL',
          errorMessage: '对话引擎启动失败',
        ));
      }
      close();
    }
    return ChatStream._(controller.stream, handle, _backend, close, diag);
  }
}

/// 把工具参数转成可折叠展示的文本：字符串原样，其它用紧凑 JSON。
String? _toolArgsText(Object? raw) {
  if (raw == null) {
    return null;
  }
  if (raw is String) {
    return raw;
  }
  try {
    return jsonEncode(raw);
  } on Object {
    return raw.toString();
  }
}

/// 工具状态的诊断文案（t122）：一眼判断“没挂工具”还是“模型不调用”。
String toolDiagnosticsText({bool? toolsEnabled, List<String>? tools}) {
  if (toolsEnabled == null && tools == null) {
    return 'tools_enabled=未知';
  }
  final String names = (tools == null || tools.isEmpty) ? '[]' : '[${tools.join(', ')}]';
  return 'tools_enabled=${toolsEnabled ?? '未知'} | tools=$names';
}
