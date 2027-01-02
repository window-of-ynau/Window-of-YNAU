// DSH-DCP Deterministic Zero-LLM Context Compaction Subsystem.
//
// Pure-Dart deterministic compaction inspired by dsh-dcp:
// - 0 LLM calls during compaction (100% reproducible for identical inputs)
// - CJK-aware token estimation (~2 chars/token for CJK/fullwidth, ~4 chars/token otherwise)
// - Safe tail splitting that NEVER severs assistant tool-call / tool-result pairs
// - Deterministic SHA-256 (`dcp_<12hex>`) blob persistence & on-demand `memory://` restore
// - Structured technical checkpoint markdown strictly bounded by `maxSummaryTokens`

import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart' as hash_crypto;

import '../../l10n/memory_kb_strings.dart';
import '../db/personal_database.dart';

/// Prefix marker identifying a generated DSH-DCP checkpoint system message so
/// subsequent compactions roll prior checkpoints forward instead of stacking them.
const String kDcpCheckpointHeader = '# Context Checkpoint (DSH-DCP)';

/// Prefix marker for pruned oversized tool output previews.
const String kDcpPrunedToolPrefix = '[DCP pruned tool output:';

/// Estimates token count for [text].
///
/// When [cjkAware] is `true`, CJK / fullwidth runes (`U+3000..U+9FFF`,
/// `U+F900..U+FAFF`, `U+FF00..U+FFEF`) are counted at ~2 chars/token
/// (`0.5` token/rune) and all other runes at ~4 chars/token (`0.25` token/rune),
/// rounded up with a minimum of `1` for any non-empty string.
///
/// When [cjkAware] is `false`, falls back to `(text.length / 4).ceil()`.
int estimateTokens(String text, {bool cjkAware = true}) {
  if (text.isEmpty) {
    return 0;
  }
  if (!cjkAware) {
    return math.max(1, (text.length + 3) ~/ 4);
  }
  int cjkRunes = 0;
  int otherRunes = 0;
  for (final int rune in text.runes) {
    if (_isCjkOrFullwidth(rune)) {
      cjkRunes += 1;
    } else {
      otherRunes += 1;
    }
  }
  // Exact integer ceiling of (cjkRunes * 0.5 + otherRunes * 0.25)
  // == ceil((cjkRunes * 2 + otherRunes) / 4).
  final int quarters = cjkRunes * 2 + otherRunes;
  return math.max(1, (quarters + 3) ~/ 4);
}

bool _isCjkOrFullwidth(int rune) {
  return (rune >= 0x3000 && rune <= 0x9FFF) ||
      (rune >= 0xF900 && rune <= 0xFAFF) ||
      (rune >= 0xFF00 && rune <= 0xFFEF);
}

/// Computes the deterministic SHA-256 blob identifier `dcp_<12hex>` for [content].
String computeDcpBlobId(String content) {
  final String digest =
      hash_crypto.sha256.convert(utf8.encode(content)).toString();
  return 'dcp_${digest.substring(0, 12)}';
}

/// A conversation message processed by [DcpContextCompactor].
class DcpMessage {
  const DcpMessage({
    required this.role,
    required this.content,
    this.toolCallId,
    this.toolName,
    this.toolCalls = const <Map<String, dynamic>>[],
    this.isError = false,
    this.turnId,
  });

  factory DcpMessage.fromWireMap(Map<String, dynamic> map) {
    final Object? rawCalls = map['tool_calls'] ?? map['toolCalls'];
    final List<Map<String, dynamic>> parsedCalls = <Map<String, dynamic>>[];
    if (rawCalls is List<dynamic>) {
      for (final dynamic item in rawCalls) {
        if (item is Map<String, dynamic>) {
          parsedCalls.add(Map<String, dynamic>.unmodifiable(item));
        } else if (item is Map) {
          parsedCalls.add(
            Map<String, dynamic>.unmodifiable(
              item.map(
                (dynamic k, dynamic v) => MapEntry<String, dynamic>('$k', v),
              ),
            ),
          );
        }
      }
    }
    return DcpMessage(
      role: (map['role'] as String?) ?? 'user',
      content: (map['content'] as String?) ?? '',
      toolCallId:
          (map['tool_call_id'] as String?) ?? (map['toolCallId'] as String?),
      toolName: (map['tool_name'] as String?) ??
          (map['toolName'] as String?) ??
          (map['name'] as String?),
      toolCalls: List<Map<String, dynamic>>.unmodifiable(parsedCalls),
      isError: map['is_error'] == true || map['isError'] == true,
      turnId: (map['turn_id'] as String?) ?? (map['turnId'] as String?),
    );
  }

  /// One of `'system'`, `'user'`, `'assistant'`, `'tool'`.
  final String role;
  final String content;
  final String? toolCallId;
  final String? toolName;
  final List<Map<String, dynamic>> toolCalls;
  final bool isError;
  final String? turnId;

  bool get isCheckpoint =>
      role == 'system' && content.trimLeft().startsWith(kDcpCheckpointHeader);

  DcpMessage copyWith({
    String? role,
    String? content,
    String? toolCallId,
    String? toolName,
    List<Map<String, dynamic>>? toolCalls,
    bool? isError,
    String? turnId,
  }) {
    return DcpMessage(
      role: role ?? this.role,
      content: content ?? this.content,
      toolCallId: toolCallId ?? this.toolCallId,
      toolName: toolName ?? this.toolName,
      toolCalls: toolCalls ?? this.toolCalls,
      isError: isError ?? this.isError,
      turnId: turnId ?? this.turnId,
    );
  }

  Map<String, dynamic> toWireMap() {
    final Map<String, dynamic> out = <String, dynamic>{
      'role': role,
      'content': content,
    };
    if (toolCallId != null && toolCallId!.isNotEmpty) {
      out['tool_call_id'] = toolCallId;
    }
    if (toolName != null && toolName!.isNotEmpty) {
      out['tool_name'] = toolName;
    }
    if (toolCalls.isNotEmpty) {
      out['tool_calls'] = toolCalls;
    }
    if (isError) {
      out['is_error'] = true;
    }
    if (turnId != null && turnId!.isNotEmpty) {
      out['turn_id'] = turnId;
    }
    return out;
  }

  /// Estimates token footprint of this message including tool call payloads.
  int estimateTokensCount({bool cjkAware = true}) {
    int total = 4; // Per-message role/framing overhead.
    total += estimateTokens(content, cjkAware: cjkAware);
    if (toolName != null && toolName!.isNotEmpty) {
      total += estimateTokens(toolName!, cjkAware: cjkAware);
    }
    if (toolCalls.isNotEmpty) {
      total += estimateTokens(jsonEncode(toolCalls), cjkAware: cjkAware);
    }
    return total;
  }
}

/// Configuration knobs for [DcpContextCompactor].
class DcpConfig {
  const DcpConfig({
    this.contextWindowTokens = 32768,
    this.thresholdRatio = 0.70,
    this.headroomTokens = 4096,
    this.maxSummaryTokens = 2048,
    this.keepTailMessages = 6,
    this.maxToolOutputChars = 1200,
    this.roundInterval = 50,
    this.dedup = true,
    this.purgeErrors = true,
    this.maxItems = 10,
    this.maxItemChars = 200,
    this.cjkAware = true,
  });

  final int contextWindowTokens;
  final double thresholdRatio;
  final int headroomTokens;
  final int maxSummaryTokens;
  final int keepTailMessages;
  final int maxToolOutputChars;
  final int roundInterval;
  final bool dedup;
  final bool purgeErrors;
  final int maxItems;
  final int maxItemChars;
  final bool cjkAware;

  /// Effective token threshold that triggers pressure-based compaction.
  int get pressureLimitTokens {
    final int byRatio = (contextWindowTokens * thresholdRatio).floor();
    final int byHeadroom = math.max(1, contextWindowTokens - headroomTokens);
    return math.max(1, math.min(byRatio, byHeadroom));
  }
}

/// Persistence seam for pruned DCP transcripts and oversized tool payloads.
abstract class MemoryBlobStore {
  void put({
    required String id,
    String? turnId,
    required String content,
  });

  String? get(String id);

  bool delete(String id);

  List<String> listIds({String? turnId, int limit = 100});
}

/// SQLite-backed [MemoryBlobStore] persisting into `PersonalDatabase.memory_blobs`.
class PersonalDbBlobStore implements MemoryBlobStore {
  PersonalDbBlobStore(this._db);

  final PersonalDatabase _db;

  @override
  void put({
    required String id,
    String? turnId,
    required String content,
  }) {
    _db.putMemoryBlob(id: id, turnId: turnId, content: content);
  }

  @override
  String? get(String id) => _db.getMemoryBlob(id);

  @override
  bool delete(String id) => _db.deleteMemoryBlob(id);

  @override
  List<String> listIds({String? turnId, int limit = 100}) =>
      _db.listMemoryBlobIds(turnId: turnId, limit: limit);
}

class _InMemoryBlobEntry {
  const _InMemoryBlobEntry({
    required this.id,
    required this.content,
    this.turnId,
  });

  final String id;
  final String content;
  final String? turnId;
}

/// Pure in-memory [MemoryBlobStore] for deterministic unit tests and ephemeral turns.
class InMemoryBlobStore implements MemoryBlobStore {
  final Map<String, _InMemoryBlobEntry> _blobs = <String, _InMemoryBlobEntry>{};
  final List<String> _order = <String>[];

  @override
  void put({
    required String id,
    String? turnId,
    required String content,
  }) {
    _blobs[id] = _InMemoryBlobEntry(id: id, content: content, turnId: turnId);
    _order.remove(id);
    _order.add(id);
  }

  @override
  String? get(String id) => _blobs[id]?.content;

  @override
  bool delete(String id) {
    _order.remove(id);
    return _blobs.remove(id) != null;
  }

  @override
  List<String> listIds({String? turnId, int limit = 100}) {
    final String? filterTurn =
        turnId != null && turnId.trim().isNotEmpty ? turnId.trim() : null;
    final List<String> result = <String>[];
    for (int i = _order.length - 1; i >= 0 && result.length < limit; i--) {
      final String id = _order[i];
      final _InMemoryBlobEntry? entry = _blobs[id];
      if (entry == null) {
        continue;
      }
      if (filterTurn != null && entry.turnId != filterTurn) {
        continue;
      }
      result.add(id);
    }
    return List<String>.unmodifiable(result);
  }
}

/// Result of a compaction or tool-output pruning pass.
class DcpCompactionResult {
  const DcpCompactionResult({
    required this.compacted,
    required this.messages,
    required this.checkpointMarkdown,
    required this.tokensBefore,
    required this.tokensAfter,
    required this.savedTokens,
    required this.prunedMessageCount,
    required this.storedBlobIds,
    required this.triggerReason,
  });

  final bool compacted;
  final List<DcpMessage> messages;
  final String checkpointMarkdown;
  final int tokensBefore;
  final int tokensAfter;
  final int savedTokens;
  final int prunedMessageCount;
  final List<String> storedBlobIds;

  /// One of `'pressure'`, `'round'`, `'manual'`, `'tool_prune'`, `'none'`.
  final String triggerReason;
}

class _StoredBlobMeta {
  const _StoredBlobMeta({
    required this.blobId,
    required this.charLength,
    required this.label,
  });

  final String blobId;
  final int charLength;
  final String label;
}

/// Deterministic, zero-LLM context compactor modeled on DSH-DCP.
class DcpContextCompactor {
  DcpContextCompactor({
    this.config = const DcpConfig(),
    MemoryBlobStore? blobStore,
  }) : blobStore = blobStore ?? InMemoryBlobStore();

  final DcpConfig config;
  final MemoryBlobStore blobStore;

  static final RegExp _urlPattern = RegExp(r'https?://[^\s<>()\[\]"\x27]+');
  static final RegExp _doiPattern =
      RegExp(r'\b10\.\d{4,9}/[-._;()/:A-Za-z0-9]+\b');
  static final RegExp _unixPathPattern = RegExp(
    r'(?<![A-Za-z0-9_:])(?:/[A-Za-z0-9._-]+){2,}(?:/[A-Za-z0-9._-]*)?',
  );
  static final RegExp _relPathPattern = RegExp(
    r'\b(?:[A-Za-z0-9_-]+/){1,}[A-Za-z0-9_.-]+\.[A-Za-z0-9]{1,8}\b',
  );
  static final RegExp _winPathPattern = RegExp(
    r'\b[A-Za-z]:\\(?:[^\\\s<>:"|?*]+\\)*[^\\\s<>:"|?*]+\b',
  );
  static final RegExp _packCourseIdPattern = RegExp(
    r'\b(?:ynau-[a-zA-Z0-9._-]+|kb_[a-zA-Z0-9._-]+|pack:[a-zA-Z0-9._-]+|[A-Z]{2,5}[-_]\d{3,5})\b',
  );
  static final RegExp _existingBlobRefPattern =
      RegExp(r'memory://(dcp_[0-9a-f]{12})');
  static final RegExp _asciiErrorPattern = RegExp(
    r'\b(?:error|exception|failed|fail|traceback|panic|timeout|kbexception|http\s+[45]\d\d)\b',
    caseSensitive: false,
  );
  static final RegExp _asciiPendingPattern = RegExp(
    r'(?:\b(?:todo|fixme|pending|next\s*step|action\s*item)\b|^\s*-\s*\[\s\])',
    caseSensitive: false,
  );

  /// Estimates total tokens across [messages].
  int estimateConversationTokens(List<DcpMessage> messages) {
    int total = 0;
    for (final DcpMessage msg in messages) {
      total += msg.estimateTokensCount(cjkAware: config.cjkAware);
    }
    return total;
  }

  /// Returns `true` when [messages] meets or exceeds the pressure budget.
  bool shouldCompactByPressure(List<DcpMessage> messages) {
    return estimateConversationTokens(messages) >= config.pressureLimitTokens;
  }

  /// Returns `true` when round-based compaction is enabled and due.
  bool shouldCompactByRound(int assistantMessagesSinceLastCompaction) {
    return config.roundInterval > 0 &&
        assistantMessagesSinceLastCompaction >= config.roundInterval;
  }

  /// Prunes oversized older `tool` outputs exceeding [DcpConfig.maxToolOutputChars].
  ///
  /// A tool output is considered "older" when at least one `assistant` or `user`
  /// message appears after it (so live pending tool results at the end of a turn
  /// remain intact for the model to read).
  ///
  /// Verbatim content is saved into [blobStore] under deterministic SHA-256 ID
  /// `dcp_<12hex>` and replaced with a compact preview + `memory://<blob_id>` handle.
  DcpCompactionResult pruneOversizedToolOutputs(
    List<DcpMessage> messages, {
    String? turnId,
  }) {
    final int tokensBefore = estimateConversationTokens(messages);
    int lastNonToolIndex = -1;
    for (int i = messages.length - 1; i >= 0; i--) {
      if (messages[i].role == 'assistant' || messages[i].role == 'user') {
        lastNonToolIndex = i;
        break;
      }
    }

    if (lastNonToolIndex <= 0) {
      return DcpCompactionResult(
        compacted: false,
        messages: List<DcpMessage>.unmodifiable(messages),
        checkpointMarkdown: '',
        tokensBefore: tokensBefore,
        tokensAfter: tokensBefore,
        savedTokens: 0,
        prunedMessageCount: 0,
        storedBlobIds: const <String>[],
        triggerReason: 'none',
      );
    }

    final List<DcpMessage> updated = List<DcpMessage>.of(messages);
    final List<String> storedBlobIds = <String>[];
    int prunedCount = 0;
    final int previewLimit =
        math.max(64, math.min(240, config.maxToolOutputChars ~/ 3));

    for (int i = 0; i < lastNonToolIndex; i++) {
      final DcpMessage msg = updated[i];
      if (msg.role != 'tool') {
        continue;
      }
      if (msg.content.length <= config.maxToolOutputChars) {
        continue;
      }
      if (msg.content.startsWith(kDcpPrunedToolPrefix)) {
        continue;
      }

      final String blobId = computeDcpBlobId(msg.content);
      blobStore.put(
        id: blobId,
        turnId: turnId ?? msg.turnId,
        content: msg.content,
      );
      if (!storedBlobIds.contains(blobId)) {
        storedBlobIds.add(blobId);
      }

      final String label = (msg.toolName != null && msg.toolName!.trim().isNotEmpty)
          ? msg.toolName!.trim()
          : 'tool';
      final String preview = _singleLineTruncate(msg.content, previewLimit);
      final String replacement =
          '$kDcpPrunedToolPrefix $label, ${msg.content.length} chars -> memory://$blobId]\n'
          'Preview: $preview';
      updated[i] = msg.copyWith(content: replacement);
      prunedCount += 1;
    }

    if (prunedCount == 0) {
      return DcpCompactionResult(
        compacted: false,
        messages: List<DcpMessage>.unmodifiable(messages),
        checkpointMarkdown: '',
        tokensBefore: tokensBefore,
        tokensAfter: tokensBefore,
        savedTokens: 0,
        prunedMessageCount: 0,
        storedBlobIds: const <String>[],
        triggerReason: 'none',
      );
    }

    final int tokensAfter = estimateConversationTokens(updated);
    final int saved = math.max(0, tokensBefore - tokensAfter);
    return DcpCompactionResult(
      compacted: true,
      messages: List<DcpMessage>.unmodifiable(updated),
      checkpointMarkdown: '',
      tokensBefore: tokensBefore,
      tokensAfter: tokensAfter,
      savedTokens: saved,
      prunedMessageCount: prunedCount,
      storedBlobIds: List<String>.unmodifiable(storedBlobIds),
      triggerReason: 'tool_prune',
    );
  }

  /// Deterministically compacts [messages] with zero LLM calls.
  ///
  /// - Preserves leading non-checkpoint `system` messages untouched.
  /// - Keeps the tail of length >= [DcpConfig.keepTailMessages] while NEVER
  ///   breaking assistant `toolCalls` <-> `tool` result pairing.
  /// - Persists pruned history & oversized pruned tool outputs into [blobStore]
  ///   with deterministic `memory://dcp_<12hex>` references.
  /// - Produces a reproducible structured markdown checkpoint capped to
  ///   [DcpConfig.maxSummaryTokens].
  DcpCompactionResult compact(
    List<DcpMessage> messages, {
    bool force = false,
    String? turnId,
    String triggerReason = 'pressure',
  }) {
    final int tokensBefore = estimateConversationTokens(messages);
    if (!force && !shouldCompactByPressure(messages)) {
      return DcpCompactionResult(
        compacted: false,
        messages: List<DcpMessage>.unmodifiable(messages),
        checkpointMarkdown: '',
        tokensBefore: tokensBefore,
        tokensAfter: tokensBefore,
        savedTokens: 0,
        prunedMessageCount: 0,
        storedBlobIds: const <String>[],
        triggerReason: 'none',
      );
    }

    // 1. Preserve immutable leading system prompts (prior DCP checkpoints roll into body).
    int leadingSystemEnd = 0;
    while (leadingSystemEnd < messages.length &&
        messages[leadingSystemEnd].role == 'system' &&
        !messages[leadingSystemEnd].isCheckpoint) {
      leadingSystemEnd += 1;
    }

    final List<DcpMessage> leadingSystem =
        messages.sublist(0, leadingSystemEnd);
    final List<DcpMessage> body = messages.sublist(leadingSystemEnd);

    // 2. Compute safe tail split that never breaks tool-call/tool-result pairing.
    final int splitIdx = _computeSafeSplitIndex(body);
    if (splitIdx <= 0) {
      return DcpCompactionResult(
        compacted: false,
        messages: List<DcpMessage>.unmodifiable(messages),
        checkpointMarkdown: '',
        tokensBefore: tokensBefore,
        tokensAfter: tokensBefore,
        savedTokens: 0,
        prunedMessageCount: 0,
        storedBlobIds: const <String>[],
        triggerReason: 'none',
      );
    }

    final List<DcpMessage> pruned = body.sublist(0, splitIdx);
    final List<DcpMessage> tail = body.sublist(splitIdx);

    // 3. Persist pruned transcript & oversized tool payloads into blob store.
    final List<_StoredBlobMeta> blobMetas = <_StoredBlobMeta>[];
    final List<String> storedBlobIds = <String>[];

    final String transcriptJson = jsonEncode(
      pruned.map((DcpMessage m) => m.toWireMap()).toList(growable: false),
    );
    final String transcriptBlobId = computeDcpBlobId(transcriptJson);
    blobStore.put(
      id: transcriptBlobId,
      turnId: turnId,
      content: transcriptJson,
    );
    storedBlobIds.add(transcriptBlobId);
    blobMetas.add(
      _StoredBlobMeta(
        blobId: transcriptBlobId,
        charLength: transcriptJson.length,
        label: 'pruned history (${pruned.length} messages)',
      ),
    );

    for (final DcpMessage msg in pruned) {
      if (msg.role == 'tool' &&
          msg.content.length > config.maxToolOutputChars &&
          !msg.content.startsWith(kDcpPrunedToolPrefix)) {
        final String blobId = computeDcpBlobId(msg.content);
        blobStore.put(
          id: blobId,
          turnId: turnId ?? msg.turnId,
          content: msg.content,
        );
        if (!storedBlobIds.contains(blobId)) {
          storedBlobIds.add(blobId);
          final String toolLabel =
              (msg.toolName != null && msg.toolName!.trim().isNotEmpty)
                  ? msg.toolName!.trim()
                  : 'tool';
          blobMetas.add(
            _StoredBlobMeta(
              blobId: blobId,
              charLength: msg.content.length,
              label: 'tool: $toolLabel',
            ),
          );
        }
      }
      // Carry forward existing memory://dcp_ references from prior pruned tools/checkpoints.
      for (final RegExpMatch match
          in _existingBlobRefPattern.allMatches(msg.content)) {
        final String refId = match.group(1)!;
        if (!storedBlobIds.contains(refId)) {
          final String? existing = blobStore.get(refId);
          if (existing != null) {
            storedBlobIds.add(refId);
            blobMetas.add(
              _StoredBlobMeta(
                blobId: refId,
                charLength: existing.length,
                label: 'carried blob',
              ),
            );
          }
        }
      }
    }

    // 4. Deterministically extract structured technical checkpoint markdown.
    final int estimatedPrunedTokens = estimateConversationTokens(pruned);
    final String rawCheckpoint = _buildCheckpointMarkdown(
      pruned: pruned,
      blobMetas: blobMetas,
      estimatedPrunedTokens: estimatedPrunedTokens,
      triggerReason: triggerReason,
    );
    final String checkpointMarkdown = _fitSummaryBudget(rawCheckpoint);

    // 5. Assemble compacted message list.
    final List<DcpMessage> compactedMessages = <DcpMessage>[
      ...leadingSystem,
      DcpMessage(
        role: 'system',
        content: checkpointMarkdown,
        turnId: turnId,
      ),
      ...tail,
    ];

    final int tokensAfter = estimateConversationTokens(compactedMessages);
    final int savedTokens = math.max(0, tokensBefore - tokensAfter);

    return DcpCompactionResult(
      compacted: true,
      messages: List<DcpMessage>.unmodifiable(compactedMessages),
      checkpointMarkdown: checkpointMarkdown,
      tokensBefore: tokensBefore,
      tokensAfter: tokensAfter,
      savedTokens: savedTokens,
      prunedMessageCount: pruned.length,
      storedBlobIds: List<String>.unmodifiable(storedBlobIds),
      triggerReason: triggerReason,
    );
  }

  /// Computes the largest safe split index `<= body.length - keepTailMessages`
  /// such that the tail never starts with an orphaned `tool` message and no
  /// `tool` message in the tail references a `toolCallId` declared in the pruned prefix.
  int _computeSafeSplitIndex(List<DcpMessage> body) {
    final int keep = math.max(1, config.keepTailMessages);
    int splitIdx = body.length - keep;
    if (splitIdx <= 0) {
      return 0;
    }

    // Walk backward if the tail begins with a tool result so its preceding
    // assistant message with toolCalls is included in the tail.
    bool moved;
    do {
      moved = false;
      while (splitIdx > 0 && body[splitIdx].role == 'tool') {
        splitIdx -= 1;
        moved = true;
      }

      if (splitIdx > 0) {
        final Set<String> tailToolResultIds = <String>{};
        final Set<String> tailDeclaredCallIds = <String>{};
        for (int i = splitIdx; i < body.length; i++) {
          final DcpMessage m = body[i];
          if (m.role == 'tool' &&
              m.toolCallId != null &&
              m.toolCallId!.isNotEmpty) {
            tailToolResultIds.add(m.toolCallId!);
          }
          for (final Map<String, dynamic> call in m.toolCalls) {
            final String? id = call['id'] as String?;
            if (id != null && id.isNotEmpty) {
              tailDeclaredCallIds.add(id);
            }
          }
        }
        final Set<String> missingIds =
            tailToolResultIds.difference(tailDeclaredCallIds);
        if (missingIds.isNotEmpty) {
          // Find the earliest assistant message in pruned declaring any missing ID.
          int earliestDeclIdx = splitIdx;
          for (int i = splitIdx - 1; i >= 0; i--) {
            final DcpMessage m = body[i];
            for (final Map<String, dynamic> call in m.toolCalls) {
              final String? id = call['id'] as String?;
              if (id != null && missingIds.contains(id)) {
                earliestDeclIdx = i;
              }
            }
          }
          if (earliestDeclIdx < splitIdx) {
            splitIdx = earliestDeclIdx;
            moved = true;
          }
        }
      }
    } while (moved && splitIdx > 0);

    return splitIdx;
  }

  String _buildCheckpointMarkdown({
    required List<DcpMessage> pruned,
    required List<_StoredBlobMeta> blobMetas,
    required int estimatedPrunedTokens,
    required String triggerReason,
  }) {
    final List<String> requests = _extractPrimaryRequests(pruned);
    final List<String> refs = _extractKeyReferences(pruned);
    final List<String> toolLines = _extractToolActivity(pruned);
    final List<String> errorLines = _extractErrors(pruned);
    final List<String> pendingLines = _extractPendingItems(pruned);

    final StringBuffer sb = StringBuffer()
      ..writeln(kDcpCheckpointHeader)
      ..writeln();

    sb.writeln('## Primary Request and Intent');
    if (requests.isEmpty) {
      sb.writeln('- (none)');
    } else {
      for (final String item in requests) {
        sb.writeln('- $item');
      }
    }
    sb.writeln();

    sb.writeln('## Key References & Identifiers');
    if (refs.isEmpty) {
      sb.writeln('- (none)');
    } else {
      for (final String ref in refs) {
        sb.writeln('- $ref');
      }
    }
    sb.writeln();

    sb.writeln('## Tool Activity');
    if (toolLines.isEmpty) {
      sb.writeln('- (none)');
    } else {
      for (final String line in toolLines) {
        sb.writeln('- $line');
      }
    }
    sb.writeln();

    sb.writeln('## Errors and Fixes');
    if (errorLines.isEmpty) {
      sb.writeln('- (none)');
    } else {
      for (final String line in errorLines) {
        sb.writeln('- $line');
      }
    }
    sb.writeln();

    sb.writeln('## Pending Items');
    if (pendingLines.isEmpty) {
      sb.writeln('- (none)');
    } else {
      for (final String line in pendingLines) {
        sb.writeln('- $line');
      }
    }
    sb.writeln();

    sb.writeln('## Restorable Blobs');
    if (blobMetas.isEmpty) {
      sb.writeln('- (none)');
    } else {
      for (final _StoredBlobMeta meta in blobMetas.take(config.maxItems)) {
        sb.writeln(
          '- memory://${meta.blobId} (${meta.charLength} chars) - ${meta.label}',
        );
      }
    }
    sb.writeln();

    sb.writeln('## Critical Context');
    sb.writeln(
      '- dsh-dcp deterministic compaction: pruned ${pruned.length} messages '
      '(~$estimatedPrunedTokens pruned tokens, 0 LLM calls, trigger: $triggerReason)',
    );
    if (blobMetas.isNotEmpty) {
      sb.writeln(
        '- Persisted ${blobMetas.length} restorable blob(s); use memory://<blob_id> to inspect verbatim content.',
      );
    }

    return sb.toString().trimRight();
  }

  List<String> _extractPrimaryRequests(List<DcpMessage> pruned) {
    final List<String> allUserGoals = <String>[];
    final Set<String> seen = <String>{};
    for (final DcpMessage msg in pruned) {
      if (msg.role != 'user') {
        continue;
      }
      final String cleaned = _singleLineTruncate(msg.content, config.maxItemChars);
      if (cleaned.isEmpty || !seen.add(cleaned)) {
        continue;
      }
      allUserGoals.add(cleaned);
    }
    if (allUserGoals.length <= config.maxItems) {
      return allUserGoals;
    }
    // Always preserve earliest user goal + most recent goals within maxItems.
    final int recentCount = math.max(1, config.maxItems - 1);
    return <String>[
      allUserGoals.first,
      ...allUserGoals.sublist(allUserGoals.length - recentCount),
    ];
  }

  List<String> _extractKeyReferences(List<DcpMessage> pruned) {
    final List<String> refs = <String>[];
    final Set<String> seen = <String>{};

    void addRef(String raw) {
      if (refs.length >= config.maxItems) {
        return;
      }
      final String trimmed = raw
          .trim()
          .replaceAll(RegExp(r'''[.,;:'")\]}>]+$'''), '');
      if (trimmed.isEmpty) {
        return;
      }
      final String clipped = _truncateRunes(trimmed, config.maxItemChars);
      if (seen.add(clipped)) {
        refs.add(clipped);
      }
    }

    for (final DcpMessage msg in pruned) {
      final String source = msg.toolCalls.isEmpty
          ? msg.content
          : '${msg.content}\n${jsonEncode(msg.toolCalls)}';
      for (final RegExpMatch m in _urlPattern.allMatches(source)) {
        addRef(m.group(0)!);
      }
      for (final RegExpMatch m in _doiPattern.allMatches(source)) {
        addRef(m.group(0)!);
      }
      for (final RegExpMatch m in _packCourseIdPattern.allMatches(source)) {
        addRef(m.group(0)!);
      }
      for (final RegExpMatch m in _winPathPattern.allMatches(source)) {
        addRef(m.group(0)!);
      }
      for (final RegExpMatch m in _unixPathPattern.allMatches(source)) {
        final String candidate = m.group(0)!;
        if (!candidate.startsWith('//')) {
          addRef(candidate);
        }
      }
      for (final RegExpMatch m in _relPathPattern.allMatches(source)) {
        addRef(m.group(0)!);
      }
      if (refs.length >= config.maxItems) {
        break;
      }
    }
    return refs;
  }

  List<String> _extractToolActivity(List<DcpMessage> pruned) {
    final List<String> rawEvents = <String>[];
    for (final DcpMessage msg in pruned) {
      if (msg.role == 'assistant' && msg.toolCalls.isNotEmpty) {
        for (final Map<String, dynamic> call in msg.toolCalls) {
          final Object? fn = call['function'];
          String name = (call['name'] as String?) ?? '';
          String args = '';
          if (fn is Map) {
            name = (fn['name'] as String?) ?? name;
            final Object? rawArgs = fn['arguments'];
            args = rawArgs is String ? rawArgs : jsonEncode(rawArgs ?? const <String, dynamic>{});
          } else if (call.containsKey('arguments')) {
            final Object? rawArgs = call['arguments'];
            args = rawArgs is String ? rawArgs : jsonEncode(rawArgs ?? const <String, dynamic>{});
          }
          if (name.trim().isEmpty) {
            name = 'tool';
          }
          final String compactArgs =
              _singleLineTruncate(args, math.min(80, config.maxItemChars));
          rawEvents.add(compactArgs.isEmpty ? name : '$name($compactArgs)');
        }
      } else if (msg.role == 'tool' &&
          msg.toolName != null &&
          msg.toolName!.trim().isNotEmpty) {
        final String name = msg.toolName!.trim();
        // Record tool results that were not preceded by an explicit toolCalls block.
        final bool hasPrefix = rawEvents.any(
          (String e) => e == name || e.startsWith('$name('),
        );
        if (!hasPrefix) {
          rawEvents.add(name);
        }
      }
    }

    if (rawEvents.isEmpty) {
      return const <String>[];
    }

    if (!config.dedup) {
      return rawEvents
          .take(config.maxItems)
          .map((String e) => _truncateRunes(e, config.maxItemChars))
          .toList(growable: false);
    }

    final Map<String, int> counts = <String, int>{};
    final List<String> order = <String>[];
    for (final String ev in rawEvents) {
      if (!counts.containsKey(ev)) {
        order.add(ev);
        counts[ev] = 1;
      } else {
        counts[ev] = counts[ev]! + 1;
      }
    }

    final List<String> lines = <String>[];
    for (final String key in order.take(config.maxItems)) {
      final int count = counts[key]!;
      final String suffix = count > 1
          ? ' x$count (${count - 1} duplicate${count - 1 == 1 ? '' : 's'} collapsed)'
          : ' x1';
      lines.add(_truncateRunes('$key$suffix', config.maxItemChars));
    }
    return lines;
  }

  List<String> _extractErrors(List<DcpMessage> pruned) {
    final List<String> rawErrors = <String>[];
    for (final DcpMessage msg in pruned) {
      if (msg.isError) {
        final String prefix =
            (msg.toolName != null && msg.toolName!.trim().isNotEmpty)
                ? '${msg.toolName!.trim()}: '
                : '';
        final String snippet =
            _singleLineTruncate(msg.content, config.maxItemChars);
        if (snippet.isNotEmpty) {
          rawErrors.add('$prefix$snippet');
        }
        continue;
      }
      if (msg.role == 'system') {
        continue;
      }
      for (final String line in msg.content.split('\n')) {
        final String trimmed = line.trim();
        if (trimmed.isEmpty) {
          continue;
        }
        if (_looksLikeErrorLine(trimmed)) {
          final String prefix =
              (msg.toolName != null && msg.toolName!.trim().isNotEmpty)
                  ? '${msg.toolName!.trim()}: '
                  : '';
          rawErrors.add(
            '$prefix${_singleLineTruncate(trimmed, config.maxItemChars)}',
          );
        }
      }
    }

    if (rawErrors.isEmpty) {
      return const <String>[];
    }

    if (!config.purgeErrors) {
      return rawErrors
          .take(config.maxItems)
          .map((String e) => _truncateRunes(e, config.maxItemChars))
          .toList(growable: false);
    }

    final Map<String, int> counts = <String, int>{};
    final List<String> order = <String>[];
    for (final String err in rawErrors) {
      if (!counts.containsKey(err)) {
        order.add(err);
        counts[err] = 1;
      } else {
        counts[err] = counts[err]! + 1;
      }
    }

    final List<String> collapsed = <String>[];
    for (final String key in order.take(config.maxItems)) {
      final int count = counts[key]!;
      final String formatted = count > 1 ? '[collapsed x$count] $key' : key;
      collapsed.add(_truncateRunes(formatted, config.maxItemChars));
    }
    return collapsed;
  }

  bool _looksLikeErrorLine(String line) {
    if (_asciiErrorPattern.hasMatch(line)) {
      return true;
    }
    for (final String kw in DcpS.errorKeywordsZh) {
      if (line.contains(kw)) {
        return true;
      }
    }
    return false;
  }

  List<String> _extractPendingItems(List<DcpMessage> pruned) {
    final List<String> items = <String>[];
    final Set<String> seen = <String>{};
    for (final DcpMessage msg in pruned) {
      if (msg.role == 'tool' || msg.role == 'system') {
        continue;
      }
      for (final String line in msg.content.split('\n')) {
        final String trimmed = line.trim();
        if (trimmed.isEmpty) {
          continue;
        }
        if (_looksLikePendingLine(trimmed)) {
          final String clipped =
              _singleLineTruncate(trimmed, config.maxItemChars);
          if (seen.add(clipped)) {
            items.add(clipped);
            if (items.length >= config.maxItems) {
              return items;
            }
          }
        }
      }
    }
    return items;
  }

  bool _looksLikePendingLine(String line) {
    if (_asciiPendingPattern.hasMatch(line)) {
      return true;
    }
    for (final String kw in DcpS.pendingKeywordsZh) {
      if (line.contains(kw)) {
        return true;
      }
    }
    return false;
  }

  String _fitSummaryBudget(String markdown) {
    if (estimateTokens(markdown, cjkAware: config.cjkAware) <=
        config.maxSummaryTokens) {
      return markdown;
    }

    const String suffix = '\n... [truncated to maxSummaryTokens]';
    final List<String> lines = markdown.split('\n');
    final StringBuffer kept = StringBuffer();
    for (final String line in lines) {
      final String candidate = kept.isEmpty
          ? line
          : '${kept.toString()}\n$line';
      if (estimateTokens('$candidate$suffix', cjkAware: config.cjkAware) >
          config.maxSummaryTokens) {
        break;
      }
      if (kept.isNotEmpty) {
        kept.write('\n');
      }
      kept.write(line);
    }

    if (kept.isNotEmpty) {
      return '${kept.toString()}$suffix';
    }

    // Extreme tiny budget fallback: rune-level binary truncation.
    final List<int> runes = markdown.runes.toList(growable: false);
    int low = 0;
    int high = runes.length;
    while (low < high) {
      final int mid = (low + high + 1) >> 1;
      final String slice = String.fromCharCodes(runes.sublist(0, mid));
      if (estimateTokens(slice, cjkAware: config.cjkAware) <=
          config.maxSummaryTokens) {
        low = mid;
      } else {
        high = mid - 1;
      }
    }
    return String.fromCharCodes(runes.sublist(0, low));
  }

  static String _singleLineTruncate(String input, int maxChars) {
    final String compact = input.replaceAll(RegExp(r'\s+'), ' ').trim();
    return _truncateRunes(compact, maxChars);
  }

  static String _truncateRunes(String text, int maxChars) {
    if (maxChars <= 0) {
      return '';
    }
    final List<int> runes = text.runes.toList(growable: false);
    if (runes.length <= maxChars) {
      return text;
    }
    if (maxChars <= 3) {
      return String.fromCharCodes(runes.sublist(0, maxChars));
    }
    return '${String.fromCharCodes(runes.sublist(0, maxChars - 3))}...';
  }
}

/// Structured output returned by [MemoryRestoreHandler.restore].
class MemoryRestoreResult {
  const MemoryRestoreResult({
    required this.found,
    required this.blobId,
    required this.content,
    required this.totalChars,
    required this.truncated,
    this.nextOffset,
  });

  final bool found;
  final String blobId;
  final String content;
  final int totalChars;
  final bool truncated;
  final int? nextOffset;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'found': found,
        'blob_id': blobId,
        'content': content,
        'total_chars': totalChars,
        'truncated': truncated,
        'next_offset': nextOffset,
      };
}

/// Handles on-demand restoration of pruned DCP blobs via `memory://<blob_id>`
/// or bare `<blob_id>` with paginated slicing.
class MemoryRestoreHandler {
  const MemoryRestoreHandler(this.blobStore);

  final MemoryBlobStore blobStore;

  static const String _schemePrefix = 'memory://';

  /// Strips an optional `memory://` scheme prefix and trims whitespace.
  static String normalizeBlobId(String reference) {
    final String trimmed = reference.trim();
    if (trimmed.toLowerCase().startsWith(_schemePrefix)) {
      return trimmed.substring(_schemePrefix.length).trim();
    }
    return trimmed;
  }

  /// Restores verbatim blob content starting at [offset] up to [maxChars].
  MemoryRestoreResult restore(
    String reference, {
    int offset = 0,
    int maxChars = 4000,
  }) {
    final String blobId = normalizeBlobId(reference);
    if (blobId.isEmpty) {
      return const MemoryRestoreResult(
        found: false,
        blobId: '',
        content: '',
        totalChars: 0,
        truncated: false,
      );
    }

    final String? content = blobStore.get(blobId);
    if (content == null) {
      return MemoryRestoreResult(
        found: false,
        blobId: blobId,
        content: '',
        totalChars: 0,
        truncated: false,
      );
    }

    final int totalChars = content.length;
    final int safeOffset = offset.clamp(0, totalChars);
    final int safeMax = maxChars <= 0 ? 4000 : maxChars;
    final int end = math.min(totalChars, safeOffset + safeMax);
    final bool truncated = end < totalChars;

    return MemoryRestoreResult(
      found: true,
      blobId: blobId,
      content: content.substring(safeOffset, end),
      totalChars: totalChars,
      truncated: truncated,
      nextOffset: truncated ? end : null,
    );
  }
}
