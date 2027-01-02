// P1 Feature Closure Regression Tests:
// 1. Built-in `kb_search` tool in ToolRegistry + DartChatBackend multi-round turn
// 2. Unified AccountAuthDialog from ChatPage ModelSelector ("套餐通道")
// 3. KbPackPanel signed-out quick Login/Register CTA

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:yunong/src/chat/chat_page.dart';
import 'package:yunong/src/chat/chat_settings_section.dart';
import 'package:yunong/src/core/auth_service.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/kb/kb_crypto.dart';
import 'package:yunong/src/core/kb/kb_engine.dart';
import 'package:yunong/src/core/kb/kb_models.dart';
import 'package:yunong/src/core/model/model_client.dart';
import 'package:yunong/src/core/secret_service.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';
import 'package:yunong/src/core/timetable_service.dart';
import 'package:yunong/src/core/turn/tool_registry.dart';
import 'package:yunong/src/core/turn/turn_engine.dart';
import 'package:yunong/src/l10n/memory_kb_strings.dart';
import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/memory/kb_pack_panel.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/theme/themes.dart';

Uint8List _testDek() =>
    Uint8List.fromList(List<int>.generate(32, (int i) => (i * 13 + 7) & 0xff));

Future<KbPackEngine> _createUnlockedEngine(
  Directory tmpDir, {
  required DateTime Function() clock,
  required DateTime leaseExpiresAt,
}) async {
  final PersonalDatabase db =
      PersonalDatabase.open('${tmpDir.path}${Platform.pathSeparator}personal.db');
  addTearDown(db.close);
  final InMemorySecureStorageClient storage = InMemorySecureStorageClient();
  final KbPackEngine engine = KbPackEngine(
    personalDb: db,
    secureStorage: storage,
    kbDir: '${tmpDir.path}${Platform.pathSeparator}kb',
    clock: clock,
  );
  addTearDown(engine.dispose);

  final Ed25519 ed = Ed25519();
  final SimpleKeyPair keyPair = await ed.newKeyPair();
  final SimplePublicKey pubKey = await keyPair.extractPublicKey();
  final String pubB64 = base64Encode(pubKey.bytes);

  const List<KbEntry> entries = <KbEntry>[
    KbEntry(
      entryId: 'agr-1',
      version: 1,
      category: 'agronomy',
      title: '滇型杂交水稻冷害防控',
      content: '云南高原粳稻在孕穗期遇 15℃ 低温应灌深水护苗并增施磷钾肥。',
      sourceRef: 'ynau-rice-ch4',
      tags: '水稻,冷害,高原',
      deleted: false,
      updatedAt: '2026-10-01T00:00:00Z',
    ),
    KbEntry(
      entryId: 'math-1',
      version: 2,
      category: 'math',
      title: 'Cauchy-Schwarz Inequality',
      content: 'For inner product spaces, |<u, v>|^2 <= <u, u><v, v>.',
      sourceRef: 'la-ch2',
      tags: 'math,inequality',
      deleted: false,
      updatedAt: '2026-10-01T00:00:00Z',
    ),
  ];

  final Uint8List canonical = canonicalKbDiffBytes(
    packId: 'ynau-agr',
    fromVersion: 0,
    latestVersion: 2,
    keyVersion: 1,
    entries: entries,
  );
  final Signature sig = await ed.sign(canonical, keyPair: keyPair);

  final KbDiffPayload diff = KbDiffPayload(
    packId: 'ynau-agr',
    fromVersion: 0,
    latestVersion: 2,
    keyVersion: 1,
    entries: entries,
    signature: base64Encode(sig.bytes),
    signingPubkey: pubB64,
  );
  final KbLease lease = KbLease(
    packId: 'ynau-agr',
    keyVersion: 1,
    dekB64: base64Encode(_testDek()),
    leaseExpiresAt: leaseExpiresAt.toUtc(),
    ttlHours: 24,
  );
  await engine.applySignedDiff(
    diff,
    lease: lease,
    pinnedPubkeyB64: pubB64,
    packTitle: '云农农学核心包',
  );
  return engine;
}

class _NoopChatBackend implements ChatBackend {
  @override
  int start(String requestJson, bool Function(String chunkJson) onChunk) => 1;

  @override
  void cancel(int handle) {}
}

class _NoopSecrets implements SecretBackend {
  @override
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  }) =>
      const <String, dynamic>{'ok': true};

  @override
  Map<String, dynamic> getSecret({required String key, required String dbPath}) =>
      const <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': false, 'masked': ''},
      };

  @override
  Map<String, dynamic> deleteSecret({
    required String key,
    required String dbPath,
  }) =>
      const <String, dynamic>{'ok': true};
}

class _FakeAuthAccountApi implements AuthAccountApi {
  @override
  Future<AuthTokens> login({required String email, required String password}) async =>
      const AuthTokens(accessToken: 'acc', refreshToken: 'ref');

  @override
  Future<AuthTokens> register({
    required String email,
    required String password,
    String? inviteCode,
  }) async =>
      const AuthTokens(accessToken: 'acc-reg', refreshToken: 'ref-reg');

  @override
  Future<AuthTokens> refresh({required String refreshToken}) async =>
      const AuthTokens(accessToken: 'acc2', refreshToken: 'ref2');

  @override
  Future<void> logout({required String accessToken}) async {}

  @override
  Future<AccountProfile?> fetchMe({required String accessToken}) async =>
      const AccountProfile(email: 'student@ynau.edu.cn', planActive: false);
}

void main() {
  group('P1 Closure: Built-in kb_search tool & TurnEngine wiring', () {
    test('ToolRegistry executes kb_search on unlocked encrypted KB, validates args, and enforces lease expiry', () async {
      final Directory tmpDir = await Directory.systemTemp.createTemp('p1_kb_tool_');
      addTearDown(() async {
        if (tmpDir.existsSync()) {
          await tmpDir.delete(recursive: true);
        }
      });

      DateTime now = DateTime.utc(2027, 1, 2, 12, 0, 0);
      final KbPackEngine engine = await _createUnlockedEngine(
        tmpDir,
        clock: () => now,
        leaseExpiresAt: now.add(const Duration(hours: 2)),
      );

      final ToolRegistry registry = ToolRegistry.withBuiltins();
      expect(registry.get('kb_search'), isNotNull);

      // 1. Missing engine -> NOT_READY
      final ToolExecutionResult noEngineRes = await registry.execute(
        'kb_search',
        <String, dynamic>{'query': '水稻'},
        ToolExecutionContext(cancelToken: CancelToken()),
      );
      expect(noEngineRes.ok, isFalse);
      expect(noEngineRes.errorCode, 'NOT_READY');

      // 2. Bad args -> BAD_ARGS
      final ToolExecutionResult badRes = await registry.execute(
        'kb_search',
        <String, dynamic>{'query': '   ', 'limit': 99},
        ToolExecutionContext(cancelToken: CancelToken(), kbEngine: engine),
      );
      expect(badRes.ok, isFalse);
      expect(badRes.errorCode, 'BAD_ARGS');

      // 3. CJK search across unlocked packs succeeds
      final ToolExecutionResult okRes = await registry.execute(
        'kb_search',
        <String, dynamic>{'query': '水稻冷害', 'limit': 5},
        ToolExecutionContext(cancelToken: CancelToken(), kbEngine: engine),
      );
      expect(okRes.ok, isTrue);
      final Map<String, dynamic> data = okRes.data! as Map<String, dynamic>;
      final List<dynamic> hits = data['hits'] as List<dynamic>;
      expect(hits, hasLength(1));
      expect((hits.first as Map<String, dynamic>)['pack_id'], 'ynau-agr');
      expect((hits.first as Map<String, dynamic>)['entry_id'], 'agr-1');

      // 4. Scoped pack_id search works
      final ToolExecutionResult scopedRes = await registry.execute(
        'kb_search',
        <String, dynamic>{'query': 'Cauchy-Schwarz', 'pack_id': 'ynau-agr'},
        ToolExecutionContext(cancelToken: CancelToken(), kbEngine: engine),
      );
      expect(scopedRes.ok, isTrue);
      final List<dynamic> mathHits =
          (scopedRes.data! as Map<String, dynamic>)['hits'] as List<dynamic>;
      expect(mathHits, hasLength(1));
      expect((mathHits.first as Map<String, dynamic>)['entry_id'], 'math-1');

      // 5. Lease expiry auto-locks and returns LEASE_EXPIRED
      now = now.add(const Duration(hours: 3));
      final ToolExecutionResult expiredRes = await registry.execute(
        'kb_search',
        <String, dynamic>{'query': '水稻'},
        ToolExecutionContext(cancelToken: CancelToken(), kbEngine: engine),
      );
      expect(expiredRes.ok, isFalse);
      expect(expiredRes.errorCode, 'LEASE_EXPIRED');
    });

    test('DartChatBackend multi-round turn automatically runs kb_search and feeds hits to LLM', () async {
      final Directory tmpDir = await Directory.systemTemp.createTemp('p1_turn_kb_');
      addTearDown(() async {
        if (tmpDir.existsSync()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final DateTime now = DateTime.utc(2027, 1, 2, 12, 0, 0);
      final KbPackEngine engine = await _createUnlockedEngine(
        tmpDir,
        clock: () => now,
        leaseExpiresAt: now.add(const Duration(hours: 24)),
      );

      int round = 0;
      String? seenToolMessage;
      final MockClient mockHttp = MockClient.streaming((http.BaseRequest req, http.ByteStream bodyStream) async {
        round += 1;
        final String reqBody = await bodyStream.bytesToString();
        if (round == 1) {
          // Verify kb_search tool spec is advertised to the model
          expect(reqBody, contains('"name":"kb_search"'));
          final String sse = <String>[
            'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_kb_1","type":"function","function":{"name":"kb_search","arguments":"{\\"query\\":\\"水稻冷害\\"}"}}]}}]}\n\n',
            'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n',
            'data: [DONE]\n\n',
          ].join();
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode(sse)),
            200,
            headers: const <String, String>{'content-type': 'text/event-stream'},
          );
        }
        seenToolMessage = reqBody;
        final String sse2 = <String>[
          'data: {"choices":[{"delta":{"content":"根据本地加密知识包：孕穗期遇15℃低温应灌深水护苗。"}}]}\n\n',
          'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n',
          'data: [DONE]\n\n',
        ].join();
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode(sse2)),
          200,
          headers: const <String, String>{'content-type': 'text/event-stream'},
        );
      });

      final DartChatBackend backend = DartChatBackend(
        modelClient: ModelClient(clientFactory: () => mockHttp),
        kbEngineProvider: () => engine,
        alwaysEnableTools: true,
      );

      final Completer<void> done = Completer<void>();
      final List<ChatEvent> events = <ChatEvent>[];
      final String reqJson = ChatRequestDto(
        channel: ChatChannel.byok,
        model: 'gpt-4o-mini',
        apiKey: 'sk-test-key',
        baseUrl: 'https://api.example.com/v1',
        sessionId: 's-kb-1',
        messages: <ChatTurn>[ChatTurn.user('高原水稻冷害怎么防？')],
      ).toJson();

      backend.start(reqJson, (String chunkJson) {
        final ChatEvent ev = ChatEvent.fromJsonString(chunkJson);
        events.add(ev);
        if (ev.isTerminal && !done.isCompleted) {
          done.complete();
        }
        return true;
      });

      await done.future.timeout(const Duration(seconds: 10));
      expect(round, 2);
      expect(seenToolMessage, isNotNull);
      expect(seenToolMessage, contains('灌深水护苗'));
      expect(
        events.any(
          (ChatEvent e) =>
              e.kind == ChatEventKind.toolCall &&
              e.toolName == 'kb_search' &&
              e.toolCallId == 'call_kb_1',
        ),
        isTrue,
      );
      expect(
        events.any(
          (ChatEvent e) =>
              e.kind == ChatEventKind.toolResult &&
              e.toolCallId == 'call_kb_1' &&
              e.toolOk == true,
        ),
        isTrue,
      );
      expect(
        events.any(
          (ChatEvent e) =>
              e.kind == ChatEventKind.delta &&
              (e.text ?? '').contains('灌深水护苗'),
        ),
        isTrue,
      );
    });
  });

  group('P1 Closure: Unified ChatPage auth dialog & KbPackPanel sign-in CTA', () {
    testWidgets('ChatPage ModelSelector cloud entry opens unified AccountAuthDialog with Login & Register tabs', (WidgetTester tester) async {
      final AuthService auth = AuthService(
        api: _FakeAuthAccountApi(),
        vault: MemoryTokenVault(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.values.first, Brightness.light),
          home: Scaffold(
            body: ChatPage(
              service: ChatService(backend: _NoopChatBackend()),
              secretService: SecretService(backend: _NoopSecrets(), dbPath: '/tmp/p1.db'),
              authService: auth,
              chatSettings: ChatSettingsController(),
              dbPath: '/tmp/p1.db',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('套餐通道'));
      await tester.pumpAndSettle();

      // Unified dual-tab AccountAuthDialog shows both Login and Register tabs.
      expect(find.text(AuthS.dialogTitle), findsOneWidget);
      expect(find.text(AuthS.tabRegister), findsOneWidget);
      expect(find.text(AuthS.advancedServerLabel), findsOneWidget);
    });

    testWidgets('KbPackPanel shows sign-in CTA when signed out and hides when signed in', (WidgetTester tester) async {
      final Directory tmpDir = Directory.systemTemp.createTempSync('p1_kb_panel_');
      addTearDown(() {
        if (tmpDir.existsSync()) {
          tmpDir.deleteSync(recursive: true);
        }
      });
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);
      final KbPackEngine engine = KbPackEngine(
        personalDb: db,
        secureStorage: InMemorySecureStorageClient(),
        kbDir: '${tmpDir.path}${Platform.pathSeparator}kb',
      );
      addTearDown(engine.dispose);
      final KbPackController ctrl = KbPackController(engine: engine);
      addTearDown(ctrl.dispose);

      int signInTaps = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.values.first, Brightness.light),
          home: Scaffold(
            body: KbPackPanel(
              controller: ctrl,
              autoRefresh: false,
              signedIn: false,
              onRequestSignIn: () => signInTaps += 1,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('kb_sign_in_banner')), findsOneWidget);
      expect(find.text(KbPackS.signInToSyncTitle), findsOneWidget);
      await tester.tap(find.byKey(const Key('kb_sign_in_cta')));
      await tester.pumpAndSettle();
      expect(signInTaps, 1);

      // Re-render signed in -> banner disappears.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.values.first, Brightness.light),
          home: Scaffold(
            body: KbPackPanel(
              controller: ctrl,
              autoRefresh: false,
              signedIn: true,
              onRequestSignIn: () => signInTaps += 1,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kb_sign_in_banner')), findsNothing);
    });

    test('Red-Team hardening: icsFileName strips path traversal and illegal path chars', () {
      expect(icsFileName('2026-2027-1'), '云农之窗-课表-2026-2027-1.ics');
      final String sanitized = icsFileName(r'..\..\evil/path:name');
      expect(sanitized.contains('..'), isFalse);
      expect(sanitized.contains('/'), isFalse);
      expect(sanitized.contains(r'\'), isFalse);
      expect(sanitized.endsWith('.ics'), isTrue);
      expect(icsFileName('   '), '云农之窗-课表-timetable.ics');
    });
  });
}
