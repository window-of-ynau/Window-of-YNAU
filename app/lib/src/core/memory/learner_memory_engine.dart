// Three-Layer Learner Memory Engine (L1 events / L2 items / L3 profiles)
// backed by unified local `PersonalDatabase`.
//
// - L1 (`memory_events`): append-only activity & audit stream
// - L2 (`memory_items`): typed learner memories (fact, preference, weakness,
//   mastery, mistake, goal) synced with FTS5
// - L3 (`memory_profiles`): key-value learner profile + deterministic
//   consolidation from top L2 items
// - Prompt context builder for system prompt injection (purely local, 0 LLM)

import '../db/personal_database.dart';

/// Standard L2 learner memory item kinds.
class LearnerMemoryKinds {
  const LearnerMemoryKinds._();

  static const String fact = 'fact';
  static const String preference = 'preference';
  static const String weakness = 'weakness';
  static const String mastery = 'mastery';
  static const String mistake = 'mistake';
  static const String goal = 'goal';

  static const List<String> all = <String>[
    fact,
    preference,
    weakness,
    mastery,
    mistake,
    goal,
  ];

  static bool isValid(String kind) => all.contains(kind);
}

/// Standard L3 learner profile keys.
class LearnerProfileKeys {
  const LearnerProfileKeys._();

  // Editable learner attributes
  static const String major = 'major';
  static const String focusCourses = 'focus_courses';
  static const String studyStyle = 'study_style';
  static const String citationPreference = 'citation_preference';

  // Deterministically consolidated from L2 items
  static const String weakTopics = 'weak_topics';
  static const String masteredTopics = 'mastered_topics';
  static const String learningPreferences = 'learning_preferences';
  static const String activeGoals = 'active_goals';

  static const List<String> orderedKeys = <String>[
    major,
    focusCourses,
    studyStyle,
    citationPreference,
    weakTopics,
    masteredTopics,
    learningPreferences,
    activeGoals,
  ];
}

/// Typed representation of a single L1 `memory_events` row.
class LearnerMemoryEvent {
  const LearnerMemoryEvent({
    required this.id,
    required this.kind,
    required this.payload,
    required this.createdAt,
  });

  factory LearnerMemoryEvent.fromMap(Map<String, dynamic> map) {
    final Object? rawPayload = map['payload'];
    final Map<String, dynamic> parsedPayload = rawPayload is Map<String, dynamic>
        ? Map<String, dynamic>.unmodifiable(rawPayload)
        : const <String, dynamic>{};
    return LearnerMemoryEvent(
      id: (map['id'] as num?)?.toInt() ?? 0,
      kind: (map['kind'] as String?) ?? '',
      payload: parsedPayload,
      createdAt: (map['created_at'] as String?) ?? '',
    );
  }

  final int id;
  final String kind;
  final Map<String, dynamic> payload;
  final String createdAt;
}

/// Result returned by [LearnerMemoryEngine.consolidateProfile].
class ProfileConsolidationResult {
  const ProfileConsolidationResult({
    required this.profile,
    required this.eventId,
    required this.weaknessCount,
    required this.masteryCount,
    required this.preferenceCount,
    required this.goalCount,
  });

  final Map<String, String> profile;
  final int eventId;
  final int weaknessCount;
  final int masteryCount;
  final int preferenceCount;
  final int goalCount;

  int get totalConsolidatedItems =>
      weaknessCount + masteryCount + preferenceCount + goalCount;
}

/// Local L1 / L2 / L3 learner memory engine built on [PersonalDatabase].
class LearnerMemoryEngine {
  LearnerMemoryEngine(
    this._db, {
    DateTime Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().toUtc());

  final PersonalDatabase _db;
  final DateTime Function() _clock;

  // ---------------------------------------------------------------------------
  // L1: Append-only activity events (`memory_events`)
  // ---------------------------------------------------------------------------

  /// Appends an L1 learner activity event and returns its row id.
  int recordEvent(String kind, Map<String, dynamic> payload) {
    final String normalizedKind = kind.trim();
    if (normalizedKind.isEmpty) {
      throw ArgumentError.value(kind, 'kind', 'Event kind must not be empty');
    }
    return _db.appendMemoryEvent(
      kind: normalizedKind,
      payload: payload,
      now: _clock(),
    );
  }

  /// Lists recent L1 events, optionally filtered by [kind].
  List<LearnerMemoryEvent> listRecentEvents({
    String? kind,
    int limit = 50,
  }) {
    final List<Map<String, dynamic>> rows =
        _db.listMemoryEvents(kind: kind, limit: limit);
    return rows.map(LearnerMemoryEvent.fromMap).toList(growable: false);
  }

  // ---------------------------------------------------------------------------
  // L2: Structured learner memory items (`memory_items`)
  // ---------------------------------------------------------------------------

  /// Saves a new L2 memory item and appends an L1 audit event.
  int saveItem({
    required String kind,
    String title = '',
    required String content,
    String tags = '',
    String source = 'user',
    double confidence = 1.0,
    int? expiresAt,
  }) {
    final String normalizedKind = _normalizeKind(kind);
    final String trimmedContent = content.trim();
    if (trimmedContent.isEmpty) {
      throw ArgumentError.value(
        content,
        'content',
        'Memory item content must not be empty',
      );
    }
    final String trimmedTitle = title.trim();
    final String trimmedTags = tags.trim();
    final double clampedConfidence = confidence.clamp(0.0, 1.0);
    final DateTime now = _clock();

    final int id = _db.insertMemoryItem(
      kind: normalizedKind,
      title: trimmedTitle,
      content: trimmedContent,
      tags: trimmedTags,
      source: source.trim().isEmpty ? 'user' : source.trim(),
      confidence: clampedConfidence,
      expiresAt: expiresAt,
      now: now,
    );

    _db.appendMemoryEvent(
      kind: 'memory_item_saved',
      payload: <String, dynamic>{
        'item_id': id,
        'kind': normalizedKind,
        'title': trimmedTitle,
        'source': source,
      },
      now: now,
    );
    return id;
  }

  /// Updates an existing L2 memory item and records an L1 event when updated.
  bool updateItem({
    required int id,
    required String kind,
    required String title,
    required String content,
    String? tags,
    double? confidence,
    int? expiresAt,
    bool clearExpiresAt = false,
  }) {
    final String normalizedKind = _normalizeKind(kind);
    final String trimmedContent = content.trim();
    if (trimmedContent.isEmpty) {
      throw ArgumentError.value(
        content,
        'content',
        'Memory item content must not be empty',
      );
    }
    final DateTime now = _clock();
    final bool updated = _db.updateMemoryItem(
      id: id,
      kind: normalizedKind,
      title: title.trim(),
      content: trimmedContent,
      tags: tags?.trim(),
      confidence: confidence?.clamp(0.0, 1.0),
      expiresAt: expiresAt,
      clearExpiresAt: clearExpiresAt,
      now: now,
    );
    if (updated) {
      _db.appendMemoryEvent(
        kind: 'memory_item_updated',
        payload: <String, dynamic>{
          'item_id': id,
          'kind': normalizedKind,
          'title': title.trim(),
        },
        now: now,
      );
    }
    return updated;
  }

  /// Deletes an L2 memory item by [id] and records an L1 event when deleted.
  bool deleteItem(int id) {
    final bool deleted = _db.deleteMemoryItem(id);
    if (deleted) {
      _db.appendMemoryEvent(
        kind: 'memory_item_deleted',
        payload: <String, dynamic>{'item_id': id},
        now: _clock(),
      );
    }
    return deleted;
  }

  /// Fetches a single L2 memory item by [id].
  MemoryItemRecord? getItem(int id) => _db.getMemoryItem(id);

  /// Lists L2 memory items, optionally filtered by [kind].
  List<MemoryItemRecord> listItems({
    String? kind,
    int limit = 200,
  }) {
    final String? trimmedKind =
        kind != null && kind.trim().isNotEmpty ? kind.trim() : null;
    return _db.listMemoryItems(kind: trimmedKind, limit: limit);
  }

  /// Convenience helper recording a learner weakness into L2 + L1.
  int recordWeakness(
    String topic,
    String detail, {
    List<String> tags = const <String>[],
  }) {
    final String trimmedTopic = topic.trim();
    final String trimmedDetail = detail.trim();
    if (trimmedTopic.isEmpty) {
      throw ArgumentError.value(topic, 'topic', 'Topic must not be empty');
    }
    final String effectiveDetail =
        trimmedDetail.isEmpty ? trimmedTopic : trimmedDetail;
    final String joinedTags = _joinTags(tags);
    final DateTime now = _clock();

    final int id = _db.insertMemoryItem(
      kind: LearnerMemoryKinds.weakness,
      title: trimmedTopic,
      content: effectiveDetail,
      tags: joinedTags,
      source: 'learner_engine',
      confidence: 0.85,
      now: now,
    );

    _db.appendMemoryEvent(
      kind: 'weakness_recorded',
      payload: <String, dynamic>{
        'item_id': id,
        'topic': trimmedTopic,
        'detail': effectiveDetail,
        'tags': joinedTags,
      },
      now: now,
    );
    return id;
  }

  /// Convenience helper recording learner mastery for [topic] into L2 + L1.
  ///
  /// Accepts [score] in `0.0..1.0` (or `0..100` percentage, automatically
  /// normalized to `0.0..1.0`).
  int recordMastery(
    String topic,
    double score, {
    String detail = '',
    List<String> tags = const <String>[],
  }) {
    final String trimmedTopic = topic.trim();
    if (trimmedTopic.isEmpty) {
      throw ArgumentError.value(topic, 'topic', 'Topic must not be empty');
    }
    final double normalizedScore = _normalizeScore(score);
    final String trimmedDetail = detail.trim();
    final String effectiveDetail = trimmedDetail.isNotEmpty
        ? trimmedDetail
        : 'Mastery score: ${(normalizedScore * 100).round()}%';
    final String joinedTags = _joinTags(tags);
    final DateTime now = _clock();

    final int id = _db.insertMemoryItem(
      kind: LearnerMemoryKinds.mastery,
      title: trimmedTopic,
      content: effectiveDetail,
      tags: joinedTags,
      source: 'learner_engine',
      confidence: normalizedScore,
      now: now,
    );

    _db.appendMemoryEvent(
      kind: 'mastery_recorded',
      payload: <String, dynamic>{
        'item_id': id,
        'topic': trimmedTopic,
        'score': normalizedScore,
        'detail': effectiveDetail,
        'tags': joinedTags,
      },
      now: now,
    );
    return id;
  }

  // ---------------------------------------------------------------------------
  // L3: Learner profile (`memory_profiles`) + deterministic consolidation
  // ---------------------------------------------------------------------------

  /// Returns all persisted L3 learner profile key-value pairs.
  Map<String, String> getProfile() => _db.listMemoryProfiles();

  /// Returns a single L3 profile field, or `null` if unset.
  String? getProfileField(String key) => _db.getMemoryProfile(key.trim());

  /// Sets an L3 profile field and records an L1 `profile_updated` event.
  void setProfileField(String key, String value) {
    final String trimmedKey = key.trim();
    if (trimmedKey.isEmpty) {
      throw ArgumentError.value(key, 'key', 'Profile key must not be empty');
    }
    final String trimmedValue = value.trim();
    final DateTime now = _clock();
    _db.setMemoryProfile(trimmedKey, trimmedValue, now: now);
    _db.appendMemoryEvent(
      kind: 'profile_updated',
      payload: <String, dynamic>{
        'key': trimmedKey,
        'value_length': trimmedValue.length,
      },
      now: now,
    );
  }

  /// Deterministically summarizes top L2 `weakness`, `mastery`, `preference`,
  /// and `goal` items into L3 profile keys (`weak_topics`, `mastered_topics`,
  /// `learning_preferences`, `active_goals`) and records an L1 consolidation event.
  ProfileConsolidationResult consolidateProfile({int maxPerCategory = 5}) {
    final int cap = maxPerCategory <= 0 ? 5 : maxPerCategory;
    final int nowEpoch = _clock().millisecondsSinceEpoch ~/ 1000;

    final List<String> weakList = _topSummariesForKind(
      LearnerMemoryKinds.weakness,
      cap: cap,
      nowEpoch: nowEpoch,
    );
    final List<String> masteredList = _topSummariesForKind(
      LearnerMemoryKinds.mastery,
      cap: cap,
      nowEpoch: nowEpoch,
    );
    final List<String> prefList = _topSummariesForKind(
      LearnerMemoryKinds.preference,
      cap: cap,
      nowEpoch: nowEpoch,
    );
    final List<String> goalList = _topSummariesForKind(
      LearnerMemoryKinds.goal,
      cap: cap,
      nowEpoch: nowEpoch,
    );

    final DateTime now = _clock();
    _db.setMemoryProfile(
      LearnerProfileKeys.weakTopics,
      weakList.join('; '),
      now: now,
    );
    _db.setMemoryProfile(
      LearnerProfileKeys.masteredTopics,
      masteredList.join('; '),
      now: now,
    );
    _db.setMemoryProfile(
      LearnerProfileKeys.learningPreferences,
      prefList.join('; '),
      now: now,
    );
    _db.setMemoryProfile(
      LearnerProfileKeys.activeGoals,
      goalList.join('; '),
      now: now,
    );

    final int eventId = _db.appendMemoryEvent(
      kind: 'profile_consolidated',
      payload: <String, dynamic>{
        'weak_count': weakList.length,
        'mastered_count': masteredList.length,
        'preference_count': prefList.length,
        'goal_count': goalList.length,
      },
      now: now,
    );

    return ProfileConsolidationResult(
      profile: getProfile(),
      eventId: eventId,
      weaknessCount: weakList.length,
      masteryCount: masteredList.length,
      preferenceCount: prefList.length,
      goalCount: goalList.length,
    );
  }

  /// Builds a compact, deterministic learner context string for system prompt
  /// injection purely from L3 profile + top L2 items, capped at [maxChars].
  String buildPromptContext({int maxChars = 1200}) {
    if (maxChars <= 0) {
      return '';
    }
    final Map<String, String> profile = getProfile();
    final int nowEpoch = _clock().millisecondsSinceEpoch ~/ 1000;
    final List<MemoryItemRecord> activeItems = listItems(limit: 100)
        .where(
          (MemoryItemRecord item) =>
              item.expiresAt == null || item.expiresAt! > nowEpoch,
        )
        .toList();

    final List<MapEntry<String, String>> nonEmptyProfile =
        <MapEntry<String, String>>[];
    final Set<String> emittedKeys = <String>{};
    for (final String key in LearnerProfileKeys.orderedKeys) {
      final String? val = profile[key]?.trim();
      if (val != null && val.isNotEmpty) {
        nonEmptyProfile.add(MapEntry<String, String>(key, val));
        emittedKeys.add(key);
      }
    }
    for (final MapEntry<String, String> entry in profile.entries) {
      if (emittedKeys.contains(entry.key)) {
        continue;
      }
      final String val = entry.value.trim();
      if (val.isNotEmpty) {
        nonEmptyProfile.add(MapEntry<String, String>(entry.key, val));
      }
    }

    if (nonEmptyProfile.isEmpty && activeItems.isEmpty) {
      return '';
    }

    // Deterministic priority sort for L2 items: weakness/goal/preference/mistake/mastery/fact,
    // then confidence DESC, then updatedAt DESC, then id DESC.
    activeItems.sort((MemoryItemRecord a, MemoryItemRecord b) {
      final int pA = _kindPriority(a.kind);
      final int pB = _kindPriority(b.kind);
      if (pA != pB) {
        return pA.compareTo(pB);
      }
      final int byConf = b.confidence.compareTo(a.confidence);
      if (byConf != 0) {
        return byConf;
      }
      final int byTime = b.updatedAt.compareTo(a.updatedAt);
      if (byTime != 0) {
        return byTime;
      }
      return b.id.compareTo(a.id);
    });

    final List<String> lines = <String>[];
    if (nonEmptyProfile.isNotEmpty) {
      lines.add('[Learner Profile]');
      for (final MapEntry<String, String> entry in nonEmptyProfile) {
        lines.add('- ${entry.key}: ${entry.value}');
      }
    }
    if (activeItems.isNotEmpty) {
      if (lines.isNotEmpty) {
        lines.add('');
      }
      lines.add('[Learner Memory]');
      for (final MemoryItemRecord item in activeItems.take(12)) {
        final String label = item.title.trim().isNotEmpty
            ? '${item.title.trim()}: ${_compactLine(item.content, 120)}'
            : _compactLine(item.content, 140);
        lines.add('- (${item.kind}) $label');
      }
    }

    final String full = lines.join('\n').trim();
    if (full.length <= maxChars) {
      return full;
    }

    // Fit cleanly within maxChars at line boundary when possible.
    final StringBuffer out = StringBuffer();
    for (final String line in lines) {
      final String candidate = out.isEmpty ? line : '${out.toString()}\n$line';
      if (candidate.length > maxChars) {
        break;
      }
      if (out.isNotEmpty) {
        out.write('\n');
      }
      out.write(line);
    }
    if (out.isNotEmpty) {
      return out.toString().trimRight();
    }
    return full.substring(0, maxChars);
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  List<String> _topSummariesForKind(
    String kind, {
    required int cap,
    required int nowEpoch,
  }) {
    final List<MemoryItemRecord> items = listItems(kind: kind, limit: 100)
        .where(
          (MemoryItemRecord item) =>
              item.expiresAt == null || item.expiresAt! > nowEpoch,
        )
        .toList();

    items.sort((MemoryItemRecord a, MemoryItemRecord b) {
      final int byConf = b.confidence.compareTo(a.confidence);
      if (byConf != 0) {
        return byConf;
      }
      final int byTime = b.updatedAt.compareTo(a.updatedAt);
      if (byTime != 0) {
        return byTime;
      }
      return b.id.compareTo(a.id);
    });

    final List<String> summaries = <String>[];
    final Set<String> seen = <String>{};
    for (final MemoryItemRecord item in items) {
      final String base = item.title.trim().isNotEmpty
          ? item.title.trim()
          : _compactLine(item.content, 60);
      final String normalizedKey = base.toLowerCase();
      if (base.isEmpty || !seen.add(normalizedKey)) {
        continue;
      }
      if (kind == LearnerMemoryKinds.mastery) {
        summaries.add('$base (${(item.confidence * 100).round()}%)');
      } else {
        summaries.add(base);
      }
      if (summaries.length >= cap) {
        break;
      }
    }
    return summaries;
  }

  static String _normalizeKind(String kind) {
    final String trimmed = kind.trim().toLowerCase();
    if (!LearnerMemoryKinds.isValid(trimmed)) {
      throw ArgumentError.value(
        kind,
        'kind',
        'Unsupported learner memory kind; expected one of ${LearnerMemoryKinds.all.join(', ')}',
      );
    }
    return trimmed;
  }

  static double _normalizeScore(double score) {
    if (score.isNaN || score.isInfinite) {
      return 0.0;
    }
    if (score > 1.0 && score <= 100.0) {
      return (score / 100.0).clamp(0.0, 1.0);
    }
    return score.clamp(0.0, 1.0);
  }

  static String _joinTags(List<String> tags) {
    return tags
        .map((String t) => t.trim())
        .where((String t) => t.isNotEmpty)
        .toSet()
        .join(',');
  }

  static int _kindPriority(String kind) {
    switch (kind) {
      case LearnerMemoryKinds.weakness:
        return 0;
      case LearnerMemoryKinds.goal:
        return 1;
      case LearnerMemoryKinds.preference:
        return 2;
      case LearnerMemoryKinds.mistake:
        return 3;
      case LearnerMemoryKinds.mastery:
        return 4;
      case LearnerMemoryKinds.fact:
        return 5;
      default:
        return 6;
    }
  }

  static String _compactLine(String text, int maxChars) {
    final String single = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (single.length <= maxChars) {
      return single;
    }
    return '${single.substring(0, maxChars - 3)}...';
  }
}
