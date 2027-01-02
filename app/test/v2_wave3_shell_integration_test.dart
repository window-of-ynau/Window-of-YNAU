// Wave 3 Stage B2 integration tests:
// - CapabilityRegistry + desktop/mobile platform tiering in HomeShell
// - Mounting ReadingPage, TutorPage, PaperWorkbenchPage, and Memory/KB Hub
// - onAskAi handoff from ReadingPage & TutorPage back to ChatPage composer
// - Brand campus adapter gating (generic white-label vs YNAU)
// - Three-theme rendering (minimalBlack / deepGlass / paperCoral) with zero overflow

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/main.dart';
import 'package:yunong/src/brand/brand_config.dart';
import 'package:yunong/src/capabilities/capability_registry.dart';
import 'package:yunong/src/capabilities/paper/paper_workbench_page.dart';
import 'package:yunong/src/capabilities/reading/reading_page.dart';
import 'package:yunong/src/capabilities/reading/reading_service.dart';
import 'package:yunong/src/capabilities/tutor/tutor_page.dart';
import 'package:yunong/src/chat/chat_page.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/l10n/learning_strings.dart';
import 'package:yunong/src/memory/kb_pack_panel.dart';
import 'package:yunong/src/memory/learner_profile_panel.dart';
import 'package:yunong/src/theme/theme_controller.dart';

import 'support/test_window.dart';

Future<void> _pumpShell(
  WidgetTester tester, {
  required Size size,
  required AppPlatformProfile profile,
  required PersonalDatabase db,
  AppThemeId theme = AppThemeId.minimalBlack,
  AppBrandConfig? brandConfig,
}) async {
  setTestWindow(tester, size.width, size.height);
  await tester.pumpWidget(
    YunongApp(
      themeController: ThemeController(
        store: MemorySettingsStore(),
        initialTheme: theme,
      ),
      brandConfig: brandConfig,
      platformProfileOverride: profile,
      databaseOverride: db,
    ),
  );
  await tester.pumpAndSettle();
}

String _composerText(WidgetTester tester) {
  final TextField field =
      tester.widget<TextField>(find.byKey(const Key('composer-input')));
  return field.controller?.text ?? '';
}

void main() {
  group('Wave 3 HomeShell Desktop Integration (1280x800)', () {
    late PersonalDatabase db;

    setUp(() {
      db = PersonalDatabase.openInMemory();
    });

    tearDown(() {
      db.close();
    });

    testWidgets(
      'shows Reading, Tutor, Paper Workbench, Memory/KB Hub, Chat & Campus entries and mounts each without overflow',
      (WidgetTester tester) async {
        await _pumpShell(
          tester,
          size: const Size(1280, 800),
          profile: AppPlatformProfile.desktop,
          db: db,
        );

        expect(find.byType(ChatPage), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-reading')), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-tutor')), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-paper')), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-memory')), findsOneWidget);
        expect(find.text('对话'), findsWidgets);
        expect(find.text('我的课表'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 1) Mount ReadingPage (desktop split mode)
        await tester.tap(find.byKey(const Key('nav-cap-reading')));
        await tester.pumpAndSettle();
        expect(find.byType(ReadingPage), findsOneWidget);
        expect(tester.widget<ReadingPage>(find.byType(ReadingPage)).isDesktop, isTrue);
        expect(tester.takeException(), isNull);

        // 2) Mount TutorPage (desktop 3-tab workbench)
        await tester.tap(find.byKey(const Key('nav-cap-tutor')));
        await tester.pumpAndSettle();
        expect(find.byType(TutorPage), findsOneWidget);
        expect(tester.widget<TutorPage>(find.byType(TutorPage)).isDesktop, isTrue);
        expect(find.byKey(const Key('tutor-tab-guided')), findsOneWidget);
        expect(find.byKey(const Key('tutor-tab-quiz')), findsOneWidget);
        expect(find.byKey(const Key('tutor-tab-mistakes')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 3) Mount PaperWorkbenchPage (desktop-only)
        await tester.tap(find.byKey(const Key('nav-cap-paper')));
        await tester.pumpAndSettle();
        expect(find.byType(PaperWorkbenchPage), findsOneWidget);
        expect(find.byKey(const Key('paper-tab-search')), findsOneWidget);
        expect(find.byKey(const Key('paper-tab-library')), findsOneWidget);
        expect(find.byKey(const Key('paper-tab-writing')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 4) Mount Memory/KB Hub and toggle between LearnerProfilePanel & KbPackPanel
        await tester.tap(find.byKey(const Key('nav-cap-memory')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('memory-kb-hub')), findsOneWidget);
        expect(find.byType(LearnerProfilePanel), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(const Key('memory-hub-tab-kb')));
        await tester.pumpAndSettle();
        expect(find.byType(KbPackPanel), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'onAskAi from ReadingPage switches back to Chat and prefills composer input',
      (WidgetTester tester) async {
        final ReadingService readingService = ReadingService(db);
        readingService.addDocument(
          title: '植物生理学第3章',
          courseTag: '植物生理学',
          body: '# 第一节 光反应\n**光合磷酸化**：叶绿体利用光能合成 ATP 的过程。',
        );

        await _pumpShell(
          tester,
          size: const Size(1280, 800),
          profile: AppPlatformProfile.desktop,
          db: db,
        );

        await tester.tap(find.byKey(const Key('nav-cap-reading')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('reading-desktop-split')), findsOneWidget);
        expect(find.byKey(const Key('reading-ask-ai-btn')), findsOneWidget);

        await tester.tap(find.byKey(const Key('reading-ask-ai-btn')));
        await tester.pumpAndSettle();

        expect(find.byType(ChatPage), findsOneWidget);
        expect(find.byType(ReadingPage), findsNothing);
        final String prefilled = _composerText(tester);
        expect(prefilled, contains('植物生理学第3章'));
        expect(prefilled, contains('光合磷酸化'));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'onAskAi from TutorPage switches back to Chat and prefills composer input',
      (WidgetTester tester) async {
        await _pumpShell(
          tester,
          size: const Size(1280, 800),
          profile: AppPlatformProfile.desktop,
          db: db,
        );

        await tester.tap(find.byKey(const Key('nav-cap-tutor')));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('tutor-guided-topic')),
          '线性代数特征值',
        );
        await tester.enterText(
          find.byKey(const Key('tutor-guided-question')),
          '如何判断实对称矩阵是否正定？',
        );
        await tester.tap(find.byKey(const Key('tutor-guided-start')));
        await tester.pumpAndSettle();

        final Finder askBtn = find.byKey(const Key('tutor-guided-ask-ai'));
        await tester.ensureVisible(askBtn);
        await tester.tap(askBtn);
        await tester.pumpAndSettle();

        expect(find.byType(ChatPage), findsOneWidget);
        expect(find.byType(TutorPage), findsNothing);
        final String prefilled = _composerText(tester);
        expect(prefilled, contains('线性代数特征值'));
        expect(prefilled, contains('如何判断实对称矩阵是否正定？'));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Wave 3 HomeShell Mobile Platform Tiering (400x800)', () {
    late PersonalDatabase db;

    setUp(() {
      db = PersonalDatabase.openInMemory();
    });

    tearDown(() {
      db.close();
    });

    testWidgets(
      'mobile drawer shows Reading, Tutor, Memory/KB and strictly hides Paper Workbench',
      (WidgetTester tester) async {
        await _pumpShell(
          tester,
          size: const Size(400, 800),
          profile: AppPlatformProfile.mobile,
          db: db,
        );

        // Open phone drawer
        await tester.tap(find.byKey(const Key('sidebar-toggle')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('nav-drawer')), findsOneWidget);

        expect(find.byKey(const Key('nav-cap-reading')), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-tutor')), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-memory')), findsOneWidget);
        expect(
          find.byKey(const Key('nav-cap-paper')),
          findsNothing,
          reason: 'Paper Workbench is desktop-only and must be hidden on mobile',
        );
        expect(find.text(CapabilityS.paperWorkbenchTitle), findsNothing);

        // Navigate to lightweight ReadingPage
        await tester.tap(find.byKey(const Key('nav-cap-reading')));
        await tester.pumpAndSettle();
        expect(find.byType(ReadingPage), findsOneWidget);
        expect(tester.widget<ReadingPage>(find.byType(ReadingPage)).isDesktop, isFalse);
        expect(find.byKey(const Key('sidebar-toggle')), findsOneWidget);
        expect(find.byKey(const Key('phone-settings')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Open drawer and navigate to lightweight TutorPage
        await tester.tap(find.byKey(const Key('sidebar-toggle')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('nav-cap-tutor')));
        await tester.pumpAndSettle();
        expect(find.byType(TutorPage), findsOneWidget);
        expect(tester.widget<TutorPage>(find.byType(TutorPage)).isDesktop, isFalse);
        expect(find.byKey(const Key('tutor-tab-guided')), findsNothing);
        expect(find.byKey(const Key('tutor-mobile-hint')), findsOneWidget);
        expect(find.byKey(const Key('tutor-mobile-tab-review')), findsOneWidget);
        expect(find.byKey(const Key('tutor-mobile-tab-quiz')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Open drawer and navigate to Memory/KB Hub on mobile
        await tester.tap(find.byKey(const Key('sidebar-toggle')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('nav-cap-memory')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('memory-kb-hub')), findsOneWidget);
        expect(find.byKey(const Key('sidebar-toggle')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Wave 3 Brand Gating & Three-Theme Matrix', () {
    late PersonalDatabase db;

    setUp(() {
      db = PersonalDatabase.openInMemory();
    });

    tearDown(() {
      db.close();
    });

    testWidgets(
      'generic brand with enableCampusAdapter=false hides school portal entries while keeping workbenches',
      (WidgetTester tester) async {
        final AppBrandConfig genericBrand =
            AppBrandConfig.fromProfile(SchoolProfile.generic);
        await _pumpShell(
          tester,
          size: const Size(1280, 800),
          profile: AppPlatformProfile.desktop,
          db: db,
          brandConfig: genericBrand,
        );

        expect(find.byKey(const Key('nav-cap-reading')), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-tutor')), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-paper')), findsOneWidget);
        expect(find.byKey(const Key('nav-cap-memory')), findsOneWidget);
        expect(find.text('教务门户'), findsNothing);
        expect(find.text('我的课表'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    for (final AppThemeId theme in AppThemeId.values) {
      testWidgets(
        '${theme.label}: desktop & mobile workbenches render with zero overflow',
        (WidgetTester tester) async {
          // Desktop pass
          await _pumpShell(
            tester,
            size: const Size(1280, 800),
            profile: AppPlatformProfile.desktop,
            db: db,
            theme: theme,
          );
          for (final Key navKey in const <Key>[
            Key('nav-cap-reading'),
            Key('nav-cap-tutor'),
            Key('nav-cap-paper'),
            Key('nav-cap-memory'),
          ]) {
            await tester.tap(find.byKey(navKey));
            await tester.pumpAndSettle();
            expect(
              tester.takeException(),
              isNull,
              reason: '${theme.label} desktop $navKey threw an exception',
            );
          }

          // Mobile pass
          await _pumpShell(
            tester,
            size: const Size(400, 800),
            profile: AppPlatformProfile.mobile,
            db: db,
            theme: theme,
          );
          for (final Key navKey in const <Key>[
            Key('nav-cap-reading'),
            Key('nav-cap-tutor'),
            Key('nav-cap-memory'),
          ]) {
            await tester.tap(find.byKey(const Key('sidebar-toggle')));
            await tester.pumpAndSettle();
            await tester.tap(find.byKey(navKey));
            await tester.pumpAndSettle();
            expect(
              tester.takeException(),
              isNull,
              reason: '${theme.label} mobile $navKey threw an exception',
            );
          }
        },
      );
    }
  });
}
