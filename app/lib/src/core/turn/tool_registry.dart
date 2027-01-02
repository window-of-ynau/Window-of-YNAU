// Tool registry, built-in v2 tool specifications, argument validation, and
// decoupled execution interface (so SQLite / PersonalDatabase plugs in cleanly
// during Stage B integration).

import 'dart:async';
import 'dart:convert';

import '../../l10n/memory_kb_strings.dart';
import '../db/personal_database.dart';
import '../kb/kb_engine.dart';
import '../kb/kb_models.dart';
import '../model/model_client.dart';
import '../model/protocol_adapter.dart';
import 'context_compactor.dart';

/// Platform availability of a tool.
enum PlatformSupport {
  all,
  desktopOnly,
}

/// Execution context passed to tool handlers.
class ToolExecutionContext {
  const ToolExecutionContext({
    required this.cancelToken,
    this.dbPath,
    this.sessionId,
    this.turnId,
    this.blobStore,
    this.kbEngine,
  });

  final CancelToken cancelToken;
  final String? dbPath;
  final String? sessionId;
  final String? turnId;
  final MemoryBlobStore? blobStore;
  final KbPackEngine? kbEngine;
}

/// Outcome of a single tool invocation.
class ToolExecutionResult {
  const ToolExecutionResult({
    required this.ok,
    required this.summary,
    this.data,
    this.errorCode,
  });

  const ToolExecutionResult.success({
    required this.summary,
    this.data,
  })  : ok = true,
        errorCode = null;

  const ToolExecutionResult.failure({
    required String this.errorCode,
    required this.summary,
    this.data,
  }) : ok = false;

  final bool ok;
  final String summary;
  final Object? data;
  final String? errorCode;

  /// Formats the tool result for inclusion as the model's `tool` role message.
  String toModelOutput() {
    if (ok) {
      if (data == null) {
        return summary;
      }
      if (data is String) {
        return data as String;
      }
      return jsonEncode(<String, dynamic>{
        'ok': true,
        'summary': summary,
        'data': data,
      });
    }
    return jsonEncode(<String, dynamic>{
      'ok': false,
      'code': errorCode ?? 'TOOL_ERROR',
      'summary': summary,
      if (data != null) 'data': data,
    });
  }
}

/// Callback interface for executing a validated tool call.
typedef ToolExecutor = Future<ToolExecutionResult> Function(
  String toolName,
  Map<String, dynamic> args,
  ToolExecutionContext context,
);

/// Argument validator returning a human-readable reason on failure, or null
/// when arguments are valid.
typedef ToolArgsValidator = String? Function(Map<String, dynamic> args);

/// Declarative definition of a tool exposed to the model.
class ToolDefinition {
  const ToolDefinition({
    required this.name,
    required this.description,
    required this.parametersSchema,
    this.platformSupport = PlatformSupport.all,
    this.validator,
  });

  final String name;
  final String description;
  final Map<String, dynamic> parametersSchema;
  final PlatformSupport platformSupport;
  final ToolArgsValidator? validator;

  ProtocolToolSpec toProtocolSpec() => ProtocolToolSpec(
        name: name,
        description: description,
        parametersSchema: parametersSchema,
      );
}

/// Built-in v0.9 + v2 tool definitions matching Yunong's wire contracts.
class BuiltinTools {
  const BuiltinTools._();

  static const ToolDefinition memorySearch = ToolDefinition(
    name: 'memory_search',
    description: '搜索用户的本地记忆与笔记存档，按关键词返回最相关的条目。',
    parametersSchema: const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{
        'query': <String, dynamic>{
          'type': 'string',
          'description': '要搜索的关键词（必填，不能为空）',
        },
        'limit': <String, dynamic>{
          'type': 'integer',
          'description': '返回的最大条数（1-50，默认 5）',
          'minimum': 1,
          'maximum': 50,
        },
      },
      'required': <String>['query'],
      'additionalProperties': false,
    },
    validator: _validateMemorySearch,
  );

  static const ToolDefinition memorySave = ToolDefinition(
    name: 'memory_save',
    description: '保存一条新的本地记忆（笔记、摘要或事实）到端侧数据库。',
    parametersSchema: const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{
        'title': <String, dynamic>{
          'type': 'string',
          'description': '记忆标题（必填）',
        },
        'content': <String, dynamic>{
          'type': 'string',
          'description': '记忆正文内容（必填）',
        },
        'kind': <String, dynamic>{
          'type': 'string',
          'enum': <String>['note', 'summary', 'fact'],
          'description': '记忆分类：note / summary / fact，默认 note',
        },
        'source': <String, dynamic>{
          'type': 'string',
          'description': '可选来源标记',
        },
      },
      'required': <String>['title', 'content'],
      'additionalProperties': false,
    },
    validator: _validateMemorySave,
  );

  static const ToolDefinition timetableQuery = ToolDefinition(
    name: 'timetable_query',
    description: '查询用户已导入的本地课程表，可按学期、教学周次、星期几筛选。',
    parametersSchema: const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{
        'term': <String, dynamic>{
          'type': 'string',
          'description': '学期标识（例如 2026-2027-1）；省略则使用当前学期',
        },
        'week': <String, dynamic>{
          'type': 'integer',
          'description': '第几教学周（1-30）；省略则使用当前周或全部',
          'minimum': 1,
          'maximum': 30,
        },
        'weekday': <String, dynamic>{
          'type': 'integer',
          'description': '星期几（1=周一 … 7=周日）；省略则返回整周',
          'minimum': 1,
          'maximum': 7,
        },
      },
      'additionalProperties': false,
    },
    validator: _validateTimetableQuery,
  );

  static const ToolDefinition webSearch = ToolDefinition(
    name: 'web_search',
    description: '联网检索实时网页信息（仅在已配置搜索通道时可用）。',
    parametersSchema: const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{
        'query': <String, dynamic>{
          'type': 'string',
          'description': '检索关键词（必填）',
        },
        'max_results': <String, dynamic>{
          'type': 'integer',
          'description': '最大返回结果条数（1-10，默认 5）',
          'minimum': 1,
          'maximum': 10,
        },
      },
      'required': <String>['query'],
      'additionalProperties': false,
    },
    validator: _validateWebSearch,
  );

  static const ToolDefinition memoryRestore = ToolDefinition(
    name: 'memory_restore',
    description: DcpS.memoryRestoreDescription,
    platformSupport: PlatformSupport.all,
    parametersSchema: const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{
        'ref': <String, dynamic>{
          'type': 'string',
          'description': DcpS.memoryRestoreRefParam,
        },
        'offset': <String, dynamic>{
          'type': 'integer',
          'description': DcpS.memoryRestoreOffsetParam,
          'minimum': 0,
        },
        'max_chars': <String, dynamic>{
          'type': 'integer',
          'description': DcpS.memoryRestoreMaxCharsParam,
          'minimum': 1,
          'maximum': 16000,
        },
      },
      'required': <String>['ref'],
      'additionalProperties': false,
    },
    validator: _validateMemoryRestore,
  );

  static const ToolDefinition kbSearch = ToolDefinition(
    name: 'kb_search',
    description: KbPackS.toolKbSearchDescription,
    platformSupport: PlatformSupport.all,
    parametersSchema: const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{
        'query': <String, dynamic>{
          'type': 'string',
          'description': KbPackS.toolKbSearchQueryParam,
        },
        'pack_id': <String, dynamic>{
          'type': 'string',
          'description': KbPackS.toolKbSearchPackIdParam,
        },
        'limit': <String, dynamic>{
          'type': 'integer',
          'description': KbPackS.toolKbSearchLimitParam,
          'minimum': 1,
          'maximum': 20,
        },
      },
      'required': <String>['query'],
      'additionalProperties': false,
    },
    validator: _validateKbSearch,
  );

  static List<ToolDefinition> get all => <ToolDefinition>[
        memorySearch,
        memorySave,
        memoryRestore,
        kbSearch,
        timetableQuery,
        webSearch,
      ];

  /// Creates a [ToolRegistry] pre-populated with all built-in tool specs.
  static ToolRegistry createDefaultRegistry({
    bool includeWebSearch = true,
    bool includeKbSearch = true,
  }) {
    final ToolRegistry registry = ToolRegistry();
    registry.register(memorySearch);
    registry.register(memorySave);
    registry.register(memoryRestore, handler: executeMemoryRestore);
    if (includeKbSearch) {
      registry.register(kbSearch, handler: executeKbSearch);
    }
    registry.register(timetableQuery);
    if (includeWebSearch) {
      registry.register(webSearch);
    }
    return registry;
  }

  /// Built-in executor for `kb_search` querying locally unlocked encrypted
  /// commercial knowledge packs via [ToolExecutionContext.kbEngine].
  static Future<ToolExecutionResult> executeKbSearch(
    String toolName,
    Map<String, dynamic> args,
    ToolExecutionContext context,
  ) async {
    final KbPackEngine? engine = context.kbEngine;
    if (engine == null) {
      return const ToolExecutionResult.failure(
        errorCode: 'NOT_READY',
        summary: KbPackS.toolKbSearchNoEngine,
      );
    }

    final String query = ((args['query'] as String?) ?? '').trim();
    final String packId = ((args['pack_id'] as String?) ?? '').trim();
    final int limit = (args['limit'] as num?)?.toInt() ?? 5;

    try {
      final List<KbSearchHit> hits = packId.isNotEmpty
          ? await engine.search(packId, query, limit: limit)
          : await engine.searchAllUnlocked(query, limit: limit);
      if (hits.isEmpty && packId.isEmpty) {
        final List<InstalledKbPackRecord> installed = engine.listInstalledPacks();
        bool anyUnlocked = false;
        for (final InstalledKbPackRecord rec in installed) {
          if (await engine.stateOf(rec.packId) == KbPackState.unlocked) {
            anyUnlocked = true;
            break;
          }
        }
        if (!anyUnlocked) {
          return const ToolExecutionResult.failure(
            errorCode: 'PACK_LOCKED',
            summary: KbPackS.toolKbSearchNoUnlocked,
          );
        }
      }
      final List<Map<String, dynamic>> payload = hits
          .map(
            (KbSearchHit h) => <String, dynamic>{
              'pack_id': h.packId,
              'entry_id': h.entryId,
              'category': h.category,
              'title': h.title,
              'snippet': h.snippet,
              'source_ref': h.sourceRef,
              'tags': h.tags,
              'score': h.score,
            },
          )
          .toList(growable: false);
      return ToolExecutionResult.success(
        summary: hits.isEmpty
            ? KbPackS.noSearchHits
            : KbPackS.searchHitCount(hits.length),
        data: <String, dynamic>{
          'query': query,
          'hits': payload,
        },
      );
    } on KbException catch (err) {
      return ToolExecutionResult.failure(
        errorCode: err.code,
        summary: KbPackS.errorForCode(err.code, err.message),
      );
    }
  }

  static String? _validateKbSearch(Map<String, dynamic> args) {
    final Object? query = args['query'];
    if (query is! String || query.trim().isEmpty) {
      return KbPackS.toolKbSearchBadQuery;
    }
    final Object? packId = args['pack_id'];
    if (packId != null && packId is! String) {
      return KbPackS.toolKbSearchBadPackId;
    }
    final Object? limit = args['limit'];
    if (limit != null && (limit is! int || limit < 1 || limit > 20)) {
      return KbPackS.toolKbSearchBadLimit;
    }
    return null;
  }

  /// Built-in executor for `memory_restore` recovering DCP-pruned blobs via
  /// [MemoryRestoreHandler] backed by [ToolExecutionContext.blobStore] or
  /// `PersonalDatabasePool.open(context.dbPath)`.
  static Future<ToolExecutionResult> executeMemoryRestore(
    String toolName,
    Map<String, dynamic> args,
    ToolExecutionContext context,
  ) async {
    MemoryBlobStore? store = context.blobStore;
    if (store == null) {
      final String? path = context.dbPath?.trim();
      if (path != null && path.isNotEmpty) {
        final PersonalDatabase db = PersonalDatabasePool.open(path);
        store = PersonalDbBlobStore(db);
      }
    }
    if (store == null) {
      return const ToolExecutionResult.failure(
        errorCode: 'NOT_READY',
        summary: DcpS.memoryRestoreNoStore,
      );
    }

    final String ref = ((args['ref'] as String?) ?? '').trim();
    final int offset = (args['offset'] as num?)?.toInt() ?? 0;
    final int maxChars = (args['max_chars'] as num?)?.toInt() ?? 4000;
    final MemoryRestoreResult result = MemoryRestoreHandler(store).restore(
      ref,
      offset: offset,
      maxChars: maxChars,
    );
    if (!result.found) {
      return ToolExecutionResult.failure(
        errorCode: 'NOT_FOUND',
        summary: DcpS.memoryRestoreNotFound(result.blobId),
        data: result.toJson(),
      );
    }
    return ToolExecutionResult.success(
      summary: DcpS.memoryRestoreOkSummary(
        blobId: result.blobId,
        returnedChars: result.content.length,
        totalChars: result.totalChars,
        truncated: result.truncated,
      ),
      data: result.toJson(),
    );
  }

  static String? _validateMemoryRestore(Map<String, dynamic> args) {
    final Object? ref = args['ref'];
    if (ref is! String || ref.trim().isEmpty) {
      return DcpS.memoryRestoreBadRef;
    }
    final Object? offset = args['offset'];
    if (offset != null && (offset is! int || offset < 0)) {
      return DcpS.memoryRestoreBadOffset;
    }
    final Object? maxChars = args['max_chars'];
    if (maxChars != null && (maxChars is! int || maxChars < 1 || maxChars > 16000)) {
      return DcpS.memoryRestoreBadMaxChars;
    }
    return null;
  }

  static String? _validateMemorySearch(Map<String, dynamic> args) {
    final Object? query = args['query'];
    if (query is! String || query.trim().isEmpty) {
      return 'memory_search 缺少有效的 query 参数';
    }
    final Object? limit = args['limit'];
    if (limit != null) {
      if (limit is! int || limit < 1 || limit > 50) {
        return 'memory_search 的 limit 必须为 1-50 的整数';
      }
    }
    return null;
  }

  static String? _validateMemorySave(Map<String, dynamic> args) {
    final Object? title = args['title'];
    if (title is! String || title.trim().isEmpty) {
      return 'memory_save 缺少有效的 title 参数';
    }
    final Object? content = args['content'];
    if (content is! String || content.trim().isEmpty) {
      return 'memory_save 缺少有效的 content 参数';
    }
    final Object? kind = args['kind'];
    if (kind != null &&
        (kind is! String ||
            !<String>['note', 'summary', 'fact'].contains(kind))) {
      return 'memory_save 的 kind 必须是 note / summary / fact';
    }
    final Object? source = args['source'];
    if (source != null && source is! String) {
      return 'memory_save 的 source 必须是字符串';
    }
    return null;
  }

  static String? _validateTimetableQuery(Map<String, dynamic> args) {
    final Object? term = args['term'];
    if (term != null && term is! String) {
      return 'timetable_query 的 term 必须是字符串';
    }
    final Object? week = args['week'];
    if (week != null && (week is! int || week < 1 || week > 30)) {
      return 'timetable_query 的 week 必须为 1-30 的整数';
    }
    final Object? weekday = args['weekday'];
    if (weekday != null && (weekday is! int || weekday < 1 || weekday > 7)) {
      return 'timetable_query 的 weekday 必须为 1-7 的整数';
    }
    return null;
  }

  static String? _validateWebSearch(Map<String, dynamic> args) {
    final Object? query = args['query'];
    if (query is! String || query.trim().isEmpty) {
      return 'web_search 缺少有效的 query 参数';
    }
    final Object? maxResults = args['max_results'];
    if (maxResults != null &&
        (maxResults is! int || maxResults < 1 || maxResults > 10)) {
      return 'web_search 的 max_results 必须为 1-10 的整数';
    }
    return null;
  }
}

/// Registry of declared tools, their validators, and optional per-tool handlers.
class ToolRegistry {
  ToolRegistry();

  /// Creates a registry pre-populated with all built-in tools (including
  /// `memory_restore` wired to `PersonalDbBlobStore`).
  factory ToolRegistry.withBuiltins({bool includeWebSearch = true}) =>
      BuiltinTools.createDefaultRegistry(includeWebSearch: includeWebSearch);

  final Map<String, ToolDefinition> _definitions = <String, ToolDefinition>{};
  final Map<String, ToolExecutor> _handlers = <String, ToolExecutor>{};

  void register(ToolDefinition definition, {ToolExecutor? handler}) {
    _definitions[definition.name] = definition;
    if (handler != null) {
      _handlers[definition.name] = handler;
    }
  }

  void bindHandler(String name, ToolExecutor handler) {
    _handlers[name] = handler;
  }

  void unregister(String name) {
    _definitions.remove(name);
    _handlers.remove(name);
  }

  ToolDefinition? get(String name) => _definitions[name];

  List<ToolDefinition> availableTools({bool isDesktop = true}) =>
      _definitions.values
          .where(
            (ToolDefinition def) =>
                isDesktop || def.platformSupport == PlatformSupport.all,
          )
          .toList(growable: false);

  List<ProtocolToolSpec> protocolSpecs({bool isDesktop = true}) =>
      availableTools(isDesktop: isDesktop)
          .map((ToolDefinition def) => def.toProtocolSpec())
          .toList(growable: false);

  /// Validates [args] against the registered tool schema/validator.
  /// Returns null when valid, or an error description when invalid.
  String? validateArgs(String name, Map<String, dynamic> args) {
    final ToolDefinition? def = _definitions[name];
    if (def == null) {
      return '未知工具：$name';
    }
    final Object? requiredList = def.parametersSchema['required'];
    if (requiredList is List<dynamic>) {
      for (final Object? req in requiredList) {
        if (req is String && !args.containsKey(req)) {
          return '$name 缺少必填参数：$req';
        }
      }
    }
    final ToolArgsValidator? custom = def.validator;
    if (custom != null) {
      return custom(args);
    }
    return null;
  }

  /// Validates and executes [name] with [args].
  Future<ToolExecutionResult> execute(
    String name,
    Map<String, dynamic> args,
    ToolExecutionContext context, {
    ToolExecutor? fallbackExecutor,
    bool isDesktop = true,
  }) async {
    if (context.cancelToken.isCancelled) {
      return const ToolExecutionResult.failure(
        errorCode: 'CANCELLED',
        summary: '已取消',
      );
    }

    final ToolDefinition? def = _definitions[name];
    if (def == null ||
        (!isDesktop && def.platformSupport == PlatformSupport.desktopOnly)) {
      return ToolExecutionResult.failure(
        errorCode: 'NOT_ALLOWED',
        summary: '未授权的工具：$name',
      );
    }

    final String? validationError = validateArgs(name, args);
    if (validationError != null) {
      return ToolExecutionResult.failure(
        errorCode: 'BAD_ARGS',
        summary: validationError,
      );
    }

    final ToolExecutor? handler = _handlers[name] ?? fallbackExecutor;
    if (handler == null) {
      return ToolExecutionResult.failure(
        errorCode: 'TOOL_ERROR',
        summary: '工具执行器未注册：$name',
      );
    }

    try {
      return await handler(name, args, context);
    } on TimeoutException {
      return const ToolExecutionResult.failure(
        errorCode: 'TIMEOUT',
        summary: '工具执行超时，已放弃本次结果',
      );
    } on Object catch (err) {
      return ToolExecutionResult.failure(
        errorCode: 'TOOL_ERROR',
        summary: sanitizeUpstreamError(err.toString()),
      );
    }
  }
}
