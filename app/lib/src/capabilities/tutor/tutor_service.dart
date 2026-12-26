// DeepTutor-inspired step-by-step Socratic tutor, structured quiz generator &
// grader, mistake book, topic mastery engine, and L3 learner profile writer.

import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../core/db/personal_database.dart';
import '../../l10n/learning_strings.dart';
import '../reading/reading_service.dart';

/// A single stage in a 4-step Socratic guided solving session.
@immutable
class GuidedStep {
  const GuidedStep({
    required this.stageIndex,
    required this.title,
    required this.prompt,
    required this.hint,
    required this.revealed,
  });

  final int stageIndex;
  final String title;
  final String prompt;
  final String hint;
  final bool revealed;

  GuidedStep copyWith({bool? revealed}) {
    return GuidedStep(
      stageIndex: stageIndex,
      title: title,
      prompt: prompt,
      hint: hint,
      revealed: revealed ?? this.revealed,
    );
  }
}

/// Progressive 4-stage Socratic guided solving session.
@immutable
class GuidedSession {
  const GuidedSession({
    required this.id,
    required this.topic,
    required this.question,
    required this.steps,
    required this.revealedCount,
    required this.createdAt,
  });

  final String id;
  final String topic;
  final String question;
  final List<GuidedStep> steps;
  final int revealedCount;
  final String createdAt;

  bool get isComplete => revealedCount >= steps.length;

  GuidedStep? get currentStep =>
      revealedCount > 0 && revealedCount <= steps.length
          ? steps[revealedCount - 1]
          : null;

  List<GuidedStep> get visibleSteps =>
      steps.where((GuidedStep s) => s.revealed).toList(growable: false);

  /// Purely advances the session by revealing the next locked stage.
  GuidedSession revealNextStep() {
    if (revealedCount >= steps.length) {
      return this;
    }
    final int nextCount = revealedCount + 1;
    final List<GuidedStep> updatedSteps = <GuidedStep>[
      for (int i = 0; i < steps.length; i++)
        i < nextCount ? steps[i].copyWith(revealed: true) : steps[i],
    ];
    return GuidedSession(
      id: id,
      topic: topic,
      question: question,
      steps: List<GuidedStep>.unmodifiable(updatedSteps),
      revealedCount: nextCount,
      createdAt: createdAt,
    );
  }
}

/// Multiple-choice quiz question model.
@immutable
class QuizQuestion {
  const QuizQuestion({
    required this.id,
    required this.topic,
    required this.prompt,
    required this.options,
    required this.correctIndex,
    required this.explanation,
    this.difficulty = 2,
  });

  final String id;
  final String topic;
  final String prompt;
  final List<String> options;
  final int correctIndex;
  final String explanation;
  final int difficulty;

  String get correctOption =>
      correctIndex >= 0 && correctIndex < options.length
          ? options[correctIndex]
          : '';

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'topic': topic,
        'prompt': prompt,
        'options': options,
        'correctIndex': correctIndex,
        'explanation': explanation,
        'difficulty': difficulty,
      };
}

/// Result returned after grading a submitted quiz answer.
@immutable
class QuizSubmissionResult {
  const QuizSubmissionResult({
    required this.correct,
    required this.score,
    required this.masteryDelta,
    required this.newMastery,
    required this.explanation,
    this.mistakeId,
  });

  final bool correct;
  final double score;
  final double masteryDelta;
  final double newMastery;
  final String explanation;
  final int? mistakeId;
}

/// Persisted mistake record tracked in `memory_items` (`kind: 'mistake'`).
@immutable
class MistakeRecord {
  const MistakeRecord({
    required this.id,
    required this.topic,
    required this.questionPrompt,
    required this.selectedAnswer,
    required this.correctAnswer,
    required this.explanation,
    required this.confidence,
    required this.wrongCount,
    required this.reviewCount,
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final String topic;
  final String questionPrompt;
  final String selectedAnswer;
  final String correctAnswer;
  final String explanation;
  final double confidence;
  final int wrongCount;
  final int reviewCount;
  final String createdAt;
  final String updatedAt;
}

/// Persisted topic mastery summary in `memory_items` (`kind: 'mastery'`).
@immutable
class TopicMastery {
  const TopicMastery({
    required this.id,
    required this.topic,
    required this.mastery,
    required this.attempts,
    required this.correctCount,
    required this.wrongCount,
    required this.updatedAt,
  });

  final int id;
  final String topic;
  final double mastery;
  final int attempts;
  final int correctCount;
  final int wrongCount;
  final String updatedAt;
}

/// Unified spaced-review queue entry combining mistakes and weak topics.
@immutable
class ReviewQueueItem {
  const ReviewQueueItem({
    required this.kind,
    required this.itemId,
    required this.topic,
    required this.title,
    required this.detail,
    required this.confidence,
    required this.updatedAt,
    this.mistake,
  });

  /// `'mistake'` or `'mastery'`.
  final String kind;
  final int itemId;
  final String topic;
  final String title;
  final String detail;
  final double confidence;
  final String updatedAt;
  final MistakeRecord? mistake;

  bool get isMistake => kind == TutorService.mistakeKind;
}

/// Local-first DeepTutor-inspired tutor, quiz, mistake book, and mastery engine.
class TutorService {
  TutorService(this.db);

  static const String mistakeKind = 'mistake';
  static const String masteryKind = 'mastery';
  static const String profileMasterySummaryKey = 'mastery_summary';
  static const String profileWeakTopicsKey = 'weak_topics';

  static const double _initialMasteryPrior = 0.50;
  static const double _correctMasteryStep = 0.15;
  static const double _wrongMasteryPenalty = 0.18;
  static const double _reviewMasteredBoost = 0.10;
  static const double _initialMistakeConfidence = 0.30;
  static const double _weakTopicThreshold = 0.65;

  final PersonalDatabase db;

  // ---------------------------------------------------------------------------
  // 1. Guided Step-by-Step Socratic Solver
  // ---------------------------------------------------------------------------

  /// Creates a deterministic 4-stage Socratic guided plan and records an L1
  /// `tutor_session` event via `db.appendMemoryEvent`.
  GuidedSession createGuidedSession({
    required String topic,
    required String question,
    List<String>? customHints,
    DateTime? now,
  }) {
    final String cleanTopic = topic.trim();
    final String cleanQuestion = question.trim();
    if (cleanTopic.isEmpty) {
      throw ArgumentError.value(topic, 'topic', 'topic must not be empty');
    }
    if (cleanQuestion.isEmpty) {
      throw ArgumentError.value(
        question,
        'question',
        'question must not be empty',
      );
    }

    final DateTime ts = (now ?? DateTime.now()).toUtc();
    final String iso = ts.toIso8601String();
    final String sessionId =
        'gs_${_shortHash('$cleanTopic|$cleanQuestion|$iso')}';

    String hintFor(int idx, String fallback) {
      if (customHints != null &&
          idx < customHints.length &&
          customHints[idx].trim().isNotEmpty) {
        return customHints[idx].trim();
      }
      return fallback;
    }

    final String clippedQuestion = cleanQuestion.length > 64
        ? '${cleanQuestion.substring(0, 64)}...'
        : cleanQuestion;

    final List<GuidedStep> steps = List<GuidedStep>.unmodifiable(<GuidedStep>[
      GuidedStep(
        stageIndex: 1,
        title: TutorS.stage1Title,
        prompt: TutorS.stage1Prompt(cleanTopic),
        hint: hintFor(0, TutorS.stage1Hint(clippedQuestion)),
        revealed: true,
      ),
      GuidedStep(
        stageIndex: 2,
        title: TutorS.stage2Title,
        prompt: TutorS.stage2Prompt(cleanTopic),
        hint: hintFor(1, TutorS.stage2Hint(cleanTopic)),
        revealed: false,
      ),
      GuidedStep(
        stageIndex: 3,
        title: TutorS.stage3Title,
        prompt: TutorS.stage3Prompt(),
        hint: hintFor(2, TutorS.stage3Hint()),
        revealed: false,
      ),
      GuidedStep(
        stageIndex: 4,
        title: TutorS.stage4Title,
        prompt: TutorS.stage4Prompt(cleanTopic),
        hint: hintFor(3, TutorS.stage4Hint(cleanTopic)),
        revealed: false,
      ),
    ]);

    db.appendMemoryEvent(
      kind: 'tutor_session',
      payload: <String, dynamic>{
        'session_id': sessionId,
        'topic': cleanTopic,
        'question': cleanQuestion,
        'total_stages': steps.length,
        'revealed_count': 1,
      },
      now: ts,
    );

    return GuidedSession(
      id: sessionId,
      topic: cleanTopic,
      question: cleanQuestion,
      steps: steps,
      revealedCount: 1,
      createdAt: iso,
    );
  }

  /// Advances a guided session to reveal the next stage and records an L1
  /// `tutor_step_revealed` event when progression occurs.
  GuidedSession revealNextStep(GuidedSession session, {DateTime? now}) {
    final GuidedSession next = session.revealNextStep();
    if (next.revealedCount > session.revealedCount) {
      db.appendMemoryEvent(
        kind: 'tutor_step_revealed',
        payload: <String, dynamic>{
          'session_id': next.id,
          'topic': next.topic,
          'revealed_count': next.revealedCount,
        },
        now: now,
      );
    }
    return next;
  }

  /// Builds a Socratic follow-up prompt for optional AI chat handoff.
  String buildGuidedAiPrompt(GuidedSession session) {
    return TutorS.guidedAiPrompt(
      session.topic,
      session.question,
      session.revealedCount,
    );
  }

  // ---------------------------------------------------------------------------
  // 2. Quiz Generation & Structured JSON Parsing
  // ---------------------------------------------------------------------------

  /// Returns a built-in zero-network practice quiz for quick offline testing
  /// and onboarding.
  List<QuizQuestion> buildSamplePracticeQuiz() {
    return const <QuizQuestion>[
      QuizQuestion(
        id: 'sample_spaced_repetition',
        topic: TutorS.sampleTopic,
        prompt: TutorS.sampleQ1Prompt,
        options: TutorS.sampleQ1Options,
        correctIndex: 0,
        explanation: TutorS.sampleQ1Explanation,
        difficulty: 1,
      ),
      QuizQuestion(
        id: 'sample_socratic_guided',
        topic: TutorS.sampleTopic,
        prompt: TutorS.sampleQ2Prompt,
        options: TutorS.sampleQ2Options,
        correctIndex: 1,
        explanation: TutorS.sampleQ2Explanation,
        difficulty: 2,
      ),
    ];
  }

  /// Deterministically synthesizes multiple-choice practice questions grounded
  /// in parsed [ReadingSection]s.
  List<QuizQuestion> generatePracticeFromReading(
    String topic,
    List<ReadingSection> sections, {
    int count = 4,
  }) {
    if (count <= 0 || sections.isEmpty) {
      return const <QuizQuestion>[];
    }
    final String effectiveTopic =
        topic.trim().isEmpty ? TutorS.defaultTopic : topic.trim();

    // Collect candidate statements from all sections for cross-section distractors.
    final List<_SectionFact> facts = <_SectionFact>[];
    for (final ReadingSection section in sections) {
      final List<String> sentences = _extractMeaningfulStatements(section.content);
      final String primaryFact = sentences.isNotEmpty
          ? sentences.first
          : (section.content.trim().isNotEmpty
              ? _clipText(section.content.trim(), 96)
              : section.heading);
      final String term =
          section.keyTerms.isNotEmpty ? section.keyTerms.first : '';
      facts.add(
        _SectionFact(
          section: section,
          term: term,
          fact: primaryFact,
        ),
      );
      // Add extra term-level facts if we need more items than sections.
      for (int i = 1; i < section.keyTerms.length && i < sentences.length; i++) {
        facts.add(
          _SectionFact(
            section: section,
            term: section.keyTerms[i],
            fact: sentences[i],
          ),
        );
      }
    }

    if (facts.isEmpty) {
      return const <QuizQuestion>[];
    }

    final List<String> allPoolStatements = facts
        .map((_SectionFact f) => f.fact)
        .toSet()
        .toList(growable: false);

    final List<QuizQuestion> generated = <QuizQuestion>[];
    final int targetCount = math.min(count, facts.length);

    for (int i = 0; i < targetCount; i++) {
      final _SectionFact item = facts[i];
      final String correctText = item.fact;
      final List<String> distractors = <String>[];

      for (final String candidate in allPoolStatements) {
        if (candidate != correctText && distractors.length < 3) {
          distractors.add(candidate);
        }
      }

      final List<String> fallbacks = <String>[
        TutorS.generatedFallbackOptionA(effectiveTopic),
        TutorS.generatedFallbackOptionB(effectiveTopic),
        TutorS.generatedFallbackOptionC(effectiveTopic),
      ];
      for (final String fb in fallbacks) {
        if (distractors.length >= 3) {
          break;
        }
        if (fb != correctText && !distractors.contains(fb)) {
          distractors.add(fb);
        }
      }

      final List<String> rawOptions = <String>[correctText, ...distractors];
      // Deterministic rotation so correctIndex distributes across 0..3.
      final int shift =
          _deterministicInt('$effectiveTopic|${item.section.heading}|$i') %
              rawOptions.length;
      final List<String> options = List<String>.generate(
        rawOptions.length,
        (int idx) => rawOptions[(idx + rawOptions.length - shift) % rawOptions.length],
        growable: false,
      );
      final int correctIndex = shift;

      final String prompt = item.term.isNotEmpty
          ? TutorS.generatedTermPrompt(item.section.heading, item.term)
          : TutorS.generatedSectionPrompt(item.section.heading);

      generated.add(
        QuizQuestion(
          id: 'rq_${_shortHash('$effectiveTopic|$prompt|$i')}',
          topic: effectiveTopic,
          prompt: prompt,
          options: options,
          correctIndex: correctIndex,
          explanation: TutorS.generatedExplanation(
            item.section.heading,
            correctText,
          ),
          difficulty: (i % 3) + 1,
        ),
      );
    }

    return List<QuizQuestion>.unmodifiable(generated);
  }

  /// Safely parses LLM-returned structured quiz JSON arrays or wrapper objects,
  /// stripping optional markdown code fences and rejecting malformed entries.
  List<QuizQuestion> parseStructuredQuizJson(
    String rawJson, {
    String fallbackTopic = '',
  }) =>
      decodeStructuredQuizJson(rawJson, fallbackTopic: fallbackTopic);

  /// Static entry point for decoding structured quiz JSON without a DB instance.
  static List<QuizQuestion> decodeStructuredQuizJson(
    String rawJson, {
    String fallbackTopic = '',
  }) {
    String cleaned = rawJson.trim();
    if (cleaned.isEmpty) {
      return const <QuizQuestion>[];
    }

    // Strip optional ```json ... ``` wrapper fences.
    final RegExp fenceRe = RegExp(
      r'^```(?:json)?\s*([\s\S]*?)\s*```$',
      caseSensitive: false,
    );
    final RegExpMatch? fenceMatch = fenceRe.firstMatch(cleaned);
    if (fenceMatch != null) {
      cleaned = fenceMatch.group(1)!.trim();
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(cleaned);
    } on FormatException {
      return const <QuizQuestion>[];
    }

    List<dynamic>? rawList;
    if (decoded is List<dynamic>) {
      rawList = decoded;
    } else if (decoded is Map<String, dynamic>) {
      final Object? nested = decoded['questions'] ?? decoded['items'];
      if (nested is List<dynamic>) {
        rawList = nested;
      } else if (decoded.containsKey('prompt') ||
          decoded.containsKey('question')) {
        rawList = <dynamic>[decoded];
      }
    }

    if (rawList == null || rawList.isEmpty) {
      return const <QuizQuestion>[];
    }

    final String defaultTopic = fallbackTopic.trim().isEmpty
        ? TutorS.defaultTopic
        : fallbackTopic.trim();
    final List<QuizQuestion> valid = <QuizQuestion>[];

    for (int i = 0; i < rawList.length; i++) {
      final Object? item = rawList[i];
      if (item is! Map<String, dynamic>) {
        continue;
      }

      final Object? rawPrompt = item['prompt'] ?? item['question'];
      if (rawPrompt is! String || rawPrompt.trim().isEmpty) {
        continue;
      }
      final String prompt = rawPrompt.trim();

      final Object? rawOptions = item['options'];
      if (rawOptions is! List<dynamic> || rawOptions.length < 2) {
        continue;
      }
      final List<String> options = <String>[];
      bool optionsValid = true;
      for (final Object? opt in rawOptions) {
        if (opt is! String || opt.trim().isEmpty) {
          optionsValid = false;
          break;
        }
        options.add(opt.trim());
      }
      if (!optionsValid || options.length < 2) {
        continue;
      }

      final Object? rawCorrect =
          item['correctIndex'] ?? item['correct_index'];
      int? correctIndex;
      if (rawCorrect is int) {
        correctIndex = rawCorrect;
      } else if (rawCorrect is num && rawCorrect == rawCorrect.toInt()) {
        correctIndex = rawCorrect.toInt();
      }
      if (correctIndex == null ||
          correctIndex < 0 ||
          correctIndex >= options.length) {
        continue;
      }

      final Object? rawTopic = item['topic'];
      final String topic = rawTopic is String && rawTopic.trim().isNotEmpty
          ? rawTopic.trim()
          : defaultTopic;

      final Object? rawExplanation = item['explanation'];
      final String explanation =
          rawExplanation is String ? rawExplanation.trim() : '';

      final Object? rawDifficulty = item['difficulty'];
      int difficulty = 2;
      if (rawDifficulty is num) {
        difficulty = rawDifficulty.toInt().clamp(1, 5);
      }

      final Object? rawId = item['id'];
      final String id = rawId is String && rawId.trim().isNotEmpty
          ? rawId.trim()
          : 'q_${_shortHash('$topic|$prompt|$i')}';

      valid.add(
        QuizQuestion(
          id: id,
          topic: topic,
          prompt: prompt,
          options: List<String>.unmodifiable(options),
          correctIndex: correctIndex,
          explanation: explanation,
          difficulty: difficulty,
        ),
      );
    }

    return List<QuizQuestion>.unmodifiable(valid);
  }

  // ---------------------------------------------------------------------------
  // 3. Quiz Grading, Mastery Tracking, Mistake Recording & L3 Profile Refresh
  // ---------------------------------------------------------------------------

  /// Grades [selectedIndex] against [question], appends an L1 `quiz_attempt`
  /// event, updates topic mastery and mistake records in `memory_items`, and
  /// refreshes L3 `memory_profiles` (`mastery_summary` & `weak_topics`).
  QuizSubmissionResult submitQuizAnswer(
    QuizQuestion question,
    int selectedIndex, {
    DateTime? now,
  }) {
    if (selectedIndex < 0 || selectedIndex >= question.options.length) {
      throw RangeError.range(
        selectedIndex,
        0,
        question.options.length - 1,
        'selectedIndex',
      );
    }

    final DateTime ts = (now ?? DateTime.now()).toUtc();
    final bool correct = selectedIndex == question.correctIndex;
    final double score = correct ? 1.0 : 0.0;
    final String topic = question.topic.trim().isEmpty
        ? TutorS.defaultTopic
        : question.topic.trim();
    final String selectedText = question.options[selectedIndex];
    final String correctText = question.options[question.correctIndex];

    return db.transaction<QuizSubmissionResult>(() {
      // 1. L1 event log
      db.appendMemoryEvent(
        kind: 'quiz_attempt',
        payload: <String, dynamic>{
          'question_id': question.id,
          'topic': topic,
          'correct': correct,
          'score': score,
          'selected_index': selectedIndex,
          'correct_index': question.correctIndex,
          'difficulty': question.difficulty,
        },
        now: ts,
      );

      // 2. Update L2 topic mastery
      final _MasteryUpdate masteryUpdate = _updateTopicMastery(
        topic: topic,
        delta: correct ? _correctMasteryStep : -_wrongMasteryPenalty,
        isCorrect: correct,
        countAttempt: true,
        now: ts,
      );

      // 3. Update L2 mistake book
      int? mistakeId;
      final MistakeRecord? existingMistake = _findMatchingMistake(
        topic: topic,
        questionPrompt: question.prompt,
      );

      if (!correct) {
        if (existingMistake == null) {
          final String payload = jsonEncode(<String, dynamic>{
            'topic': topic,
            'question_prompt': question.prompt,
            'selected_answer': selectedText,
            'correct_answer': correctText,
            'explanation': question.explanation,
            'wrong_count': 1,
            'review_count': 0,
          });
          mistakeId = db.insertMemoryItem(
            kind: mistakeKind,
            title: '$topic · ${_clipText(question.prompt, 48)}',
            content: payload,
            tags: 'topic:${_normalizeTopicKey(topic)}',
            source: 'tutor',
            confidence: _initialMistakeConfidence,
            now: ts,
          );
        } else {
          final double lowered =
              (existingMistake.confidence - 0.05).clamp(0.10, 0.30);
          final String payload = jsonEncode(<String, dynamic>{
            'topic': topic,
            'question_prompt': question.prompt,
            'selected_answer': selectedText,
            'correct_answer': correctText,
            'explanation': question.explanation,
            'wrong_count': existingMistake.wrongCount + 1,
            'review_count': existingMistake.reviewCount,
          });
          db.updateMemoryItem(
            id: existingMistake.id,
            kind: mistakeKind,
            title: '$topic · ${_clipText(question.prompt, 48)}',
            content: payload,
            tags: 'topic:${_normalizeTopicKey(topic)}',
            confidence: lowered,
            now: ts,
          );
          mistakeId = existingMistake.id;
        }
      } else if (existingMistake != null) {
        final double boosted =
            (existingMistake.confidence + 0.35).clamp(0.0, 1.0);
        if (boosted >= 0.85) {
          db.deleteMemoryItem(existingMistake.id);
        } else {
          final String payload = jsonEncode(<String, dynamic>{
            'topic': existingMistake.topic,
            'question_prompt': existingMistake.questionPrompt,
            'selected_answer': existingMistake.selectedAnswer,
            'correct_answer': existingMistake.correctAnswer,
            'explanation': existingMistake.explanation,
            'wrong_count': existingMistake.wrongCount,
            'review_count': existingMistake.reviewCount + 1,
          });
          db.updateMemoryItem(
            id: existingMistake.id,
            kind: mistakeKind,
            title: '$topic · ${_clipText(existingMistake.questionPrompt, 48)}',
            content: payload,
            tags: 'topic:${_normalizeTopicKey(topic)}',
            confidence: boosted,
            now: ts,
          );
          mistakeId = existingMistake.id;
        }
      }

      // 4. Refresh L3 learner memory profiles
      _refreshLearnerProfiles(now: ts);

      return QuizSubmissionResult(
        correct: correct,
        score: score,
        masteryDelta: masteryUpdate.delta,
        newMastery: masteryUpdate.mastery,
        explanation: question.explanation,
        mistakeId: mistakeId,
      );
    });
  }

  // ---------------------------------------------------------------------------
  // 4. Spaced Review Queue & Mistake Book
  // ---------------------------------------------------------------------------

  /// Lists persisted mistakes ordered by lowest confidence first, then oldest
  /// updated timestamp first.
  List<MistakeRecord> listMistakes({String? topic, int limit = 50}) {
    final List<MemoryItemRecord> rows = db.listMemoryItems(
      kind: mistakeKind,
      limit: math.max(limit * 2, 100),
    );
    final String normalizedFilter =
        topic == null ? '' : _normalizeTopicKey(topic);
    final List<MistakeRecord> items = <MistakeRecord>[];
    for (final MemoryItemRecord row in rows) {
      final MistakeRecord? parsed = _rowToMistake(row);
      if (parsed == null) {
        continue;
      }
      if (normalizedFilter.isNotEmpty &&
          _normalizeTopicKey(parsed.topic) != normalizedFilter) {
        continue;
      }
      items.add(parsed);
    }
    items.sort((MistakeRecord a, MistakeRecord b) {
      final int byConf = a.confidence.compareTo(b.confidence);
      if (byConf != 0) {
        return byConf;
      }
      final int byTime = a.updatedAt.compareTo(b.updatedAt);
      if (byTime != 0) {
        return byTime;
      }
      return a.id.compareTo(b.id);
    });
    return List<MistakeRecord>.unmodifiable(items.take(limit));
  }

  /// Lists all tracked topic masteries ordered weakest first.
  List<TopicMastery> listTopicMasteries() {
    final List<MemoryItemRecord> rows = db.listMemoryItems(
      kind: masteryKind,
      limit: 200,
    );
    final List<TopicMastery> items = rows
        .map(_rowToTopicMastery)
        .whereType<TopicMastery>()
        .toList();
    items.sort((TopicMastery a, TopicMastery b) {
      final int byMastery = a.mastery.compareTo(b.mastery);
      if (byMastery != 0) {
        return byMastery;
      }
      return a.topic.compareTo(b.topic);
    });
    return List<TopicMastery>.unmodifiable(items);
  }

  /// Returns a spaced-review queue combining unresolved mistakes and low-mastery
  /// topics, ranked by lowest confidence first, then oldest updated timestamp.
  List<ReviewQueueItem> getReviewQueue({int limit = 10}) {
    if (limit <= 0) {
      return const <ReviewQueueItem>[];
    }

    final List<ReviewQueueItem> combined = <ReviewQueueItem>[];
    final Set<String> mistakeTopics = <String>{};

    for (final MistakeRecord mistake in listMistakes(limit: 200)) {
      mistakeTopics.add(_normalizeTopicKey(mistake.topic));
      combined.add(
        ReviewQueueItem(
          kind: mistakeKind,
          itemId: mistake.id,
          topic: mistake.topic,
          title: mistake.questionPrompt,
          detail: TutorS.mistakeChosenVsCorrect(
            mistake.selectedAnswer,
            mistake.correctAnswer,
          ),
          confidence: mistake.confidence,
          updatedAt: mistake.updatedAt,
          mistake: mistake,
        ),
      );
    }

    for (final TopicMastery tm in listTopicMasteries()) {
      if (tm.mastery >= _weakTopicThreshold) {
        continue;
      }
      // Include weak topics even if they have no individual mistake rows left.
      if (mistakeTopics.contains(_normalizeTopicKey(tm.topic))) {
        continue;
      }
      combined.add(
        ReviewQueueItem(
          kind: masteryKind,
          itemId: tm.id,
          topic: tm.topic,
          title: tm.topic,
          detail: TutorS.weakTopicReviewDetail(
            (tm.mastery * 100).round(),
            tm.attempts,
          ),
          confidence: tm.mastery,
          updatedAt: tm.updatedAt,
        ),
      );
    }

    combined.sort((ReviewQueueItem a, ReviewQueueItem b) {
      final int byConf = a.confidence.compareTo(b.confidence);
      if (byConf != 0) {
        return byConf;
      }
      final int byTime = a.updatedAt.compareTo(b.updatedAt);
      if (byTime != 0) {
        return byTime;
      }
      return a.itemId.compareTo(b.itemId);
    });

    return List<ReviewQueueItem>.unmodifiable(combined.take(limit));
  }

  /// Marks a mistake as reviewed: removes it and boosts topic mastery when
  /// [mastered] is `true`, or lowers/keeps low confidence and refreshes its
  /// review timestamp when [mastered] is `false`. Always appends an L1 event
  /// and refreshes L3 learner profiles.
  bool markMistakeReviewed(
    int mistakeId, {
    required bool mastered,
    DateTime? now,
  }) {
    final MemoryItemRecord? row = db.getMemoryItem(mistakeId);
    if (row == null || row.kind != mistakeKind) {
      return false;
    }
    final MistakeRecord? mistake = _rowToMistake(row);
    if (mistake == null) {
      return false;
    }

    final DateTime ts = (now ?? DateTime.now()).toUtc();
    return db.transaction<bool>(() {
      if (mastered) {
        db.deleteMemoryItem(mistakeId);
        _updateTopicMastery(
          topic: mistake.topic,
          delta: _reviewMasteredBoost,
          isCorrect: true,
          countAttempt: false,
          now: ts,
        );
      } else {
        final double nextConfidence =
            (mistake.confidence - 0.05).clamp(0.10, 0.30);
        final String payload = jsonEncode(<String, dynamic>{
          'topic': mistake.topic,
          'question_prompt': mistake.questionPrompt,
          'selected_answer': mistake.selectedAnswer,
          'correct_answer': mistake.correctAnswer,
          'explanation': mistake.explanation,
          'wrong_count': mistake.wrongCount,
          'review_count': mistake.reviewCount + 1,
        });
        db.updateMemoryItem(
          id: mistakeId,
          kind: mistakeKind,
          title: row.title,
          content: payload,
          tags: row.tags,
          confidence: nextConfidence,
          now: ts,
        );
      }

      db.appendMemoryEvent(
        kind: 'mistake_reviewed',
        payload: <String, dynamic>{
          'mistake_id': mistakeId,
          'topic': mistake.topic,
          'mastered': mastered,
        },
        now: ts,
      );

      _refreshLearnerProfiles(now: ts);
      return true;
    });
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  _MasteryUpdate _updateTopicMastery({
    required String topic,
    required double delta,
    required bool isCorrect,
    required bool countAttempt,
    required DateTime now,
  }) {
    final String normKey = _normalizeTopicKey(topic);
    TopicMastery? existing;
    for (final TopicMastery item in listTopicMasteries()) {
      if (_normalizeTopicKey(item.topic) == normKey) {
        existing = item;
        break;
      }
    }

    final double previous = existing?.mastery ?? _initialMasteryPrior;
    final double next = (previous + delta).clamp(0.0, 1.0);
    final int nextAttempts = (existing?.attempts ?? 0) + (countAttempt ? 1 : 0);
    final int nextCorrect =
        (existing?.correctCount ?? 0) + (countAttempt && isCorrect ? 1 : 0);
    final int nextWrong =
        (existing?.wrongCount ?? 0) + (countAttempt && !isCorrect ? 1 : 0);

    final String payload = jsonEncode(<String, dynamic>{
      'topic': topic,
      'attempts': nextAttempts,
      'correct_count': nextCorrect,
      'wrong_count': nextWrong,
    });

    if (existing == null) {
      db.insertMemoryItem(
        kind: masteryKind,
        title: topic,
        content: payload,
        tags: 'topic:$normKey',
        source: 'tutor',
        confidence: next,
        now: now,
      );
    } else {
      db.updateMemoryItem(
        id: existing.id,
        kind: masteryKind,
        title: topic,
        content: payload,
        tags: 'topic:$normKey',
        confidence: next,
        now: now,
      );
    }

    return _MasteryUpdate(
      mastery: next,
      delta: next - previous,
    );
  }

  MistakeRecord? _findMatchingMistake({
    required String topic,
    required String questionPrompt,
  }) {
    final String normTopic = _normalizeTopicKey(topic);
    final String normPrompt = questionPrompt.trim().toLowerCase();
    for (final MistakeRecord item in listMistakes(limit: 200)) {
      if (_normalizeTopicKey(item.topic) == normTopic &&
          item.questionPrompt.trim().toLowerCase() == normPrompt) {
        return item;
      }
    }
    return null;
  }

  void _refreshLearnerProfiles({required DateTime now}) {
    final List<TopicMastery> masteries = listTopicMasteries();
    final List<MistakeRecord> mistakes = listMistakes(limit: 200);

    final String summaryText;
    if (masteries.isEmpty) {
      summaryText = TutorS.profileNoMastery;
    } else {
      summaryText = masteries
          .map(
            (TopicMastery tm) => TutorS.profileMasteryEntry(
              tm.topic,
              (tm.mastery * 100).round(),
              tm.attempts,
            ),
          )
          .join('; ');
    }

    // Weak topics: topics below threshold or with unresolved mistakes, weakest first.
    final List<String> weakOrdered = <String>[];
    final Set<String> seenWeak = <String>{};

    for (final TopicMastery tm in masteries) {
      if (tm.mastery < _weakTopicThreshold) {
        if (seenWeak.add(_normalizeTopicKey(tm.topic))) {
          weakOrdered.add(tm.topic);
        }
      }
    }
    for (final MistakeRecord m in mistakes) {
      if (seenWeak.add(_normalizeTopicKey(m.topic))) {
        weakOrdered.add(m.topic);
      }
    }

    final String weakText = weakOrdered.isEmpty
        ? TutorS.profileNoWeakTopics
        : weakOrdered.join(', ');

    db.setMemoryProfile(profileMasterySummaryKey, summaryText, now: now);
    db.setMemoryProfile(profileWeakTopicsKey, weakText, now: now);
  }

  static MistakeRecord? _rowToMistake(MemoryItemRecord row) {
    try {
      final Object? decoded = jsonDecode(row.content);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      final String topic = (decoded['topic'] as String?)?.trim() ?? '';
      final String prompt =
          (decoded['question_prompt'] as String?)?.trim() ?? '';
      if (prompt.isEmpty) {
        return null;
      }
      return MistakeRecord(
        id: row.id,
        topic: topic.isEmpty ? TutorS.defaultTopic : topic,
        questionPrompt: prompt,
        selectedAnswer: (decoded['selected_answer'] as String?) ?? '',
        correctAnswer: (decoded['correct_answer'] as String?) ?? '',
        explanation: (decoded['explanation'] as String?) ?? '',
        confidence: row.confidence,
        wrongCount: (decoded['wrong_count'] as num?)?.toInt() ?? 1,
        reviewCount: (decoded['review_count'] as num?)?.toInt() ?? 0,
        createdAt: row.createdAt,
        updatedAt: row.updatedAt,
      );
    } on FormatException {
      return null;
    }
  }

  static TopicMastery? _rowToTopicMastery(MemoryItemRecord row) {
    String topic = row.title.trim();
    int attempts = 0;
    int correctCount = 0;
    int wrongCount = 0;

    try {
      final Object? decoded = jsonDecode(row.content);
      if (decoded is Map<String, dynamic>) {
        final Object? t = decoded['topic'];
        if (t is String && t.trim().isNotEmpty) {
          topic = t.trim();
        }
        attempts = (decoded['attempts'] as num?)?.toInt() ?? 0;
        correctCount = (decoded['correct_count'] as num?)?.toInt() ?? 0;
        wrongCount = (decoded['wrong_count'] as num?)?.toInt() ?? 0;
      }
    } on FormatException {
      // Fall back to row title.
    }

    if (topic.isEmpty) {
      return null;
    }

    return TopicMastery(
      id: row.id,
      topic: topic,
      mastery: row.confidence.clamp(0.0, 1.0),
      attempts: attempts,
      correctCount: correctCount,
      wrongCount: wrongCount,
      updatedAt: row.updatedAt,
    );
  }

  static String _normalizeTopicKey(String topic) =>
      topic.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '_');

  static String _shortHash(String input) {
    final Digest digest = sha256.convert(utf8.encode(input));
    return digest.toString().substring(0, 12);
  }

  static int _deterministicInt(String input) {
    final Digest digest = sha256.convert(utf8.encode(input));
    final List<int> bytes = digest.bytes;
    return (bytes[0] << 8) | bytes[1];
  }

  static List<String> _extractMeaningfulStatements(String content) {
    final List<String> results = <String>[];
    final List<String> rawLines = content.replaceAll('\r\n', '\n').split('\n');
    for (final String rawLine in rawLines) {
      String line = rawLine.trim();
      if (line.isEmpty || line.startsWith('```') || line.startsWith('~~~')) {
        continue;
      }
      line = line.replaceFirst(RegExp(r'^(?:[-*+]\s+|\d+[.)]\s+|>\s+)'), '');
      line = line.replaceAll('**', '').replaceAll('__', '').trim();
      if (line.length < 6) {
        continue;
      }
      final String clipped = _clipText(line, 110);
      if (!results.contains(clipped)) {
        results.add(clipped);
      }
    }
    return results;
  }

  static String _clipText(String text, int maxLen) {
    final String singleLine = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (singleLine.length <= maxLen) {
      return singleLine;
    }
    return '${singleLine.substring(0, maxLen)}...';
  }
}

class _SectionFact {
  const _SectionFact({
    required this.section,
    required this.term,
    required this.fact,
  });

  final ReadingSection section;
  final String term;
  final String fact;
}

class _MasteryUpdate {
  const _MasteryUpdate({
    required this.mastery,
    required this.delta,
  });

  final double mastery;
  final double delta;
}
