// DeepTutor-inspired adaptive tutor page:
// - Desktop (`isDesktop == true`): 3-tab workbench (Guided Step-by-Step Solver
//   | Interactive Practice Quiz | Mistake Book & Mastery Dashboard).
// - Mobile (`isDesktop == false`): focused lightweight view showing Review
//   Queue / Mistake Book + Quick Quiz with subtle desktop hint.

import 'package:flutter/material.dart';

import '../../l10n/learning_strings.dart';
import '../../theme/yunong_tokens.dart';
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
  static const double _topBarHeight = 44;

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
    final String topic =
        doc.courseTag.isNotEmpty ? doc.courseTag : doc.title;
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
            _buildTopBar(context, t),
            Divider(
              height: t.borderWidth,
              thickness: t.borderWidth,
              color: t.hairline,
            ),
            if (widget.isDesktop)
              _buildDesktopTabBar(t)
            else
              _buildMobileHeader(t),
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

  Widget _buildTopBar(BuildContext context, YunongTokens t) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: SizedBox(
        height: _topBarHeight,
        child: Row(
          children: <Widget>[
            if (widget.statusLeading != null) ...<Widget>[
              widget.statusLeading!,
              const SizedBox(width: 6),
            ],
            Expanded(
              child: Text(
                TutorS.pageTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: t.bodySize + 2,
                  fontWeight: t.titleWeight,
                  color: t.ink,
                ),
              ),
            ),
            IconButton(
              key: const Key('tutor-refresh'),
              icon: Icon(Icons.refresh, size: 20, color: t.inkSoft),
              constraints: const BoxConstraints.tightFor(width: 40, height: 40),
              padding: EdgeInsets.zero,
              onPressed: _refreshData,
            ),
            if (widget.statusTrailing != null) ...<Widget>[
              const SizedBox(width: 4),
              widget.statusTrailing!,
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopTabBar(YunongTokens t) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      decoration: BoxDecoration(
        color: t.surface,
        border: Border(
          bottom: BorderSide(color: t.hairline, width: t.borderWidth),
        ),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          _tabPill(
            key: const Key('tutor-tab-guided'),
            t: t,
            label: TutorS.tabGuided,
            icon: Icons.route_outlined,
            selected: _desktopTab == _DesktopTutorTab.guided,
            onTap: () => setState(() => _desktopTab = _DesktopTutorTab.guided),
          ),
          _tabPill(
            key: const Key('tutor-tab-quiz'),
            t: t,
            label: TutorS.tabQuiz,
            icon: Icons.quiz_outlined,
            selected: _desktopTab == _DesktopTutorTab.quiz,
            onTap: () => setState(() => _desktopTab = _DesktopTutorTab.quiz),
          ),
          _tabPill(
            key: const Key('tutor-tab-mistakes'),
            t: t,
            label: '${TutorS.tabMistakes} (${_mistakes.length})',
            icon: Icons.insights_outlined,
            selected: _desktopTab == _DesktopTutorTab.mistakes,
            onTap: () =>
                setState(() => _desktopTab = _DesktopTutorTab.mistakes),
          ),
        ],
      ),
    );
  }

  Widget _buildMobileHeader(YunongTokens t) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      decoration: BoxDecoration(
        color: t.surface,
        border: Border(
          bottom: BorderSide(color: t.hairline, width: t.borderWidth),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Container(
            key: const Key('tutor-mobile-hint'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: t.surfaceAlt,
              borderRadius: BorderRadius.circular(t.radiusS),
              border: Border.all(color: t.hairline, width: t.borderWidth),
            ),
            child: Text(
              TutorS.mobileDesktopHint,
              style: TextStyle(
                fontSize: t.metaSize + 1,
                color: t.inkSoft,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: _tabPill(
                  key: const Key('tutor-mobile-tab-review'),
                  t: t,
                  label: '${TutorS.tabReviewQueue} (${_reviewQueue.length})',
                  icon: Icons.history_edu_outlined,
                  selected: _mobileTab == _MobileTutorTab.review,
                  onTap: () =>
                      setState(() => _mobileTab = _MobileTutorTab.review),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _tabPill(
                  key: const Key('tutor-mobile-tab-quiz'),
                  t: t,
                  label: TutorS.tabQuickQuiz,
                  icon: Icons.quiz_outlined,
                  selected: _mobileTab == _MobileTutorTab.quickQuiz,
                  onTap: () =>
                      setState(() => _mobileTab = _MobileTutorTab.quickQuiz),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _tabPill({
    required Key key,
    required YunongTokens t,
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(t.radiusS),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? t.ctaBg : t.canvas,
          borderRadius: BorderRadius.circular(t.radiusS),
          border: Border.all(
            color: selected ? t.ctaBg : t.controlBorder,
            width: t.borderWidth,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Icon(
              icon,
              size: 16,
              color: selected ? t.ctaFg : t.inkSoft,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: t.bodySize - 1,
                  fontWeight: selected ? t.strongWeight : FontWeight.w500,
                  color: selected ? t.ctaFg : t.ink,
                ),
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
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                TutorS.guidedIntro,
                style: TextStyle(
                  fontSize: t.bodySize,
                  height: t.bodyHeight,
                  color: t.inkSoft,
                ),
              ),
              const SizedBox(height: 16),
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
              const SizedBox(height: 12),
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
              if (session != null) ...<Widget>[
                const SizedBox(height: 24),
                Row(
                  children: <Widget>[
                    Text(
                      TutorS.stageProgress(
                        session.revealedCount,
                        session.steps.length,
                      ),
                      style: TextStyle(
                        fontSize: t.metaSize + 1,
                        fontWeight: t.strongWeight,
                        color: t.inkSoft,
                      ),
                    ),
                    const Spacer(),
                    if (widget.onAskAi != null)
                      OutlinedButton.icon(
                        key: const Key('tutor-guided-ask-ai'),
                        onPressed: () => widget.onAskAi!(
                          widget.service.buildGuidedAiPrompt(session),
                        ),
                        icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                        label: const Text(TutorS.askAiFollowUp),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                for (final GuidedStep step in session.steps)
                  _buildGuidedStepCard(t, step),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    key: const Key('tutor-guided-reveal'),
                    onPressed:
                        session.isComplete ? null : _revealNextGuidedStep,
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
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildGuidedStepCard(YunongTokens t, GuidedStep step) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: step.revealed ? t.surface : t.canvas,
        borderRadius: BorderRadius.circular(t.radiusM),
        border: Border.all(
          color: step.revealed ? t.controlBorder : t.hairline,
          width: t.borderWidth,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            step.title,
            style: TextStyle(
              fontSize: t.bodySize + 1,
              fontWeight: t.strongWeight,
              color: step.revealed ? t.ink : t.inkFaint,
            ),
          ),
          const SizedBox(height: 6),
          if (step.revealed) ...<Widget>[
            Text(
              step.prompt,
              style: TextStyle(
                fontSize: t.bodySize,
                height: t.bodyHeight,
                color: t.bodyText,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: t.accentWash,
                borderRadius: BorderRadius.circular(t.radiusS),
              ),
              child: Text(
                step.hint,
                style: TextStyle(
                  fontSize: t.bodySize - 1,
                  height: 1.5,
                  color: t.ink,
                ),
              ),
            ),
          ] else
            Text(
              TutorS.lockedStepPlaceholder,
              style: TextStyle(
                fontSize: t.bodySize - 1,
                color: t.inkFaint,
              ),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 2: Interactive Practice Quiz (Desktop & Mobile Quick Quiz)
  // ---------------------------------------------------------------------------

  Widget _buildQuizView(BuildContext context, YunongTokens t) {
    return SingleChildScrollView(
      key: const Key('tutor-quiz-view'),
      padding: EdgeInsets.all(widget.isDesktop ? 24 : 16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildQuizSourceBar(t),
              const SizedBox(height: 18),
              if (_quizQuestions.isEmpty)
                _buildQuizEmptyState(t)
              else if (_quizFinished)
                _buildQuizSummaryCard(t)
              else
                _buildActiveQuestionCard(context, t),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQuizSourceBar(YunongTokens t) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(t.radiusM),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (widget.readingService != null) ...<Widget>[
            Text(
              TutorS.quizSourceFromReading,
              style: TextStyle(
                fontSize: t.metaSize + 1,
                fontWeight: FontWeight.w600,
                color: t.inkSoft,
              ),
            ),
            const SizedBox(height: 8),
            if (_readingDocs.isEmpty)
              Text(
                TutorS.quizNoReadingDocs,
                style: TextStyle(fontSize: t.bodySize - 1, color: t.inkFaint),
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
            const SizedBox(height: 10),
          ],
          OutlinedButton.icon(
            key: const Key('tutor-quiz-start-sample'),
            onPressed: _startSampleQuiz,
            icon: const Icon(Icons.bolt_outlined, size: 18),
            label: const Text(TutorS.quizDefaultSampleButton),
          ),
        ],
      ),
    );
  }

  Widget _buildQuizEmptyState(YunongTokens t) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 12),
      child: Column(
        children: <Widget>[
          Icon(Icons.quiz_outlined, size: 36, color: t.inkFaint),
          const SizedBox(height: 12),
          Text(
            TutorS.quizEmptyTitle,
            style: TextStyle(
              fontSize: t.titleSize - 1,
              fontWeight: t.titleWeight,
              color: t.ink,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            TutorS.quizEmptyBody,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: t.bodySize,
              height: t.bodyHeight,
              color: t.inkSoft,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveQuestionCard(BuildContext context, YunongTokens t) {
    final QuizQuestion q = _quizQuestions[_quizIndex];
    final QuizSubmissionResult? submitted = _lastSubmission;

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(t.radiusM),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                TutorS.quizQuestionProgress(_quizIndex + 1, _quizQuestions.length),
                style: TextStyle(
                  fontSize: t.metaSize + 1,
                  fontWeight: FontWeight.w600,
                  color: t.inkSoft,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  q.topic,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: t.metaSize + 1, color: t.inkFaint),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            q.prompt,
            style: TextStyle(
              fontSize: t.bodySize + 2,
              fontWeight: t.titleWeight,
              height: 1.5,
              color: t.ink,
            ),
          ),
          const SizedBox(height: 14),
          for (int i = 0; i < q.options.length; i++)
            _buildQuizOptionTile(t, i, q.options[i], submitted == null),
          if (submitted != null) ...<Widget>[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: submitted.correct ? t.accentWash : t.warnBg,
                borderRadius: BorderRadius.circular(t.radiusS),
                border: Border.all(
                  color: submitted.correct ? t.controlBorder : t.warnLine,
                  width: t.borderWidth,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    submitted.correct
                        ? TutorS.quizCorrect
                        : TutorS.quizIncorrect,
                    style: TextStyle(
                      fontSize: t.bodySize,
                      fontWeight: t.strongWeight,
                      color: submitted.correct ? t.ink : t.warnFg,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    TutorS.quizMasteryChange(
                      submitted.newMastery,
                      submitted.masteryDelta,
                    ),
                    style: TextStyle(
                      fontSize: t.metaSize + 1,
                      color: submitted.correct ? t.inkSoft : t.warnFg,
                    ),
                  ),
                  if (submitted.explanation.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      '${TutorS.quizExplanationLabel}${submitted.explanation}',
                      style: TextStyle(
                        fontSize: t.bodySize - 1,
                        height: 1.5,
                        color: submitted.correct ? t.bodyText : t.warnFg,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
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
    YunongTokens t,
    int index,
    String text,
    bool enabled,
  ) {
    final bool selected = _selectedOption == index;
    final String letter = String.fromCharCode(65 + index);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        key: Key('tutor-quiz-option-$index'),
        borderRadius: BorderRadius.circular(t.radiusS),
        onTap: enabled ? () => setState(() => _selectedOption = index) : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: selected ? t.accentWash : t.canvas,
            borderRadius: BorderRadius.circular(t.radiusS),
            border: Border.all(
              color: selected ? t.focusRing : t.hairline,
              width: selected ? t.borderWidth + 0.5 : t.borderWidth,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '$letter.',
                style: TextStyle(
                  fontSize: t.bodySize,
                  fontWeight: t.strongWeight,
                  color: t.ink,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  text,
                  style: TextStyle(
                    fontSize: t.bodySize,
                    height: 1.45,
                    color: t.ink,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQuizSummaryCard(YunongTokens t) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(t.radiusM),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            TutorS.quizCompletedTitle,
            style: TextStyle(
              fontSize: t.titleSize,
              fontWeight: t.titleWeight,
              color: t.ink,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            TutorS.quizScoreSummary(_sessionCorrectCount, _quizQuestions.length),
            style: TextStyle(fontSize: t.bodySize + 1, color: t.inkSoft),
          ),
          const SizedBox(height: 14),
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
    return SingleChildScrollView(
      key: const Key('tutor-mistakes-view'),
      padding: EdgeInsets.all(widget.isDesktop ? 24 : 16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (showMasteryBars) ...<Widget>[
                _sectionLabel(t, TutorS.masterySectionTitle),
                const SizedBox(height: 10),
                if (_masteries.isEmpty)
                  _mutedMessage(t, TutorS.emptyMastery)
                else
                  for (final TopicMastery tm in _masteries)
                    _buildMasteryRow(t, tm),
                const SizedBox(height: 22),
              ],
              _sectionLabel(
                t,
                widget.isDesktop
                    ? TutorS.mistakeBookTitle
                    : TutorS.reviewQueueTitle,
              ),
              const SizedBox(height: 10),
              if (widget.isDesktop) ...<Widget>[
                if (_mistakes.isEmpty)
                  _mutedMessage(t, TutorS.emptyMistakes)
                else
                  for (final MistakeRecord m in _mistakes)
                    _buildMistakeCard(t, m),
              ] else ...<Widget>[
                if (_reviewQueue.isEmpty)
                  _mutedMessage(t, TutorS.emptyMistakes)
                else
                  for (final ReviewQueueItem item in _reviewQueue)
                    _buildReviewQueueCard(t, item),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMasteryRow(YunongTokens t, TopicMastery tm) {
    final int pct = (tm.mastery * 100).round();
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(t.radiusS),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  tm.topic,
                  style: TextStyle(
                    fontSize: t.bodySize,
                    fontWeight: t.strongWeight,
                    color: t.ink,
                  ),
                ),
              ),
              Text(
                TutorS.masteryStats(pct, tm.correctCount, tm.attempts),
                style: TextStyle(fontSize: t.metaSize + 1, color: t.inkSoft),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(t.radiusS),
            child: LinearProgressIndicator(
              value: tm.mastery,
              minHeight: 6,
              backgroundColor: t.surfaceAlt,
              valueColor: AlwaysStoppedAnimation<Color>(t.accent),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMistakeCard(YunongTokens t, MistakeRecord m) {
    final int pct = (m.confidence * 100).round();
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(t.radiusM),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  m.topic,
                  style: TextStyle(
                    fontSize: t.metaSize + 1,
                    fontWeight: FontWeight.w600,
                    color: t.inkSoft,
                  ),
                ),
              ),
              Text(
                TutorS.mistakeConfidenceLabel(pct, m.wrongCount),
                style: TextStyle(fontSize: t.metaSize, color: t.inkFaint),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            m.questionPrompt,
            style: TextStyle(
              fontSize: t.bodySize + 0.5,
              fontWeight: FontWeight.w500,
              color: t.ink,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            TutorS.mistakeChosenVsCorrect(m.selectedAnswer, m.correctAnswer),
            style: TextStyle(fontSize: t.bodySize - 1, color: t.inkSoft),
          ),
          if (m.explanation.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              '${TutorS.quizExplanationLabel}${m.explanation}',
              style: TextStyle(
                fontSize: t.bodySize - 1,
                height: 1.5,
                color: t.bodyText,
              ),
            ),
          ],
          const SizedBox(height: 10),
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
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(t.radiusM),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '${TutorS.reviewKindWeakTopic} · ${item.topic}',
            style: TextStyle(
              fontSize: t.metaSize + 1,
              fontWeight: FontWeight.w600,
              color: t.inkSoft,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            item.detail,
            style: TextStyle(fontSize: t.bodySize, color: t.ink),
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(YunongTokens t, String label) {
    return Text(
      label,
      style: TextStyle(
        fontSize: t.overlineSize + 1,
        fontWeight: FontWeight.w600,
        letterSpacing: t.metaLetterSpacing,
        color: t.inkSoft,
      ),
    );
  }

  Widget _mutedMessage(YunongTokens t, String text) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(t.radiusS),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: t.bodySize - 1, color: t.inkSoft),
      ),
    );
  }
}
