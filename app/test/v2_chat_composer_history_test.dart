// v2 对话页双层悬浮输入卡、多会话历史持久化、newChatSignal 与顶栏脉冲态测试。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/chat/chat_page.dart';
import 'package:yunong/src/chat/chat_top_bar.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/chat_session_store.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/provider_store.dart';
import 'package:yunong/src/core/secret_service.dart';
import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/ui/markdown_view.dart';
import 'package:yunong/src/ui/motion.dart';

import 'support/test_window.dart';

class _ReadySecretBackend implements SecretBackend {
  @override
  Map<String, dynamic> getSecret({required String key, required String dbPath}) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': true, 'masked': 'sk-****9999'},
      };

  @override
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  }) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': true, 'masked': 'sk-****9999'},
      };

  @override
  Map<String, dynamic> deleteSecret({required String key, required String dbPath}) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'deleted': true},
      };
}

class _StubChatBackend implements ChatBackend {
  _StubChatBackend({this.manualStream = false});

  static const String _replyPrefix = '助手回复：';
  final bool manualStream;
  final List<int> cancelledHandles = <int>[];
  bool Function(String chunkJson)? lastEmitter;
  int _nextHandle = 1;

  @override
  int start(String requestJson, bool Function(String chunkJson) onChunk) {
    final int handle = _nextHandle++;
    lastEmitter = onChunk;
    if (!manualStream) {
      final Map<String, dynamic> decoded =
          jsonDecode(requestJson) as Map<String, dynamic>;
      final List<dynamic> messages =
          decoded['messages'] as List<dynamic>? ?? const <dynamic>[];
      final String lastUser = messages.isEmpty
          ? ''
          : ((messages.last as Map<String, dynamic>)['content'] as String? ?? '');
      onChunk(jsonEncode(<String, dynamic>{
        'type': 'delta',
        'text': '$_replyPrefix$lastUser',
      }));
      onChunk(jsonEncode(<String, dynamic>{
        'type': 'done',
        'finish': 'stop',
      }));
    }
    return handle;
  }

  @override
  void cancel(int handle) {
    cancelledHandles.add(handle);
  }
}

void main() {
  group('1. Dual-tier floating composer layout & typing isolation', () {
    testWidgets(
      '1280x800 desktop: input sits above utility toolbar, zero overflow, typing causes 0 rebuilds',
      (WidgetTester tester) async {
        setTestWindow(tester, 1280, 800);
        final ProviderStore providers = ProviderStore(store: MemorySettingsStore());
        await providers.selectPreset(ProviderPreset.deepseek);
        addTearDown(providers.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChatPage(
                service: ChatService(backend: _StubChatBackend()),
                secretService: SecretService(
                  backend: _ReadySecretBackend(),
                  dbPath: '',
                ),
                providerStore: providers,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);

        // Verify Tier 1 (input) sits cleanly ABOVE Tier 2 (model selector + local search + send)
        final Rect composerRect = tester.getRect(find.byKey(const Key('composer')));
        final Rect inputRect = tester.getRect(find.byKey(const Key('composer-input')));
        final Rect modelRect =
            tester.getRect(find.byKey(const Key('model-selector-button')));
        final Rect localSearchRect =
            tester.getRect(find.byKey(const Key('composer-local-search')));
        final Rect sendRect = tester.getRect(find.byKey(const Key('send-button')));

        expect(composerRect.width, lessThanOrEqualTo(760.5));
        expect(inputRect.bottom, lessThanOrEqualTo(modelRect.top + 1));
        expect(inputRect.bottom, lessThanOrEqualTo(localSearchRect.top + 1));
        expect(inputRect.bottom, lessThanOrEqualTo(sendRect.top + 1));
        expect(find.text(UiS.shortcutSendHint), findsOneWidget);

        // Send a message so both ChatTopBar and a message bubble exist
        await tester.enterText(find.byKey(const Key('composer-input')), '第一句测试');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pumpAndSettle();
        expect(find.byType(LiteMarkdownView), findsOneWidget);

        int topBarRebuilds = 0;
        int bubbleRebuilds = 0;
        final void Function(Element, bool)? prevHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (Element element, bool builtOnce) {
          if (element.widget is ChatTopBar) {
            topBarRebuilds += 1;
          } else if (element.widget is LiteMarkdownView) {
            bubbleRebuilds += 1;
          }
          prevHook?.call(element, builtOnce);
        };
        addTearDown(() => debugOnRebuildDirtyWidget = prevHook);

        await tester.enterText(find.byKey(const Key('composer-input')), '输入');
        await tester.pump();
        await tester.enterText(find.byKey(const Key('composer-input')), '输入测试内容');
        await tester.pump();

        expect(topBarRebuilds, 0, reason: 'Typing must not rebuild ChatTopBar');
        expect(bubbleRebuilds, 0, reason: 'Typing must not rebuild message bubbles');
      },
    );

    testWidgets(
      '360x800 mobile: dual-tier layout renders with zero overflow and toggles local search',
      (WidgetTester tester) async {
        setTestWindow(tester, 360, 800);
        final ProviderStore providers = ProviderStore(store: MemorySettingsStore());
        await providers.selectPreset(ProviderPreset.deepseek);
        addTearDown(providers.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChatPage(
                service: ChatService(backend: _StubChatBackend()),
                secretService: SecretService(
                  backend: _ReadySecretBackend(),
                  dbPath: '',
                ),
                providerStore: providers,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final Rect inputRect = tester.getRect(find.byKey(const Key('composer-input')));
        final Rect modelRect =
            tester.getRect(find.byKey(const Key('model-selector-button')));
        final Rect localSearchRect =
            tester.getRect(find.byKey(const Key('composer-local-search')));
        final Rect sendRect = tester.getRect(find.byKey(const Key('send-button')));

        expect(inputRect.bottom, lessThanOrEqualTo(modelRect.top + 1));
        expect(inputRect.bottom, lessThanOrEqualTo(localSearchRect.top + 1));
        expect(inputRect.bottom, lessThanOrEqualTo(sendRect.top + 1));
        expect(find.text(UiS.shortcutSendHint), findsNothing);

        // Local search toggle opens the local search panel
        await tester.tap(find.byKey(const Key('composer-local-search')));
        await tester.pumpAndSettle();
        expect(find.textContaining('本地资料'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('2. Multi-session persistence & history sheet', () {
    late PersonalDatabase db;
    late ChatSessionStore sessionStore;

    setUp(() {
      db = PersonalDatabase.openInMemory();
      sessionStore = ChatSessionStore(database: db);
    });

    tearDown(() {
      sessionStore.dispose();
      db.close();
    });

    testWidgets(
      'persists exchange to PersonalDatabase, switches via history sheet, and deletes session',
      (WidgetTester tester) async {
        setTestWindow(tester, 1280, 800);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChatPage(
                service: ChatService(backend: _StubChatBackend()),
                secretService: SecretService(
                  backend: _ReadySecretBackend(),
                  dbPath: '',
                ),
                sessionStore: sessionStore,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) Send first conversation exchange
        await tester.enterText(
          find.byKey(const Key('composer-input')),
          '微积分中值定理怎么理解？',
        );
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pumpAndSettle();

        expect(find.text('微积分中值定理怎么理解？'), findsOneWidget);
        expect(find.textContaining('助手回复：微积分中值定理怎么理解？'), findsOneWidget);

        // Verify persisted in PersonalDatabase
        expect(sessionStore.sessions, hasLength(1));
        final String firstSessionId = sessionStore.sessions.single.id;
        final List<MessageRecord> savedFirst = db.listMessages(firstSessionId);
        expect(savedFirst, hasLength(2));
        expect(savedFirst[0].role, 'user');
        expect(savedFirst[0].content, '微积分中值定理怎么理解？');
        expect(savedFirst[1].role, 'assistant');
        expect(savedFirst[1].content, '助手回复：微积分中值定理怎么理解？');

        // 2) Start a new chat via top bar button -> returns to empty state, old session preserved
        await tester.tap(find.byKey(const Key('chat-new-session')));
        await tester.pumpAndSettle();
        expect(find.text(ChatS.emptyHeadline), findsOneWidget);
        expect(find.text('微积分中值定理怎么理解？'), findsNothing);
        expect(sessionStore.sessions, hasLength(1));

        // 3) Send a second conversation exchange
        await tester.enterText(
          find.byKey(const Key('composer-input')),
          '光合作用暗反应步骤',
        );
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pumpAndSettle();
        expect(sessionStore.sessions, hasLength(2));

        // 4) Open history sheet and tap the first session to restore its messages
        await tester.tap(find.byKey(const Key('chat-history-button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-history-sheet')), findsOneWidget);
        expect(find.text('微积分中值定理怎么理解？'), findsOneWidget);

        await tester.tap(find.text('微积分中值定理怎么理解？'));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-history-sheet')), findsNothing);
        expect(find.text('微积分中值定理怎么理解？'), findsOneWidget);
        expect(find.textContaining('助手回复：微积分中值定理怎么理解？'), findsOneWidget);
        expect(find.text('光合作用暗反应步骤'), findsNothing);

        // 5) Re-open history sheet and delete the first session
        await tester.tap(find.byKey(const Key('chat-history-button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(Key('delete-session-$firstSessionId')));
        await tester.pumpAndSettle();

        expect(sessionStore.sessions, hasLength(1));
        expect(
          sessionStore.sessions.any((SessionRecord s) => s.id == firstSessionId),
          isFalse,
        );
        expect(db.listMessages(firstSessionId), isEmpty);
      },
    );
  });

  group('3. newChatSignal triggers a clean new conversation', () {
    testWidgets(
      'incrementing newChatSignal cancels active stream and resets to empty state',
      (WidgetTester tester) async {
        setTestWindow(tester, 1280, 800);
        final PersonalDatabase db = PersonalDatabase.openInMemory();
        final ChatSessionStore store = ChatSessionStore(database: db);
        final ValueNotifier<int> newChatSignal = ValueNotifier<int>(0);
        final _StubChatBackend backend = _StubChatBackend(manualStream: true);
        addTearDown(() {
          newChatSignal.dispose();
          store.dispose();
          db.close();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChatPage(
                service: ChatService(backend: backend),
                secretService: SecretService(
                  backend: _ReadySecretBackend(),
                  dbPath: '',
                ),
                sessionStore: store,
                newChatSignal: newChatSignal,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Start a streaming conversation
        await tester.enterText(find.byKey(const Key('composer-input')), '外部新建信号测试');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pump();
        backend.lastEmitter?.call(jsonEncode(<String, dynamic>{
          'type': 'delta',
          'text': '流式输出中…',
        }));
        await tester.pump();
        expect(find.text('流式输出中…'), findsOneWidget);

        // Trigger external newChatSignal
        newChatSignal.value += 1;
        await tester.pumpAndSettle();

        expect(backend.cancelledHandles, isNotEmpty);
        expect(find.text(ChatS.emptyHeadline), findsOneWidget);
        expect(find.text('流式输出中…'), findsNothing);
        expect(store.activeSessionId, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('4. ChatTopBar pulsing status dot during streaming vs idle', () {
    testWidgets(
      'ChatTopBar passes streaming flag to PulsingStatusDot',
      (WidgetTester tester) async {
        Widget buildBar({required bool streaming}) {
          return MaterialApp(
            home: Scaffold(
              body: ChatTopBar(
                channel: 'byok',
                onChannelChanged: (_) {},
                statusLabel: streaming ? ChatS.statusStreaming : ChatS.statusReady,
                searchLabel: '',
                keyLabel: 'sk-****1234',
                keyDegraded: false,
                signedIn: false,
                accountLabel: '',
                onLocalSearch: () {},
                onMemory: () {},
                onDiagnostics: () {},
                onInfo: () {},
                onClearConversation: () {},
                streaming: streaming,
                onNewChat: () {},
                onHistory: () {},
              ),
            ),
          );
        }

        await tester.pumpWidget(buildBar(streaming: false));
        await tester.pump();
        PulsingStatusDot dot =
            tester.widget<PulsingStatusDot>(find.byType(PulsingStatusDot));
        expect(dot.pulsing, isFalse);

        await tester.pumpWidget(buildBar(streaming: true));
        await tester.pump(const Duration(milliseconds: 100));
        dot = tester.widget<PulsingStatusDot>(find.byType(PulsingStatusDot));
        expect(dot.pulsing, isTrue);

        // Switch back to idle cleanly stops repeating ticker
        await tester.pumpWidget(buildBar(streaming: false));
        await tester.pumpAndSettle();
        dot = tester.widget<PulsingStatusDot>(find.byType(PulsingStatusDot));
        expect(dot.pulsing, isFalse);
      },
    );

    testWidgets(
      'ChatPage drives ChatTopBar pulsing dot live while streaming',
      (WidgetTester tester) async {
        setTestWindow(tester, 1280, 800);
        final _StubChatBackend backend = _StubChatBackend(manualStream: true);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChatPage(
                service: ChatService(backend: backend),
                secretService: SecretService(
                  backend: _ReadySecretBackend(),
                  dbPath: '',
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          tester.widget<PulsingStatusDot>(find.byType(PulsingStatusDot)).pulsing,
          isFalse,
        );

        await tester.enterText(find.byKey(const Key('composer-input')), '脉冲状态验证');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pump();

        expect(
          tester.widget<PulsingStatusDot>(find.byType(PulsingStatusDot)).pulsing,
          isTrue,
        );
        expect(find.byKey(const Key('stop-button')), findsOneWidget);

        backend.lastEmitter?.call(jsonEncode(<String, dynamic>{
          'type': 'delta',
          'text': '完成',
        }));
        backend.lastEmitter?.call(jsonEncode(<String, dynamic>{
          'type': 'done',
          'finish': 'stop',
        }));
        await tester.pumpAndSettle();

        expect(
          tester.widget<PulsingStatusDot>(find.byType(PulsingStatusDot)).pulsing,
          isFalse,
        );
        expect(find.byKey(const Key('send-button')), findsOneWidget);
      },
    );
  });
}
