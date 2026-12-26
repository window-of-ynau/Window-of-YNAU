// DeepTutor-inspired adaptive tutor page:
// - Desktop (`isDesktop == true`): single-row WorkbenchHeader with inline
//   segmented tabs (Guided Step-by-Step Solver | Interactive Practice Quiz |
//   Mistake Book & Mastery Dashboard).
// - Mobile (`isDesktop == false`): focused lightweight view showing Review
//   Queue / Mistake Book + Quick Quiz with subtle desktop hint.

import 'package:flutter/material.dart';

import '../../l10n/learning_strings.dart';
import '../../theme/yunong_tokens.dart';
import '../../ui/markdown_view.dart';
import '../../ui/workbench_chrome.dart';
import '../reading/reading_service.dart';
import 'tutor_service.dart';

/// Adaptive Socratic tutor, quiz, and mastery UI backed by [TutorService].
class TutorPage extends StatefulWidget {
  const TutorPage({
    super.key,
    required this.service,
    this.readingService,
    required this.isDesktop,
    this.onAskAi,
    this.statusLeading,
    this.statusTrailing,
  });

  final TutorService service;
  final ReadingService? readingService;
  final bool isDesktop;
  final void Function(String prompt)? onAskAi;
  final Widget? statusLeading;
  final Widget? statusTrailing;

  @override
  State<TutorPage> createState() => _TutorPageState();
}

enum _DesktopTutorTab { guided, quiz, mistakes }

enum _MobileTutorTab { review, quickQuiz }

class _TutorPageState extends State<TutorPage> {
  static const double _contentMaxWidth = 840;

  final TextEditingController _topicController = TextEditingController();
  final TextEditingController _questionController = TextEditingController();

  _DesktopTutorTab _desktopTab = _DesktopTutorTab.guided;
  _MobileTutorTab _mobileTab = _MobileTutorTab.review;

  // Guided solver state
  GuidedSession? _guidedSession;
  String? _guidedError;

  // Quiz state
  List<ReadingDocument> _readingDocs = const <ReadingDocument>[];
  int? _selectedReadingDocId;
  List<QuizQuestion> _quizQuestions = const <QuizQuestion>[];
  int _quizIndex = 0;
  int? _selectedOption;
  QuizSubmissionResult? _lastSubmission;
  int _sessionCorrectCount = 0;
  bool _quizFinished = false;

  // Mastery & mistake state
  List<TopicMastery> _masteries = const <TopicMastery>[];
  List<MistakeRecord> _mistakes = const <MistakeRecord>[];
  List<ReviewQueueItem> _reviewQueue = const <ReviewQueueItem>[];

  @override
  void initState() {
    super.initState();
    _refreshData();
  }

  @override
  void dispose() {
    _topicController.dispose();
    _questionController.dispose();
    super.dispose();
  }

  void _refreshData() {
    final List<ReadingDocument> docs = widget.readingService == null
        ? const <ReadingDocument>[]
        : widget.readingService!.listDocuments();
    int? selectedDocId = _selectedReadingDocId;
    if (selectedDocId != null &&
        !docs.any((ReadingDocument d) => d.id == selectedDocId)) {
      selectedDocId = null;
    }
    selectedDocId ??= docs.isNotEmpty ? docs.first.id : null;

    setState(() {
      _readingDocs = docs;
      _selectedReadingDocId = selectedDocId;
      _masteries = widget.service.listTopicMasteries();
      _mistakes = widget.service.listMistakes();
      _reviewQueue = widget.service.getReviewQueue(limit: 20);
    });
  }

  void _startGuidedSession() {
    final String topic = _topicController.text.trim();
    final String question = _questionController.text.trim();
    if (topic.isEmpty || question.isEmpty) {
      setState(() => _guidedError = TutorS.validationGuidedRequired);
      return;
    }
    final GuidedSession session = widget.service.createGuidedSession(
      topic: topic,
      question: question,
    );
    setState(() {
      _guidedSession = session;
      _guidedError = null;
    });
  }

  void _revealNextGuidedStep() {
    final GuidedSession? current = _guidedSession;
    if (current == null || current.isComplete) {
      return;
    }
    final GuidedSession updated = widget.service.revealNextStep(current);
    setState(() => _guidedSession = updated);
  }

  void _startQuizFromSelectedDoc() {
    final int? docId = _selectedReadingDocId;
    if (docId == null) {
      return;
    }
    ReadingDocument? doc;
    for (final ReadingDocument item in _readingDocs) {
      if (item.id == docId) {
        doc = item;
        break;
      }
    }
    if (doc == null) {
      return;
    }
    final String topic = doc.courseTag.isNotEmpty ? doc.courseTag : doc.title;
    final List<QuizQuestion> generated = widget.service
        .generatePracticeFromReading(topic, doc.sections, count: 4);
    _loadQuiz(generated);
  }

  void _startSampleQuiz() {
    _loadQuiz(widget.service.buildSamplePracticeQuiz());
  }

  void _loadQuiz(List<QuizQuestion> questions) {
    setState(() {
      _quizQuestions = questions;
      _quizIndex = 0;
      _selectedOption = null;
      _lastSubmission = null;
      _sessionCorrectCount = 0;
      _quizFinished = false;
    });
  }

  void _submitCurrentQuizAnswer() {
    final int? choice = _selectedOption;
    if (choice == null ||
        _quizQuestions.isEmpty ||
        _quizIndex >= _quizQuestions.length) {
      return;
    }
    final QuizQuestion question = _quizQuestions[_quizIndex];
    final QuizSubmissionResult result =
        widget.service.submitQuizAnswer(question, choice);
    setState(() {
      _lastSubmission = result;
      if (result.correct) {
        _sessionCorrectCount += 1;
      }
    });
    _refreshData();
  }

  void _advanceQuiz() {
    if (_quizIndex + 1 >= _quizQuestions.length) {
      setState(() => _quizFinished = true);
    } else {
      setState(() {
        _quizIndex += 1;
        _selectedOption = null;
        _lastSubmission = null;
      });
    }
  }

  void _markReviewed(int mistakeId, {required bool mastered}) {
    widget.service.markMistakeReviewed(mistakeId, mastered: mastered);
    _refreshData();
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return Material(
      color: t.canvasGradient == null ? t.canvas : Colors.transparent,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            WorkbenchHeader(
              leading: widget.statusLeading,
              title: TutorS.pageTitle,
              center: widget.isDesktop ? _buildDesktopSegmentedTabs() : null,
              actions: <Widget>[
                IconButton(
                  key: const Key('tutor-refresh'),
                  tooltip: TutorS.refreshTooltip,
                  icon: Icon(Icons.refresh, size: 19, color: t.inkSoft),
                  constraints:
                      const BoxConstraints.tightFor(width: 38, height: 38),
                  padding: EdgeInsets.zero,
                  onPressed: _refreshData,
                ),
              ],
              trailing: widget.statusTrailing,
              showBottomBorder: widget.isDesktop,
            ),
            if (!widget.isDesktop) _buildMobileSubHeader(t),
            Expanded(
              child: widget.isDesktop
                  ? _buildDesktopContent(context, t)
                  : _buildMobileContent(context, t),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopSegmentedTabs() {
    return WorkbenchSegmentedTabs<_DesktopTutorTab>(
      selected: _desktopTab,
      onSelected: (_DesktopTutorTab next) => setState(() => _desktopTab = next),
      items: <SegmentedTabItem<_DesktopTutorTab>>[
        const SegmentedTabItem<_DesktopTutorTab>(
          value: _DesktopTutorTab.guided,
          label: TutorS.tabGuided,
          icon: Icons.route_outlined,
          itemKey: Key('tutor-tab-guided'),
        ),
        const SegmentedTabItem<_DesktopTutorTab>(
          value: _DesktopTutorTab.quiz,
          label: TutorS.tabQuiz,
          icon: Icons.quiz_outlined,
          itemKey: Key('tutor-tab-quiz'),
        ),
        SegmentedTabItem<_DesktopTutorTab>(
          value: _DesktopTutorTab.mistakes,
          label: '${TutorS.tabMistakes} (${_mistakes.length})',
          icon: Icons.insights_outlined,
          itemKey: const Key('tutor-tab-mistakes'),
        ),
      ],
    );
  }

  Widget _buildMobileSubHeader(YunongTokens t) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: t.canvas,
        border: Border(
          bottom: BorderSide(color: t.hairline, width: t.borderWidth),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            WorkbenchSegmentedTabs<_MobileTutorTab>(
              compact: true,
              selected: _mobileTab,
              onSelected: (_MobileTutorTab next) =>
                  setState(() => _mobileTab = next),
              items: <SegmentedTabItem<_MobileTutorTab>>[
                SegmentedTabItem<_MobileTutorTab>(
                  value: _MobileTutorTab.review,
                  label: '${TutorS.tabReviewQueue} (${_reviewQueue.length})',
                  icon: Icons.history_edu_outlined,
                  itemKey: const Key('tutor-mobile-tab-review'),
                ),
                const SegmentedTabItem<_MobileTutorTab>(
                  value: _MobileTutorTab.quickQuiz,
                  label: TutorS.tabQuickQuiz,
                  icon: Icons.quiz_outlined,
                  itemKey: Key('tutor-mobile-tab-quiz'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Container(
              key: const Key('tutor-mobile-hint'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: t.surfaceAlt,
                borderRadius: BorderRadius.circular(t.radiusS),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      Icons.desktop_windows_outlined,
                      size: 14,
                      color: t.inkSoft,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      TutorS.mobileDesktopHint,
                      style: TextStyle(
                        fontSize: t.metaSize + 0.5,
                        color: t.inkSoft,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopContent(BuildContext context, YunongTokens t) {
    switch (_desktopTab) {
      case _DesktopTutorTab.guided:
        return _buildGuidedSolverView(context, t);
      case _DesktopTutorTab.quiz:
        return _buildQuizView(context, t);
      case _DesktopTutorTab.mistakes:
        return _buildMistakeAndMasteryView(context, t, showMasteryBars: true);
    }
  }

  Widget _buildMobileContent(BuildContext context, YunongTokens t) {
    switch (_mobileTab) {
      case _MobileTutorTab.review:
        return _buildMistakeAndMasteryView(context, t, showMasteryBars: false);
      case _MobileTutorTab.quickQuiz:
        return _buildQuizView(context, t);
    }
  }

  // ---------------------------------------------------------------------------
  // Tab 1: Guided Step-by-Step Solver (Desktop)
  // ---------------------------------------------------------------------------

  Widget _buildGuidedSolverView(BuildContext context, YunongTokens t) {
    final GuidedSession? session = _guidedSession;
    return SingleChildScrollView(
      key: const Key('tutor-guided-view'),
      child: CenteredContentColumn(
        maxWidth: _contentMaxWidth,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SurfaceSection(
              title: TutorS.guidedSetupTitle,
              subtitle: TutorS.guidedIntro,
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  TextField(
                    key: const Key('tutor-guided-topic'),
                    controller: _topicController,
                    decoration: const InputDecoration(
                      labelText: TutorS.fieldTopic,
                      hintText: TutorS.fieldTopicHint,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('tutor-guided-question'),
                    controller: _questionController,
                    minLines: 2,
                    maxLines: 5,
                    decoration: const InputDecoration(
                      labelText: TutorS.fieldQuestion,
                      hintText: TutorS.fieldQuestionHint,
                      alignLabelWithHint: true,
                    ),
                  ),
                  if (_guidedError != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      _guidedError!,
                      style: TextStyle(
                        fontSize: t.metaSize + 1,
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: <Widget>[
                      FilledButton.icon(
                        key: const Key('tutor-guided-start'),
                        onPressed: _startGuidedSession,
                        icon: const Icon(Icons.play_arrow_outlined, size: 18),
                        label: const Text(TutorS.startGuided),
                      ),
                      if (session != null)
                        OutlinedButton(
                          onPressed: () {
                            setState(() {
                              _guidedSession = null;
                              _topicController.clear();
                              _questionController.clear();
                            });
                          },
                          child: const Text(TutorS.resetSession),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            if (session != null) ...<Widget>[
              const SizedBox(height: 18),
              SurfaceSection(
                title: TutorS.guidedStepsTitle,
                trailing: StatusPill(
                  label: TutorS.stageProgress(
                    session.revealedCount,
                    session.steps.length,
                  ),
                  tone: session.isComplete
                      ? StatusTone.accent
                      : StatusTone.neutral,
                ),
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (int i = 0; i < session.steps.length; i++) ...<Widget>[
                      if (i > 0)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          child: Divider(
                            color: t.hairline,
                            height: 1,
                            thickness: t.borderWidth,
                          ),
                        ),
                      RepaintBoundary(
                        child: _buildGuidedStepRow(
                          t,
                          session.steps[i],
                          stepNumber: i + 1,
                          isCurrent: i == session.revealedCount - 1,
                        ),
                      ),
                    ],
                    const SizedBox(height: 20),
                    Divider(
                      color: t.hairline,
                      height: 1,
                      thickness: t.borderWidth,
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        FilledButton.icon(
                          key: const Key('tutor-guided-reveal'),
                          onPressed: session.isComplete
                              ? null
                              : _revealNextGuidedStep,
                          icon: Icon(
                            session.isComplete
                                ? Icons.check_circle_outline
                                : Icons.visibility_outlined,
                            size: 18,
                          ),
                          label: Text(
                            session.isComplete
                                ? TutorS.allStepsRevealed
                                : TutorS.revealNextStep,
                          ),
                        ),
                        if (widget.onAskAi != null)
                          FilledButton.tonalIcon(
                            key: const Key('tutor-guided-ask-ai'),
                            onPressed: () => widget.onAskAi!(
                              widget.service.buildGuidedAiPrompt(session),
                            ),
                            style: FilledButton.styleFrom(
                              backgroundColor: t.accentWash,
                              foregroundColor: t.accent,
                              elevation: 0,
                            ),
                            icon: const Icon(
                              Icons.auto_awesome_outlined,
                              size: 16,
                            ),
                            label: const Text(TutorS.askAiFollowUp),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildGuidedStepRow(
    YunongTokens t,
    GuidedStep step, {
    required int stepNumber,
    required bool isCurrent,
  }) {
    final Color badgeBg = isCurrent
        ? t.accent
        : (step.revealed ? t.accentWash : t.surfaceAlt);
    final Color badgeFg = isCurrent
        ? t.onAccent
        : (step.revealed ? t.accent : t.inkFaint);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        AnimatedContainer(
          duration: t.fast,
          curve: t.ease,
          width: 28,
          height: 28,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: badgeBg,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '$stepNumber',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: badgeFg,
            ),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                step.title,
                style: TextStyle(
                  fontSize: t.bodySize + 1,
                  fontWeight: t.strongWeight,
                  height: 1.4,
                  color: step.revealed ? t.ink : t.inkFaint,
                ),
              ),
              const SizedBox(height: 6),
              if (step.revealed) ...<Widget>[
                LiteMarkdownView(
                  data: step.prompt,
                  baseStyle: TextStyle(
                    fontSize: t.bodySize,
                    height: t.bodyHeight,
                    color: t.bodyText,
                  ),
                ),
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  decoration: BoxDecoration(
                    color: t.accentWash,
                    border: Border(
                      left: BorderSide(color: t.accent, width: 3),
                    ),
                    borderRadius: BorderRadius.only(
                      topRight: Radius.circular(t.radiusS),
                      bottomRight: Radius.circular(t.radiusS),
                    ),
                  ),
                  child: LiteMarkdownView(
                    data: step.hint,
                    baseStyle: TextStyle(
                      fontSize: t.bodySize - 0.5,
                      height: t.bodyHeight,
                      color: t.ink,
                    ),
                  ),
                ),
              ] else
                Text(
                  TutorS.lockedStepPlaceholder,
                  style: TextStyle(
                    fontSize: t.bodySize - 1,
                    height: 1.5,
                    color: t.inkFaint,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 2: Interactive Practice Quiz (Desktop & Mobile Quick Quiz)
  // ---------------------------------------------------------------------------

  Widget _buildQuizView(BuildContext context, YunongTokens t) {
    return SingleChildScrollView(
      key: const Key('tutor-quiz-view'),
      child: CenteredContentColumn(
        maxWidth: _contentMaxWidth,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildQuizSourceSection(t),
            const SizedBox(height: 18),
            if (_quizQuestions.isEmpty)
              const SurfaceSection(
                child: EmptyStateView(
                  icon: Icons.quiz_outlined,
                  title: TutorS.quizEmptyTitle,
                  subtitle: TutorS.quizEmptyBody,
                ),
              )
            else if (_quizFinished)
              _buildQuizSummaryCard(t)
            else
              _buildActiveQuestionCard(context, t),
          ],
        ),
      ),
    );
  }

  Widget _buildQuizSourceSection(YunongTokens t) {
    return SurfaceSection(
      title: widget.readingService != null ? TutorS.quizSourceFromReading : null,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (widget.readingService != null) ...<Widget>[
            if (_readingDocs.isEmpty)
              Text(
                TutorS.quizNoReadingDocs,
                style: TextStyle(fontSize: t.bodySize - 1, color: t.inkSoft),
              )
            else
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  DropdownButton<int>(
                    key: const Key('tutor-quiz-doc-dropdown'),
                    value: _selectedReadingDocId,
                    hint: const Text(TutorS.quizSelectHandout),
                    underline: Divider(
                      color: t.hairline,
                      height: 1,
                      thickness: t.borderWidth,
                    ),
                    items: <DropdownMenuItem<int>>[
                      for (final ReadingDocument doc in _readingDocs)
                        DropdownMenuItem<int>(
                          value: doc.id,
                          child: Text(
                            doc.title,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (int? value) =>
                        setState(() => _selectedReadingDocId = value),
                  ),
                  FilledButton(
                    key: const Key('tutor-quiz-generate-doc'),
                    onPressed: _selectedReadingDocId == null
                        ? null
                        : _startQuizFromSelectedDoc,
                    child: const Text(TutorS.quizGenerateButton),
                  ),
                ],
              ),
            const SizedBox(height: 12),
          ],
          OutlinedButton.icon(
            key: const Key('tutor-quiz-start-sample'),
            onPressed: _startSampleQuiz,
            icon: const Icon(Icons.bolt_outlined, size: 17),
            label: const Text(TutorS.quizDefaultSampleButton),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveQuestionCard(BuildContext context, YunongTokens t) {
    final QuizQuestion q = _quizQuestions[_quizIndex];
    final QuizSubmissionResult? submitted = _lastSubmission;

    return SurfaceSection(
      padding: EdgeInsets.all(widget.isDesktop ? 22 : 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              StatusPill(
                label: TutorS.quizQuestionProgress(
                  _quizIndex + 1,
                  _quizQuestions.length,
                ),
                tone: StatusTone.accent,
                showDot: false,
              ),
              if (q.topic.isNotEmpty)
                StatusPill(
                  label: q.topic,
                  tone: StatusTone.neutral,
                  showDot: false,
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            q.prompt,
            style: TextStyle(
              fontSize: t.bodySize + 2.5,
              fontWeight: t.titleWeight,
              height: 1.55,
              color: t.ink,
            ),
          ),
          const SizedBox(height: 18),
          for (int i = 0; i < q.options.length; i++)
            RepaintBoundary(
              child: _buildQuizOptionTile(
                t,
                index: i,
                text: q.options[i],
                correctIndex: q.correctIndex,
                submitted: submitted,
              ),
            ),
          if (submitted != null) ...<Widget>[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: submitted.correct ? t.accentWash : t.warnBg,
                borderRadius: BorderRadius.circular(t.radiusM),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Wrap(
                    spacing: 10,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      StatusPill(
                        label: submitted.correct
                            ? TutorS.quizCorrect
                            : TutorS.quizIncorrect,
                        tone: submitted.correct
                            ? StatusTone.accent
                            : StatusTone.warning,
                      ),
                      Text(
                        TutorS.quizMasteryChange(
                          submitted.newMastery,
                          submitted.masteryDelta,
                        ),
                        style: TextStyle(
                          fontSize: t.metaSize + 1,
                          fontWeight: FontWeight.w500,
                          color: submitted.correct ? t.inkSoft : t.warnFg,
                        ),
                      ),
                    ],
                  ),
                  if (submitted.explanation.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 10),
                    LiteMarkdownView(
                      data: '${TutorS.quizExplanationLabel}${submitted.explanation}',
                      baseStyle: TextStyle(
                        fontSize: t.bodySize - 0.5,
                        height: t.bodyHeight,
                        color: submitted.correct ? t.bodyText : t.warnFg,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 18),
          Align(
            alignment: Alignment.centerRight,
            child: submitted == null
                ? FilledButton(
                    key: const Key('tutor-quiz-submit'),
                    onPressed: _selectedOption == null
                        ? null
                        : _submitCurrentQuizAnswer,
                    child: const Text(TutorS.quizSubmit),
                  )
                : FilledButton(
                    key: const Key('tutor-quiz-next'),
                    onPressed: _advanceQuiz,
                    child: const Text(TutorS.quizNext),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildQuizOptionTile(
    YunongTokens t, {
    required int index,
    required String text,
    required int correctIndex,
    required QuizSubmissionResult? submitted,
  }) {
    final bool enabled = submitted == null;
    final bool selected = _selectedOption == index;
    final bool isCorrectOption = submitted != null && index == correctIndex;
    final bool isWrongSelected =
        submitted != null && selected && !submitted.correct;
    final String letter = String.fromCharCode(65 + index);

    final Color bg;
    final Color borderColor;
    final Color badgeBg;
    final Color badgeFg;

    if (isCorrectOption) {
      bg = t.accentWash;
      borderColor = t.accent;
      badgeBg = t.accent;
      badgeFg = t.onAccent;
    } else if (isWrongSelected) {
      bg = t.warnBg;
      borderColor = t.warnLine;
      badgeBg = t.warnFg;
      badgeFg = t.warnBg;
    } else if (selected) {
      bg = t.accentWash;
      borderColor = t.accent;
      badgeBg = t.accent;
      badgeFg = t.onAccent;
    } else {
      bg = t.canvas;
      borderColor = t.hairline;
      badgeBg = t.surfaceAlt;
      badgeFg = t.inkSoft;
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: Key('tutor-quiz-option-$index'),
          borderRadius: BorderRadius.circular(t.radiusM),
          onTap: enabled ? () => setState(() => _selectedOption = index) : null,
          child: AnimatedContainer(
            duration: t.fast,
            curve: t.ease,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(t.radiusM),
              border: Border.all(
                color: borderColor,
                width: (selected || isCorrectOption)
                    ? t.borderWidth + 0.5
                    : t.borderWidth,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                AnimatedContainer(
                  duration: t.fast,
                  curve: t.ease,
                  width: 24,
                  height: 24,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: badgeBg,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    letter,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: badgeFg,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text(
                      text,
                      style: TextStyle(
                        fontSize: t.bodySize,
                        height: 1.5,
                        color: isWrongSelected ? t.warnFg : t.ink,
                      ),
                    ),
                  ),
                ),
                if (isCorrectOption)
                  Padding(
                    padding: const EdgeInsets.only(left: 8, top: 2),
                    child: Icon(Icons.check, size: 18, color: t.accent),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildQuizSummaryCard(YunongTokens t) {
    return SurfaceSection(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          StatusPill(
            label: TutorS.quizScoreSummary(
              _sessionCorrectCount,
              _quizQuestions.length,
            ),
            tone: StatusTone.accent,
          ),
          const SizedBox(height: 12),
          Text(
            TutorS.quizCompletedTitle,
            style: TextStyle(
              fontSize: t.titleSize,
              fontWeight: t.titleWeight,
              color: t.ink,
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: () => _loadQuiz(_quizQuestions),
            child: const Text(TutorS.quizRestart),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 3: Mistake Book, Spaced Review Queue & Mastery Dashboard
  // ---------------------------------------------------------------------------

  Widget _buildMistakeAndMasteryView(
    BuildContext context,
    YunongTokens t, {
    required bool showMasteryBars,
  }) {
    final int avgMasteryPct = _masteries.isEmpty
        ? 0
        : (_masteries.fold<double>(
                  0,
                  (double sum, TopicMastery tm) => sum + tm.mastery,
                ) /
                _masteries.length *
                100)
            .round();

    return SingleChildScrollView(
      key: const Key('tutor-mistakes-view'),
      child: CenteredContentColumn(
        maxWidth: _contentMaxWidth,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (showMasteryBars) ...<Widget>[
              SurfaceSection(
                title: TutorS.masterySectionTitle,
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        StatusPill(
                          label: TutorS.masteryTopicsSummary(_masteries.length),
                          tone: StatusTone.neutral,
                        ),
                        if (_masteries.isNotEmpty)
                          StatusPill(
                            label: TutorS.averageMasteryLabel(avgMasteryPct),
                            tone: avgMasteryPct >= 75
                                ? StatusTone.accent
                                : StatusTone.warning,
                          ),
                        StatusPill(
                          label:
                              TutorS.pendingMistakesSummary(_mistakes.length),
                          tone: _mistakes.isEmpty
                              ? StatusTone.accent
                              : StatusTone.warning,
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    if (_masteries.isEmpty)
                      const EmptyStateView(
                        icon: Icons.insights_outlined,
                        title: TutorS.emptyMasteryTitle,
                        subtitle: TutorS.emptyMastery,
                      )
                    else
                      for (int i = 0; i < _masteries.length; i++) ...<Widget>[
                        if (i > 0)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            child: Divider(
                              color: t.hairline,
                              height: 1,
                              thickness: t.borderWidth,
                            ),
                          ),
                        RepaintBoundary(
                          child: _buildMasteryRow(t, _masteries[i]),
                        ),
                      ],
                  ],
                ),
              ),
              const SizedBox(height: 22),
            ],
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    widget.isDesktop
                        ? TutorS.mistakeBookTitle
                        : TutorS.reviewQueueTitle,
                    style: TextStyle(
                      fontSize: t.bodySize + 1,
                      fontWeight: t.strongWeight,
                      color: t.ink,
                    ),
                  ),
                ),
                StatusPill(
                  label: TutorS.pendingMistakesSummary(
                    widget.isDesktop ? _mistakes.length : _reviewQueue.length,
                  ),
                  tone: (widget.isDesktop
                          ? _mistakes.isEmpty
                          : _reviewQueue.isEmpty)
                      ? StatusTone.accent
                      : StatusTone.neutral,
                  showDot: false,
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (widget.isDesktop) ...<Widget>[
              if (_mistakes.isEmpty)
                const SurfaceSection(
                  child: EmptyStateView(
                    icon: Icons.check_circle_outline,
                    title: TutorS.emptyMistakesTitle,
                    subtitle: TutorS.emptyMistakes,
                  ),
                )
              else
                for (final MistakeRecord m in _mistakes)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: RepaintBoundary(child: _buildMistakeCard(t, m)),
                  ),
            ] else ...<Widget>[
              if (_reviewQueue.isEmpty)
                const SurfaceSection(
                  child: EmptyStateView(
                    icon: Icons.check_circle_outline,
                    title: TutorS.emptyMistakesTitle,
                    subtitle: TutorS.emptyMistakes,
                  ),
                )
              else
                for (final ReviewQueueItem item in _reviewQueue)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: RepaintBoundary(
                      child: _buildReviewQueueCard(t, item),
                    ),
                  ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildMasteryRow(YunongTokens t, TopicMastery tm) {
    final int pct = (tm.mastery * 100).round();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                tm.topic,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: t.bodySize,
                  fontWeight: t.strongWeight,
                  color: t.ink,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              TutorS.masteryStats(pct, tm.correctCount, tm.attempts),
              style: TextStyle(fontSize: t.metaSize + 1, color: t.inkSoft),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: tm.mastery,
            minHeight: 6,
            backgroundColor: t.surfaceAlt,
            valueColor: AlwaysStoppedAnimation<Color>(t.accent),
          ),
        ),
      ],
    );
  }

  Widget _buildMistakeCard(YunongTokens t, MistakeRecord m) {
    final int pct = (m.confidence * 100).round();
    return SurfaceSection(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              StatusPill(
                label: m.topic,
                tone: StatusTone.neutral,
                showDot: false,
              ),
              StatusPill(
                label: TutorS.mistakeConfidenceLabel(pct, m.wrongCount),
                tone: pct < 60 ? StatusTone.warning : StatusTone.neutral,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            m.questionPrompt,
            style: TextStyle(
              fontSize: t.bodySize + 1,
              fontWeight: FontWeight.w500,
              height: 1.5,
              color: t.ink,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            TutorS.mistakeChosenVsCorrect(m.selectedAnswer, m.correctAnswer),
            style: TextStyle(
              fontSize: t.bodySize - 1,
              height: 1.45,
              color: t.inkSoft,
            ),
          ),
          if (m.explanation.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: t.surfaceAlt,
                borderRadius: BorderRadius.circular(t.radiusS),
              ),
              child: LiteMarkdownView(
                data: '${TutorS.quizExplanationLabel}${m.explanation}',
                baseStyle: TextStyle(
                  fontSize: t.bodySize - 0.5,
                  height: t.bodyHeight,
                  color: t.bodyText,
                ),
              ),
            ),
          ],
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilledButton(
                key: Key('mistake-mastered-${m.id}'),
                onPressed: () => _markReviewed(m.id, mastered: true),
                child: const Text(TutorS.markMastered),
              ),
              OutlinedButton(
                key: Key('mistake-again-${m.id}'),
                onPressed: () => _markReviewed(m.id, mastered: false),
                child: const Text(TutorS.markReviewAgain),
              ),
              if (widget.onAskAi != null)
                TextButton.icon(
                  onPressed: () => widget.onAskAi!(
                    TutorS.mistakeAskAiPrompt(
                      m.topic,
                      m.questionPrompt,
                      m.selectedAnswer,
                      m.correctAnswer,
                    ),
                  ),
                  icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                  label: const Text(TutorS.askAiFollowUp),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildReviewQueueCard(YunongTokens t, ReviewQueueItem item) {
    final MistakeRecord? mistake = item.mistake;
    if (mistake != null) {
      return _buildMistakeCard(t, mistake);
    }
    return SurfaceSection(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          StatusPill(
            label: '${TutorS.reviewKindWeakTopic} · ${item.topic}',
            tone: StatusTone.warning,
          ),
          const SizedBox(height: 10),
          Text(
            item.detail,
            style: TextStyle(
              fontSize: t.bodySize,
              height: t.bodyHeight,
              color: t.ink,
            ),
          ),
        ],
      ),
    );
  }
}
