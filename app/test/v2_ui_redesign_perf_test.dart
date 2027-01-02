// v2 UI 重构与性能测试：
// 1. ThemeController 默认跟随系统 + 零毛玻璃 + ThemeData 实例缓存 + 持久化；
// 2. HomeShell 懒挂载非对话页并在 Chat ↔ Reading ↔ Tutor 切换间保持 State 不重建；
// 3. ChatPage 打字零整页 setState（ChatTopBar 与既有消息气泡 0 次重建）；
// 4. ChatPage 流式 delta 32ms 合并刷屏、零丢字、完整渲染 LiteMarkdownView；
// 5. SettingsPage 外观模式切换条（跟随系统 / 浅色 / 深色）实时驱动 ThemeController。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/main.dart';
import 'package:yunong/src/capabilities/capability_registry.dart';
import 'package:yunong/src/capabilities/reading/reading_page.dart';
import 'package:yunong/src/capabilities/tutor/tutor_page.dart';
import 'package:yunong/src/chat/chat_page.dart';
import 'package:yunong/src/chat/chat_top_bar.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/secret_service.dart';
import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/settings/settings_page.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/theme/yunong_tokens.dart';
import 'package:yunong/src/ui/markdown_view.dart';

import 'support/test_window.dart';

class _ReadySecretBackend implements SecretBackend {
  @override
  Map<String, dynamic> getSecret({required String key, required String dbPath}) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': true, 'masked': 'sk-****1234'},
      };

  @override
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  }) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': true, 'masked': 'sk-****1234'},
      };

  @override
  Map<String, dynamic> deleteSecret({required String key, required String dbPath}) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'deleted': true},
      };
}

class _ControlledChatBackend implements ChatBackend {
  _ControlledChatBackend({this.onStart});

  final void Function(bool Function(String chunkJson) emit)? onStart;

  @override
  int start(String requestJson, bool Function(String chunkJson) onChunk) {
    if (onStart != null) {
      onStart!(onChunk);
    } else {
      onChunk(jsonEncode(<String, dynamic>{'type': 'delta', 'text': '初始回复'}));
      onChunk(jsonEncode(<String, dynamic>{'type': 'done', 'finish': 'stop'}));
    }
    return 1;
  }

  @override
  void cancel(int handle) {}
}

void main() {
  group('1. ThemeController defaults, caching & persistence', () {
    test('defaults to ThemeMode.system + GlassMode.off and caches ThemeData instances', () async {
      final MemorySettingsStore store = MemorySettingsStore();
      final ThemeController controller = ThemeController(store: store);

      expect(controller.themeMode, ThemeMode.system);
      expect(controller.glassMode, GlassMode.off);
      expect(controller.themeId, AppThemeId.minimalBlack);

      // Identical ThemeData instance returned on repeat calls (zero recomputation)
      final ThemeData light1 = controller.theme(Brightness.light);
      final ThemeData light2 = controller.theme(Brightness.light);
      final ThemeData dark1 = controller.theme(Brightness.dark);
      final ThemeData dark2 = controller.theme(Brightness.dark);
      expect(identical(light1, light2), isTrue);
      expect(identical(dark1, dark2), isTrue);
      expect(identical(light1, dark1), isFalse);

      // Switch through dark -> light -> system and verify persistence
      await controller.setThemeMode(ThemeMode.dark);
      expect(controller.themeMode, ThemeMode.dark);
      expect(await store.get(SettingsKeys.themeMode), 'dark');

      await controller.setThemeMode(ThemeMode.light);
      expect(controller.themeMode, ThemeMode.light);
      expect(await store.get(SettingsKeys.themeMode), 'light');

      // Reload into a fresh controller
      final ThemeController restored = ThemeController(store: store);
      await restored.load();
      expect(restored.themeMode, ThemeMode.light);

      await controller.setThemeMode(ThemeMode.system);
      expect(controller.themeMode, ThemeMode.system);
      expect(await store.get(SettingsKeys.themeMode), 'system');

      controller.dispose();
      restored.dispose();
    });
  });

  group('2. HomeShell lazy-mounted persistent pane cache', () {
    late PersonalDatabase db;

    setUp(() {
      db = PersonalDatabase.openInMemory();
    });

    tearDown(() {
      db.close();
    });

    testWidgets(
      'lazily mounts Reading & Tutor on demand and preserves State across switches',
      (WidgetTester tester) async {
        setTestWindow(tester, 1280, 800);
        await tester.pumpWidget(
          YunongApp(
            themeController: ThemeController(store: MemorySettingsStore()),
            platformProfileOverride: AppPlatformProfile.desktop,
            databaseOverride: db,
          ),
        );
        await tester.pumpAndSettle();

        // Initially only Chat is mounted; Reading and Tutor are NOT even offstage
        expect(find.byType(ChatPage), findsOneWidget);
        expect(find.byType(ReadingPage, skipOffstage: false), findsNothing);
        expect(find.byType(TutorPage, skipOffstage: false), findsNothing);

        final State chatStateInitial = tester.state(find.byType(ChatPage));

        // 1) Switch to Reading -> Reading lazily mounts
        await tester.tap(find.byKey(const Key('nav-cap-reading')));
        await tester.pumpAndSettle();
        expect(find.byType(ReadingPage), findsOneWidget);
        final State readingStateFirst = tester.state(find.byType(ReadingPage));

        // 2) Switch to Tutor -> Tutor lazily mounts; Reading stays cached offstage
        await tester.tap(find.byKey(const Key('nav-cap-tutor')));
        await tester.pumpAndSettle();
        expect(find.byType(TutorPage), findsOneWidget);
        expect(find.byType(ReadingPage, skipOffstage: false), findsOneWidget);
        final State tutorStateFirst = tester.state(find.byType(TutorPage));

        // 3) Enter text in Tutor guided input to verify State survives tab switch
        await tester.enterText(
          find.byKey(const Key('tutor-guided-topic')),
          '热力学第二定律',
        );
        await tester.pump();

        // 4) Switch back to Chat, then Reading, then Tutor -> all States are IDENTICAL!
        await tester.tap(find.text(UiS.navChat));
        await tester.pumpAndSettle();
        expect(identical(tester.state(find.byType(ChatPage)), chatStateInitial), isTrue);

        await tester.tap(find.byKey(const Key('nav-cap-reading')));
        await tester.pumpAndSettle();
        expect(identical(tester.state(find.byType(ReadingPage)), readingStateFirst), isTrue);

        await tester.tap(find.byKey(const Key('nav-cap-tutor')));
        await tester.pumpAndSettle();
        expect(identical(tester.state(find.byType(TutorPage)), tutorStateFirst), isTrue);

        // Input state in Tutor is completely preserved!
        final TextField topicField = tester.widget<TextField>(
          find.byKey(const Key('tutor-guided-topic')),
        );
        expect(topicField.controller?.text, '热力学第二定律');
      },
    );
  });

  group('3. ChatPage typing isolation & streaming coalescing', () {
    testWidgets(
      'typing in composer-input does NOT rebuild ChatTopBar or message bubbles',
      (WidgetTester tester) async {
        setTestWindow(tester, 1280, 800);
        final _ControlledChatBackend backend = _ControlledChatBackend();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChatPage(
                service: ChatService(backend: backend),
                secretService: SecretService(backend: _ReadySecretBackend(), dbPath: ''),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Send one message so both ChatTopBar and message bubbles exist in the tree
        await tester.enterText(find.byKey(const Key('composer-input')), '你好');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pumpAndSettle();
        expect(find.byType(LiteMarkdownView), findsOneWidget);

        int topBarRebuilds = 0;
        int markdownRebuilds = 0;
        final void Function(Element, bool)? prevHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (Element element, bool builtOnce) {
          if (element.widget is ChatTopBar) {
            topBarRebuilds += 1;
          } else if (element.widget is LiteMarkdownView) {
            markdownRebuilds += 1;
          }
          prevHook?.call(element, builtOnce);
        };
        addTearDown(() => debugOnRebuildDirtyWidget = prevHook);

        // Type several incremental updates into composer-input
        await tester.enterText(find.byKey(const Key('composer-input')), 'a');
        await tester.pump();
        await tester.enterText(find.byKey(const Key('composer-input')), 'ab');
        await tester.pump();
        await tester.enterText(find.byKey(const Key('composer-input')), 'abc def');
        await tester.pump();

        expect(topBarRebuilds, 0, reason: 'Typing must not rebuild ChatTopBar');
        expect(markdownRebuilds, 0, reason: 'Typing must not rebuild message bubbles');
      },
    );

    testWidgets(
      'streaming deltas coalesce cleanly without losing chunks and render Markdown',
      (WidgetTester tester) async {
        setTestWindow(tester, 1280, 800);
        late bool Function(String) emitChunk;
        final _ControlledChatBackend backend = _ControlledChatBackend(
          onStart: (bool Function(String) onChunk) {
            emitChunk = onChunk;
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChatPage(
                service: ChatService(backend: backend),
                secretService: SecretService(backend: _ReadySecretBackend(), dbPath: ''),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(find.byKey(const Key('composer-input')), '展示 Markdown');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pump();

        int markdownRebuilds = 0;
        int topBarRebuildsDuringDeltas = 0;
        final void Function(Element, bool)? prevHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (Element element, bool builtOnce) {
          if (element.widget is LiteMarkdownView) {
            markdownRebuilds += 1;
          } else if (element.widget is ChatTopBar) {
            topBarRebuildsDuringDeltas += 1;
          }
          prevHook?.call(element, builtOnce);
        };
        addTearDown(() => debugOnRebuildDirtyWidget = prevHook);

        // Emit 8 rapid chunks within a single coalescing window (< 32ms)
        const List<String> chunks = <String>[
          '# 核心结论\n\n',
          '请重点关注 ',
          '**光合磷酸化**',
          ' 的过程：\n\n',
          '```dart\n',
          'void main() {\n',
          '  print("ok");\n',
          '}\n```',
        ];
        for (final String chunk in chunks) {
          emitChunk(jsonEncode(<String, dynamic>{'type': 'delta', 'text': chunk}));
        }

        // Advance past the 32ms coalescing window -> all 8 chunks flush in ONE rebuild!
        await tester.pump(const Duration(milliseconds: 40));

        expect(
          markdownRebuilds,
          lessThan(chunks.length),
          reason: 'Rapid deltas must coalesce instead of rebuilding per token',
        );
        expect(
          topBarRebuildsDuringDeltas,
          0,
          reason: 'Streaming deltas must not trigger full-page rebuild of ChatTopBar',
        );

        // Finish stream
        emitChunk(jsonEncode(<String, dynamic>{'type': 'done', 'finish': 'stop'}));
        await tester.pumpAndSettle();

        // Verify zero chunks lost & full Markdown rendering via LiteMarkdownView
        final LiteMarkdownView mdView =
            tester.widget<LiteMarkdownView>(find.byType(LiteMarkdownView));
        expect(mdView.data, chunks.join());
        expect(find.text('核心结论'), findsOneWidget);
        expect(find.textContaining('光合磷酸化', findRichText: true), findsWidgets);
        expect(find.text('dart'), findsOneWidget);
        expect(find.textContaining('print("ok");'), findsOneWidget);
      },
    );
  });

  group('4. SettingsPage appearance mode switcher & ThemeController sync', () {
    testWidgets(
      'renders system/light/dark segmented control and switches ThemeMode immediately',
      (WidgetTester tester) async {
        setTestWindow(tester, 1000, 900);
        final MemorySettingsStore store = MemorySettingsStore();
        final ThemeController controller = ThemeController(store: store);

        await tester.pumpWidget(
          ListenableBuilder(
            listenable: controller,
            builder: (BuildContext context, Widget? _) {
              return MaterialApp(
                theme: controller.theme(Brightness.light),
                darkTheme: controller.theme(Brightness.dark),
                themeMode: controller.themeMode,
                home: SettingsPage(controller: controller),
              );
            },
          ),
        );
        await tester.pumpAndSettle();

        expect(controller.themeMode, ThemeMode.system);

        // Scroll to Appearance section
        await tester.scrollUntilVisible(
          find.byKey(const Key('theme-mode-dark')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.byKey(const Key('theme-mode-system')), findsOneWidget);
        expect(find.byKey(const Key('theme-mode-light')), findsOneWidget);
        expect(find.byKey(const Key('theme-mode-dark')), findsOneWidget);
        expect(find.text(ThemeS.modeSystem), findsOneWidget);
        expect(find.text(ThemeS.modeLight), findsOneWidget);
        expect(find.text(ThemeS.modeDark), findsOneWidget);

        // Tap Dark -> immediate ThemeMode.dark + dark brightness
        await tester.tap(find.byKey(const Key('theme-mode-dark')));
        await tester.pumpAndSettle();
        expect(controller.themeMode, ThemeMode.dark);
        expect(await store.get(SettingsKeys.themeMode), 'dark');
        expect(
          Theme.of(tester.element(find.byType(SettingsPage))).brightness,
          Brightness.dark,
        );

        // Tap Light -> immediate ThemeMode.light + light brightness
        await tester.tap(find.byKey(const Key('theme-mode-light')));
        await tester.pumpAndSettle();
        expect(controller.themeMode, ThemeMode.light);
        expect(await store.get(SettingsKeys.themeMode), 'light');
        expect(
          Theme.of(tester.element(find.byType(SettingsPage))).brightness,
          Brightness.light,
        );

        // Tap System -> ThemeMode.system
        await tester.tap(find.byKey(const Key('theme-mode-system')));
        await tester.pumpAndSettle();
        expect(controller.themeMode, ThemeMode.system);
        expect(await store.get(SettingsKeys.themeMode), 'system');

        expect(tester.takeException(), isNull);
        controller.dispose();
      },
    );
  });
}
