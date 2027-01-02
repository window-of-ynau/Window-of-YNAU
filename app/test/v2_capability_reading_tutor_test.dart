import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/brand/brand_config.dart';
import 'package:yunong/src/capabilities/capability_registry.dart';
import 'package:yunong/src/capabilities/reading/reading_page.dart';
import 'package:yunong/src/capabilities/reading/reading_service.dart';
import 'package:yunong/src/capabilities/tutor/tutor_page.dart';
import 'package:yunong/src/capabilities/tutor/tutor_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/turn/tool_registry.dart';
import 'package:yunong/src/l10n/learning_strings.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/theme/themes.dart';

void main() {
  group('CapabilityRegistry & platform tiering', () {
    final CapabilityRegistry registry = CapabilityRegistry.defaults();

    test('AppPlatformProfile.detect respects explicit override', () {
      expect(
        AppPlatformProfile.detect(isDesktopOverride: true),
        AppPlatformProfile.desktop,
      );
      expect(
        AppPlatformProfile.detect(isDesktopOverride: false),
        AppPlatformProfile.mobile,
      );
    });

    test('desktop with campus adapter exposes all 7 v2 capabilities', () {
      final List<CapabilityDescriptor> visible = registry.visibleFor(
        profile: AppPlatformProfile.desktop,
        hasCampusAdapter: true,
      );
      expect(
        visible.map((CapabilityDescriptor d) => d.id).toList(),
        <CapabilityId>[
          CapabilityId.chat,
          CapabilityId.reading,
          CapabilityId.tutor,
          CapabilityId.paperWorkbench,
          CapabilityId.memoryKb,
          CapabilityId.timetable,
          CapabilityId.campusPortal,
        ],
      );
      expect(
        registry.isEnabled(
          CapabilityId.paperWorkbench,
          profile: AppPlatformProfile.desktop,
          hasCampusAdapter: true,
        ),
        isTrue,
      );
    });

    test('mobile hides desktopOnly paperWorkbench and uses mobile subtitles', () {
      final List<CapabilityDescriptor> visible = registry.visibleFor(
        profile: AppPlatformProfile.mobile,
        hasCampusAdapter: true,
      );
      final List<CapabilityId> ids =
          visible.map((CapabilityDescriptor d) => d.id).toList();
      expect(ids, isNot(contains(CapabilityId.paperWorkbench)));
      expect(ids, contains(CapabilityId.reading));
      expect(ids, contains(CapabilityId.tutor));
      expect(ids, contains(CapabilityId.timetable));
      expect(ids, contains(CapabilityId.campusPortal));

      expect(
        registry.isEnabled(
          CapabilityId.paperWorkbench,
          profile: AppPlatformProfile.mobile,
        ),
        isFalse,
      );

      final CapabilityDescriptor paper =
          registry.get(CapabilityId.paperWorkbench)!;
      expect(paper.support, PlatformSupport.desktopOnly);

      final CapabilityDescriptor tutor = registry.get(CapabilityId.tutor)!;
      expect(
        tutor.subtitleFor(AppPlatformProfile.mobile),
        CapabilityS.tutorMobileSubtitle,
      );
      expect(
        tutor.subtitleFor(AppPlatformProfile.desktop),
        CapabilityS.tutorSubtitle,
      );
    });

    test('white-label mode hides campusPortal while keeping local timetable', () {
      final List<CapabilityDescriptor> desktopWhiteLabel = registry.visibleFor(
        profile: AppPlatformProfile.desktop,
        hasCampusAdapter: false,
      );
      expect(
        desktopWhiteLabel.map((CapabilityDescriptor d) => d.id),
        isNot(contains(CapabilityId.campusPortal)),
      );
      expect(
        desktopWhiteLabel.map((CapabilityDescriptor d) => d.id),
        contains(CapabilityId.timetable),
      );
      expect(
        registry.isEnabled(
          CapabilityId.campusPortal,
          profile: AppPlatformProfile.desktop,
          hasCampusAdapter: false,
        ),
        isFalse,
      );

      final AppBrandConfig genericBrand =
          AppBrandConfig.fromProfile(SchoolProfile.generic);
      final List<CapabilityDescriptor> mobileGeneric = registry.visibleForBrand(
        profile: AppPlatformProfile.mobile,
        brand: genericBrand,
      );
      final List<CapabilityId> genericIds =
          mobileGeneric.map((CapabilityDescriptor d) => d.id).toList();
      expect(genericIds, isNot(contains(CapabilityId.paperWorkbench)));
      expect(genericIds, isNot(contains(CapabilityId.campusPortal)));
      expect(genericIds, contains(CapabilityId.timetable));

      final Map<CapabilityCategory, List<CapabilityDescriptor>> grouped =
          registry.groupedVisibleFor(
        profile: AppPlatformProfile.desktop,
        hasCampusAdapter: true,
      );
      expect(grouped.keys, contains(CapabilityCategory.learning));
      expect(grouped[CapabilityCategory.learning]!.length, 3);
    });
  });

  group('ReadingService', () {
    late PersonalDatabase db;
    late ReadingService service;

    setUp(() {
      db = PersonalDatabase.openInMemory();
      service = ReadingService(db);
    });

    tearDown(() {
      db.close();
    });

    test('parseSections splits headings, ignores fenced code, handles plain text', () {
      const String markdown = '''
# 光合作用总览
植物通过**叶绿体**吸收光能。

## 光反应阶段
光系统 II：在类囊体膜上进行水的光解。
```python
# not a markdown heading
print("hello")
```

### 暗反应阶段
卡尔文循环：利用 ATP 和 NADPH 固定二氧化碳。
''';
      final List<ReadingSection> sections = service.parseSections(markdown);
      expect(sections.length, 3);
      expect(sections[0].level, 1);
      expect(sections[0].heading, '光合作用总览');
      expect(sections[1].level, 2);
      expect(sections[1].heading, '光反应阶段');
      expect(sections[1].content, contains('# not a markdown heading'));
      expect(sections[2].level, 3);
      expect(sections[2].heading, '暗反应阶段');

      final List<ReadingSection> plain =
          service.parseSections('这是一段没有标题的纯文本课程笔记。');
      expect(plain.length, 1);
      expect(plain.first.level, 0);
      expect(plain.first.heading, ReadingS.defaultSectionHeading);
      expect(plain.first.content, '这是一段没有标题的纯文本课程笔记。');

      expect(service.parseSections('   \n  '), isEmpty);
    });

    test('extractKeyTerms extracts bold, definitions, and headings deterministically', () {
      const String text = '''
# 酶促反应动力学
**米氏常数**：反映酶与底物亲和力的重要参数。
竞争性抑制: 抑制剂与底物争夺活性中心。
参考链接: https://example.edu/notes
重复出现 **米氏常数** 不应重复计数。
''';
      final List<String> terms = service.extractKeyTerms(text, maxTerms: 6);
      expect(terms, contains('米氏常数'));
      expect(terms, contains('竞争性抑制'));
      expect(terms, contains('酶促反应动力学'));
      expect(terms.where((String t) => t == '米氏常数').length, 1);
      expect(terms, isNot(contains('https')));
    });

    test('CRUD, FTS5 search across docs & notes, prompt context, and cascade delete', () {
      final ReadingDocument doc = service.addDocument(
        title: '植物生理学第三章',
        courseTag: '植物生理学',
        body: '''
# 光反应
**叶绿素**：捕获光能并激发电子传递。
# 碳同化
**卡尔文循环**：在叶绿体基质中进行碳固定。
''',
      );

      expect(doc.sections.length, 2);
      expect(doc.courseTag, '植物生理学');
      expect(service.listDocuments(courseTag: '植物生理学').length, 1);
      expect(service.listDocuments(courseTag: '高等数学'), isEmpty);

      final ReadingAnnotation note = service.addAnnotation(
        documentId: doc.id,
        sectionTitle: '碳同化',
        quote: '在叶绿体基质中进行碳固定',
        note: '重点区分 Rubisco 羧化与加氧两种活性',
      );
      expect(service.listAnnotations(doc.id).length, 1);

      // FTS5 search hits both reading_doc and reading_note
      final List<PersonalSearchHit> docHits =
          service.searchDocumentsAndNotes('叶绿素');
      expect(docHits, isNotEmpty);
      expect(
        docHits.any((PersonalSearchHit h) => h.sourceType == 'reading_doc'),
        isTrue,
      );

      final List<PersonalSearchHit> noteHits =
          service.searchDocumentsAndNotes('Rubisco');
      expect(noteHits, isNotEmpty);
      expect(
        noteHits.any((PersonalSearchHit h) => h.sourceType == 'reading_note'),
        isTrue,
      );

      // Grounded section prompt context includes title, key terms, content, and notes
      final String promptCtx = service.buildSectionPromptContext(doc.id, 1);
      expect(promptCtx, contains('植物生理学第三章'));
      expect(promptCtx, contains('碳同化'));
      expect(promptCtx, contains('卡尔文循环'));
      expect(promptCtx, contains('Rubisco'));

      // Cascade delete cleans up document, notes, and FTS5 entries
      expect(service.deleteDocument(doc.id), isTrue);
      expect(service.getDocument(doc.id), isNull);
      expect(service.listAnnotations(doc.id), isEmpty);
      expect(service.searchDocumentsAndNotes('叶绿素'), isEmpty);
      expect(service.searchDocumentsAndNotes('Rubisco'), isEmpty);
      // Verify note row removed from memory_items as well
      expect(db.getMemoryItem(note.id), isNull);
    });
  });

  group('TutorService', () {
    late PersonalDatabase db;
    late ReadingService readingService;
    late TutorService tutorService;

    setUp(() {
      db = PersonalDatabase.openInMemory();
      readingService = ReadingService(db);
      tutorService = TutorService(db);
    });

    tearDown(() {
      db.close();
    });

    test('guided 4-stage session progresses step by step and logs L1 events', () {
      GuidedSession session = tutorService.createGuidedSession(
        topic: '线性代数特征值',
        question: '求矩阵 A=[[2,1],[1,2]] 的特征值与特征向量',
        customHints: const <String>['先写出特征多项式 det(A - lambda I) = 0'],
      );

      expect(session.steps.length, 4);
      expect(session.revealedCount, 1);
      expect(session.isComplete, isFalse);
      expect(session.steps[0].revealed, isTrue);
      expect(session.steps[0].hint, '先写出特征多项式 det(A - lambda I) = 0');
      expect(session.steps[1].revealed, isFalse);

      session = tutorService.revealNextStep(session);
      expect(session.revealedCount, 2);
      expect(session.steps[1].revealed, isTrue);

      session = tutorService.revealNextStep(session);
      session = tutorService.revealNextStep(session);
      expect(session.revealedCount, 4);
      expect(session.isComplete, isTrue);

      // Idempotent once complete
      final GuidedSession afterEnd = tutorService.revealNextStep(session);
      expect(afterEnd.revealedCount, 4);

      final List<Map<String, dynamic>> sessionEvents =
          db.listMemoryEvents(kind: 'tutor_session');
      expect(sessionEvents.length, 1);
      final List<Map<String, dynamic>> revealEvents =
          db.listMemoryEvents(kind: 'tutor_step_revealed');
      expect(revealEvents.length, 3);
    });

    test('generatePracticeFromReading and parseStructuredQuizJson handle valid and malformed inputs', () {
      final List<ReadingSection> sections = readingService.parseSections('''
# 细胞呼吸
**糖酵解**：在细胞质基质中将葡萄糖分解为丙酮酸。
# 柠檬酸循环
**三羧酸循环**：在线粒体基质中彻底氧化乙酰辅酶 A 产生 NADH。
''');
      final List<QuizQuestion> generated = tutorService
          .generatePracticeFromReading('生物化学', sections, count: 4);
      expect(generated.length, 2);
      for (final QuizQuestion q in generated) {
        expect(q.options.length, 4);
        expect(q.options.toSet().length, 4);
        expect(q.correctIndex, inInclusiveRange(0, 3));
        expect(q.explanation, isNotEmpty);
      }

      const String rawJson = '''
```json
{
  "questions": [
    {
      "id": "q1",
      "topic": "遗传学",
      "prompt": "孟德尔分离定律的实质发生在？",
      "options": ["减数第一次分裂后期", "有丝分裂中期", "DNA 复制前期", "细胞分裂末期"],
      "correctIndex": 0,
      "explanation": "同源染色体分离导致等位基因分离。",
      "difficulty": 2
    },
    {
      "prompt": "缺少合法选项的坏题",
      "options": ["只有一个选项"],
      "correctIndex": 0
    },
    {
      "prompt": "越界答案的坏题",
      "options": ["A", "B"],
      "correctIndex": 5
    },
    "not-an-object"
  ]
}
```
''';
      final List<QuizQuestion> parsed =
          tutorService.parseStructuredQuizJson(rawJson);
      expect(parsed.length, 1);
      expect(parsed.first.id, 'q1');
      expect(parsed.first.topic, '遗传学');
      expect(parsed.first.correctIndex, 0);

      // Completely malformed JSON returns empty safely
      expect(tutorService.parseStructuredQuizJson('{broken json'), isEmpty);
    });

    test('submitQuizAnswer records mistakes, mastery, L3 profiles, and spaced review ordering', () {
      final DateTime t1 = DateTime.utc(2026, 5, 1, 8, 0);
      final DateTime t2 = DateTime.utc(2026, 5, 1, 9, 0);
      final DateTime t3 = DateTime.utc(2026, 5, 1, 10, 0);

      const QuizQuestion qBio = QuizQuestion(
        id: 'bio_1',
        topic: '光合作用',
        prompt: '暗反应的场所是？',
        options: <String>['叶绿体基质', '线粒体内膜', '细胞核', '高尔基体'],
        correctIndex: 0,
        explanation: '暗反应（卡尔文循环）发生在叶绿体基质。',
      );
      const QuizQuestion qMath = QuizQuestion(
        id: 'math_1',
        topic: '微积分',
        prompt: 'sin(x) 的导数是？',
        options: <String>['cos(x)', '-cos(x)', 'tan(x)', '-sin(x)'],
        correctIndex: 0,
        explanation: '(sin x)\' = cos x。',
      );

      // Wrong answer on bio at t1 -> creates mistake (conf 0.3), lowers mastery
      final QuizSubmissionResult wrongBio =
          tutorService.submitQuizAnswer(qBio, 1, now: t1);
      expect(wrongBio.correct, isFalse);
      expect(wrongBio.score, 0.0);
      expect(wrongBio.masteryDelta, lessThan(0));
      expect(wrongBio.mistakeId, isNotNull);

      // Wrong answer on math at t2 -> creates mistake (conf 0.3, newer timestamp)
      final QuizSubmissionResult wrongMath =
          tutorService.submitQuizAnswer(qMath, 1, now: t2);
      expect(wrongMath.correct, isFalse);

      // Second wrong on math -> lowers confidence below 0.30 so it ranks FIRST
      tutorService.submitQuizAnswer(qMath, 2, now: t3);

      final List<ReviewQueueItem> queue = tutorService.getReviewQueue(limit: 10);
      expect(queue.length, 2);
      // Lowest confidence first: math_1 (~0.25) before bio_1 (0.30)
      expect(queue[0].topic, '微积分');
      expect(queue[1].topic, '光合作用');
      expect(queue[0].confidence, lessThan(queue[1].confidence));

      // Verify L3 profiles written back
      final String? weakTopics =
          db.getMemoryProfile(TutorService.profileWeakTopicsKey);
      final String? masterySummary =
          db.getMemoryProfile(TutorService.profileMasterySummaryKey);
      expect(weakTopics, contains('微积分'));
      expect(weakTopics, contains('光合作用'));
      expect(masterySummary, contains('微积分'));
      expect(masterySummary, contains('光合作用'));

      // Mark bio mistake as mastered -> removes it, boosts mastery, logs L1 event
      final bool reviewed = tutorService.markMistakeReviewed(
        wrongBio.mistakeId!,
        mastered: true,
        now: DateTime.utc(2026, 5, 1, 11, 0),
      );
      expect(reviewed, isTrue);
      expect(tutorService.listMistakes(topic: '光合作用'), isEmpty);

      // Correct answers raise mastery and clean weak topics
      tutorService.submitQuizAnswer(qBio, 0, now: DateTime.utc(2026, 5, 1, 12, 0));
      tutorService.submitQuizAnswer(qBio, 0, now: DateTime.utc(2026, 5, 1, 12, 5));
      final TopicMastery bioMastery = tutorService
          .listTopicMasteries()
          .firstWhere((TopicMastery m) => m.topic == '光合作用');
      expect(bioMastery.mastery, greaterThanOrEqualTo(0.70));

      final String? updatedWeak =
          db.getMemoryProfile(TutorService.profileWeakTopicsKey);
      expect(updatedWeak, isNot(contains('光合作用')));
      expect(updatedWeak, contains('微积分'));

      // Verify L1 events recorded
      expect(db.listMemoryEvents(kind: 'quiz_attempt').length, 5);
      expect(db.listMemoryEvents(kind: 'mistake_reviewed').length, 1);
    });

    test('review queue tie-breaks equal confidence by oldest updated timestamp', () {
      const QuizQuestion qOld = QuizQuestion(
        id: 'old_q',
        topic: '土壤学',
        prompt: '土壤胶体通常带什么电荷？',
        options: <String>['负电荷', '正电荷'],
        correctIndex: 0,
        explanation: '土壤胶体多带负电荷。',
      );
      const QuizQuestion qNew = QuizQuestion(
        id: 'new_q',
        topic: '作物栽培',
        prompt: '水稻分蘖期需要什么水分管理？',
        options: <String>['浅水勤灌', '长期深水淹没'],
        correctIndex: 0,
        explanation: '浅水勤灌利于有效分蘖。',
      );

      tutorService.submitQuizAnswer(
        qNew,
        1,
        now: DateTime.utc(2026, 5, 2, 12, 0),
      );
      tutorService.submitQuizAnswer(
        qOld,
        1,
        now: DateTime.utc(2026, 5, 1, 12, 0),
      );

      final List<ReviewQueueItem> queue = tutorService.getReviewQueue(limit: 5);
      expect(queue.length, 2);
      expect(queue[0].confidence, queue[1].confidence);
      expect(queue[0].topic, '土壤学');
      expect(queue[1].topic, '作物栽培');
    });
  });

  group('ReadingPage widget tests (Desktop/Mobile + Light/Dark/Book)', () {
    late PersonalDatabase db;
    late ReadingService service;

    setUp(() {
      db = PersonalDatabase.openInMemory();
      service = ReadingService(db);
    });

    tearDown(() {
      db.close();
    });

    testWidgets('desktop split pane: add handout, outline, inline note, Ask AI (Light)', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      String? capturedPrompt;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.minimalBlack, Brightness.light),
          home: ReadingPage(
            service: service,
            isDesktop: true,
            onAskAi: (String ctx) => capturedPrompt = ctx,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Empty state visible
      expect(find.byKey(const Key('reading-empty-add')), findsOneWidget);

      // Open Add Handout dialog and submit
      await tester.tap(find.byKey(const Key('reading-empty-add')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('handout-title-input')),
        '农业生态学讲义',
      );
      await tester.enterText(
        find.byKey(const Key('handout-course-input')),
        '农业生态学',
      );
      await tester.enterText(
        find.byKey(const Key('handout-body-input')),
        '# 第一节 食物链\n**营养级**：生态系统能量流动的层级。\n# 第二节 物质循环\n碳循环：大气与生物圈的碳交换。',
      );
      await tester.tap(find.byKey(const Key('handout-save-btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reading-desktop-split')), findsOneWidget);
      expect(find.text('农业生态学讲义'), findsOneWidget);
      expect(find.text('营养级'), findsWidgets);

      // Add inline note
      await tester.enterText(
        find.byKey(const Key('reading-inline-note-input')),
        '注意 10% 能量传递效率定律',
      );
      await tester.tap(find.byKey(const Key('reading-inline-note-save')));
      await tester.pumpAndSettle();
      expect(find.text('注意 10% 能量传递效率定律'), findsOneWidget);

      // Invoke Ask AI
      await tester.tap(find.byKey(const Key('reading-ask-ai-btn')));
      await tester.pump();
      expect(capturedPrompt, isNotNull);
      expect(capturedPrompt, contains('农业生态学讲义'));
      expect(capturedPrompt, contains('营养级'));
    });

    testWidgets('mobile single-column flow + quick note sheet (Dark)', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      service.addDocument(
        title: '昆虫学速览',
        courseTag: '普通昆虫学',
        body: '# 头部构造\n**口器**：取食器官的主要类型。',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.minimalBlack, Brightness.dark),
          home: ReadingPage(
            service: service,
            isDesktop: false,
            onAskAi: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reading-mobile-list')), findsOneWidget);
      await tester.tap(find.text('昆虫学速览'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reading-mobile-reader')), findsOneWidget);
      await tester.tap(find.byKey(const Key('reading-mobile-notes-btn')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('mobile-note-input')),
        '咀嚼式与刺吸式口器对比',
      );
      await tester.tap(find.byKey(const Key('mobile-note-save')));
      await tester.pumpAndSettle();
      expect(find.text('咀嚼式与刺吸式口器对比'), findsOneWidget);
    });
  });

  group('TutorPage widget tests (Desktop/Mobile + Light/Dark/Book)', () {
    late PersonalDatabase db;
    late ReadingService readingService;
    late TutorService tutorService;

    setUp(() {
      db = PersonalDatabase.openInMemory();
      readingService = ReadingService(db);
      tutorService = TutorService(db);
    });

    tearDown(() {
      db.close();
    });

    testWidgets('desktop 3-tab workbench: guided solver, quiz grading, mistake mastery (Book Light)', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      String? askedPrompt;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.paperCoral, Brightness.light),
          home: TutorPage(
            service: tutorService,
            readingService: readingService,
            isDesktop: true,
            onAskAi: (String p) => askedPrompt = p,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 3 desktop tabs visible
      expect(find.byKey(const Key('tutor-tab-guided')), findsOneWidget);
      expect(find.byKey(const Key('tutor-tab-quiz')), findsOneWidget);
      expect(find.byKey(const Key('tutor-tab-mistakes')), findsOneWidget);

      // Start guided session and reveal step 2
      await tester.enterText(
        find.byKey(const Key('tutor-guided-topic')),
        '概率论贝叶斯公式',
      );
      await tester.enterText(
        find.byKey(const Key('tutor-guided-question')),
        '已知先验概率与条件概率，求后验概率',
      );
      await tester.tap(find.byKey(const Key('tutor-guided-start')));
      await tester.pumpAndSettle();

      expect(find.text(TutorS.stageProgress(1, 4)), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('tutor-guided-reveal')));
      await tester.tap(find.byKey(const Key('tutor-guided-reveal')));
      await tester.pumpAndSettle();
      expect(find.text(TutorS.stageProgress(2, 4)), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('tutor-guided-ask-ai')));
      await tester.tap(find.byKey(const Key('tutor-guided-ask-ai')));
      await tester.pump();
      expect(askedPrompt, contains('概率论贝叶斯公式'));

      // Switch to Quiz tab, start sample quiz, answer Q1 wrong -> creates mistake
      await tester.tap(find.byKey(const Key('tutor-tab-quiz')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('tutor-quiz-start-sample')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('tutor-quiz-option-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('tutor-quiz-submit')));
      await tester.pumpAndSettle();
      expect(find.text(TutorS.quizIncorrect), findsOneWidget);

      // Switch to Mistakes & Mastery tab -> see mistake and mark mastered
      await tester.tap(find.byKey(const Key('tutor-tab-mistakes')));
      await tester.pumpAndSettle();
      final List<MistakeRecord> mistakes = tutorService.listMistakes();
      expect(mistakes.length, 1);

      final Key masteredBtn = Key('mistake-mastered-${mistakes.first.id}');
      await tester.ensureVisible(find.byKey(masteredBtn));
      await tester.tap(find.byKey(masteredBtn));
      await tester.pumpAndSettle();
      expect(tutorService.listMistakes(), isEmpty);
    });

    testWidgets('mobile lightweight view shows review queue, quick quiz, and desktop hint (Dark)', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      // Seed one mistake so mobile review queue renders immediately
      tutorService.submitQuizAnswer(
        tutorService.buildSamplePracticeQuiz().first,
        2,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.minimalBlack, Brightness.dark),
          home: TutorPage(
            service: tutorService,
            readingService: readingService,
            isDesktop: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Desktop guided tab is hidden on mobile; subtle hint is shown
      expect(find.byKey(const Key('tutor-tab-guided')), findsNothing);
      expect(find.byKey(const Key('tutor-mobile-hint')), findsOneWidget);
      expect(find.byKey(const Key('tutor-mobile-tab-review')), findsOneWidget);
      expect(find.byKey(const Key('tutor-mobile-tab-quiz')), findsOneWidget);
      expect(find.text(TutorS.sampleQ1Prompt), findsOneWidget);

      // Switch to mobile Quick Quiz tab
      await tester.tap(find.byKey(const Key('tutor-mobile-tab-quiz')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('tutor-quiz-view')), findsOneWidget);
    });
  });
}
