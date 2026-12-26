import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/kb/kb_crypto.dart';
import 'package:yunong/src/core/kb/kb_engine.dart';
import 'package:yunong/src/core/kb/kb_models.dart';
import 'package:yunong/src/core/kb/kb_sync_client.dart';
import 'package:yunong/src/core/memory/learner_memory_engine.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';
import 'package:yunong/src/l10n/memory_kb_strings.dart';
import 'package:yunong/src/memory/kb_pack_panel.dart';
import 'package:yunong/src/memory/learner_profile_panel.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/theme/themes.dart';

Uint8List _testDek(int seed) =>
    Uint8List.fromList(List<int>.generate(32, (int i) => (seed + i * 19) & 0xff));

Future<KbDiffPayload> _signedTestDiff({
  required KbCrypto crypto,
  required SimpleKeyPair keyPair,
  required String packId,
  required int latestVersion,
  required List<KbEntry> entries,
}) {
  return crypto.signDiffForTest(
    keyPair: keyPair,
    packId: packId,
    fromVersion: 0,
    latestVersion: latestVersion,
    keyVersion: 1,
    entries: entries,
  );
}

Widget _themedScaffold({
  required Widget child,
  Brightness brightness = Brightness.light,
}) {
  final ThemeData themeData = buildTheme(
    AppThemeId.minimalBlack,
    brightness,
  );
  return MaterialApp(
    theme: themeData,
    home: Scaffold(body: child),
  );
}

void main() {
  group('LearnerMemoryEngine L1/L2/L3', () {
    test('manages L1 events, L2 CRUD across all 6 kinds, recordWeakness/recordMastery, L3 consolidation, and prompt context', () {
      DateTime fakeNow = DateTime.utc(2026, 9, 10, 9, 0, 0);
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      final LearnerMemoryEngine engine = LearnerMemoryEngine(
        db,
        clock: () => fakeNow,
      );

      // Initially empty prompt context.
      expect(engine.buildPromptContext(), isEmpty);

      // L1 custom event.
      final int evId = engine.recordEvent('quiz_finished', <String, dynamic>{
        'course': 'Genetics',
        'score': 82,
      });
      expect(evId, greaterThan(0));
      final List<LearnerMemoryEvent> quizEvents =
          engine.listRecentEvents(kind: 'quiz_finished');
      expect(quizEvents, hasLength(1));
      expect(quizEvents.first.payload['course'], 'Genetics');

      // L2 items across all 6 standard kinds.
      final int factId = engine.saveItem(
        kind: LearnerMemoryKinds.fact,
        title: '年级信息',
        content: '大三农学专业',
        tags: 'profile,ynau',
      );
      final int prefId = engine.saveItem(
        kind: LearnerMemoryKinds.preference,
        title: '例题优先',
        content: '讲解公式后附两道农学场景例题',
        confidence: 0.95,
      );
      final int mistakeId = engine.saveItem(
        kind: LearnerMemoryKinds.mistake,
        title: '连锁互换计算符号',
        content: '误把重组率当成配子比例',
        confidence: 0.80,
      );
      final int goalId = engine.saveItem(
        kind: LearnerMemoryKinds.goal,
        title: '通过遗传学期末考 90+',
        content: '每周完成两套真题',
        confidence: 0.90,
      );

      // Convenience helpers for weakness & mastery.
      fakeNow = fakeNow.add(const Duration(minutes: 5));
      final int weakId = engine.recordWeakness(
        '三点测交',
        '容易混淆双交换配子顺序',
        tags: const <String>['genetics', 'exam'],
      );
      final int masteryId = engine.recordMastery(
        '孟德尔分离定律',
        92, // Percentage auto-normalized to 0.92.
        detail: '能够熟练推导 F2 表型比',
        tags: const <String>['genetics'],
      );

      expect(factId, greaterThan(0));
      expect(prefId, greaterThan(0));
      expect(mistakeId, greaterThan(0));
      expect(goalId, greaterThan(0));
      expect(weakId, greaterThan(0));
      expect(masteryId, greaterThan(0));

      final MemoryItemRecord? masteryItem = engine.getItem(masteryId);
      expect(masteryItem, isNotNull);
      expect(masteryItem!.confidence, closeTo(0.92, 0.001));
      expect(masteryItem.kind, LearnerMemoryKinds.mastery);

      // Update & filter L2 items.
      expect(
        engine.updateItem(
          id: factId,
          kind: LearnerMemoryKinds.fact,
          title: '年级信息',
          content: '大三农学与生物技术学院',
          confidence: 1.0,
        ),
        isTrue,
      );
      expect(engine.listItems(kind: LearnerMemoryKinds.weakness), hasLength(1));
      expect(engine.listItems(), hasLength(6));

      // L3 direct profile fields.
      engine.setProfileField(LearnerProfileKeys.major, '农学');
      engine.setProfileField(LearnerProfileKeys.focusCourses, '遗传学、土壤学');

      // Deterministic L2 -> L3 consolidation.
      final ProfileConsolidationResult consolidated = engine.consolidateProfile();
      expect(consolidated.weaknessCount, 1);
      expect(consolidated.masteryCount, 1);
      expect(consolidated.preferenceCount, 1);
      expect(consolidated.goalCount, 1);
      expect(consolidated.profile[LearnerProfileKeys.weakTopics], contains('三点测交'));
      expect(
        consolidated.profile[LearnerProfileKeys.masteredTopics],
        contains('孟德尔分离定律 (92%)'),
      );
      expect(
        consolidated.profile[LearnerProfileKeys.learningPreferences],
        contains('例题优先'),
      );
      expect(
        consolidated.profile[LearnerProfileKeys.activeGoals],
        contains('通过遗传学期末考 90+'),
      );
      expect(
        engine.listRecentEvents(kind: 'profile_consolidated'),
        hasLength(1),
      );

      // Prompt context injection string respects maxChars and carries L3 + L2.
      final String promptCtx = engine.buildPromptContext(maxChars: 1200);
      expect(promptCtx, contains('[Learner Profile]'));
      expect(promptCtx, contains('major: 农学'));
      expect(promptCtx, contains('weak_topics: 三点测交'));
      expect(promptCtx, contains('[Learner Memory]'));
      expect(promptCtx.length, lessThanOrEqualTo(1200));

      final String tightCtx = engine.buildPromptContext(maxChars: 120);
      expect(tightCtx.length, lessThanOrEqualTo(120));

      // Delete removes L2 item and records L1 event.
      expect(engine.deleteItem(mistakeId), isTrue);
      expect(engine.listItems(), hasLength(5));
      expect(engine.listRecentEvents(kind: 'memory_item_deleted'), hasLength(1));
    });
  });

  group('KbPackController & KbPackPanel UI', () {
    late Directory tempDir;
    late PersonalDatabase db;
    late InMemorySecureStorageClient secureStorage;
    late KbCrypto crypto;
    late SimpleKeyPair signingPair;
    late DateTime fakeNow;
    late KbPackEngine engine;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('ynau_kb_ui_test_');
      db = PersonalDatabase.openInMemory();
      secureStorage = InMemorySecureStorageClient();
      crypto = KbCrypto();
      signingPair =
          await crypto.generateTestKeyPair(seed: List<int>.filled(32, 13));
      fakeNow = DateTime.utc(2026, 9, 10, 10, 0, 0);
      engine = KbPackEngine(
        personalDb: db,
        secureStorage: secureStorage,
        kbDir: tempDir.path,
        clock: () => fakeNow,
        crypto: crypto,
      );
    });

    tearDown(() {
      engine.dispose();
      db.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    testWidgets('redeems code via HTTP, displays unlocked pack + lease, searches encrypted KB, and reacts to lock & lease expiry', (WidgetTester tester) async {
      final Uint8List dek = _testDek(5);
      final KbLease lease = KbLease(
        packId: 'ynau-agri',
        keyVersion: 1,
        dekB64: base64Encode(dek),
        leaseExpiresAt: fakeNow.add(const Duration(hours: 30)),
        ttlHours: 30,
      );
      await tester.runAsync(() async {
        final KbDiffPayload signedDiff = await _signedTestDiff(
          crypto: crypto,
          keyPair: signingPair,
          packId: 'ynau-agri',
          latestVersion: 3,
          entries: const <KbEntry>[
            KbEntry(
              entryId: 'agri-01',
              version: 1,
              category: 'course',
              title: '水稻氮肥运筹要点',
              content: '分蘖期与幼穗分化期合理追施氮肥可显著提升有效穗数。',
              sourceRef: 'ynau-crop-ch4',
              tags: '水稻,氮肥,栽培',
              deleted: false,
              updatedAt: '2026-09-01T00:00:00Z',
            ),
          ],
        );

        await engine.applySignedDiff(
          signedDiff,
          lease: lease,
          packTitle: '云农作物栽培精讲包',
        );
      });

      String? capturedAuthHeader;
      String? capturedCode;
      final MockClient mockHttp = MockClient((http.Request request) async {
        if (request.method == 'POST' &&
            request.url.path == '/api/v1/entitlements/redeem') {
          capturedAuthHeader = request.headers['Authorization'];
          final Map<String, dynamic> body =
              jsonDecode(request.body) as Map<String, dynamic>;
          capturedCode = body['code'] as String?;
          if (capturedCode == 'EXPIRED-CODE') {
            return http.Response(
              jsonEncode(<String, dynamic>{
                'ok': false,
                'error': <String, dynamic>{
                  'code': 'ENTITLEMENT_EXPIRED',
                  'message': 'code expired',
                },
              }),
              403,
              headers: const <String, String>{'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode(<String, dynamic>{
              'ok': true,
              'data': <String, dynamic>{
                'active': true,
                'plan_code': 'YNAU-PRO',
                'starts_at': '2026-09-10T00:00:00Z',
                'expires_at': '2026-12-31T23:59:59Z',
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }
        return http.Response('{"ok":false,"error":{"code":"NOT_FOUND"}}', 404);
      });

      final KbPackController controller = KbPackController(
        engine: engine,
        httpClient: mockHttp,
        serverBaseUrl: 'https://kb.example.edu',
        accessTokenProvider: () async => 'test-access-token-123',
        clock: () => fakeNow,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _themedScaffold(child: KbPackPanel(controller: controller)),
      );
      await tester.pumpAndSettle();

      // Pack renders title, packId, version, unlocked chip, and remaining lease.
      expect(find.text('云农作物栽培精讲包'), findsOneWidget);
      expect(find.text('ynau-agri'), findsOneWidget);
      expect(find.text('v3'), findsOneWidget);
      expect(find.text(KbPackS.statusUnlocked), findsOneWidget);
      expect(find.textContaining('剩余租约 1 天 6 小时'), findsOneWidget);

      // Expired redeem code displays clear error banner.
      await tester.enterText(
        find.byKey(const Key('kb_redeem_input')),
        'EXPIRED-CODE',
      );
      await tester.tap(find.byKey(const Key('kb_redeem_button')));
      await tester.pumpAndSettle();
      expect(
        find.text(KbPackS.errorForCode('ENTITLEMENT_EXPIRED', '')),
        findsOneWidget,
      );

      // Valid redeem code flow.
      await tester.enterText(
        find.byKey(const Key('kb_redeem_input')),
        'YNAU-CODE-2026',
      );
      await tester.tap(find.byKey(const Key('kb_redeem_button')));
      await tester.pumpAndSettle();

      expect(capturedAuthHeader, 'Bearer test-access-token-123');
      expect(capturedCode, 'YNAU-CODE-2026');
      expect(find.textContaining('YNAU-PRO'), findsWidgets);

      // Search unlocked encrypted KB pack.
      await tester.enterText(
        find.byKey(const Key('kb_search_input')),
        '氮肥',
      );
      await tester.tap(find.byKey(const Key('kb_search_button')));
      await tester.pumpAndSettle();

      expect(find.text('水稻氮肥运筹要点'), findsOneWidget);
      expect(find.text(KbPackS.packAttribution('ynau-agri')), findsOneWidget);

      // Lock pack -> status flips to locked and searching informs user no pack is unlocked.
      await tester.tap(find.byKey(const Key('kb_lock_ynau-agri')));
      await tester.pumpAndSettle();

      expect(find.text(KbPackS.statusLocked), findsOneWidget);
      await tester.enterText(find.byKey(const Key('kb_search_input')), '氮肥');
      await tester.tap(find.byKey(const Key('kb_search_button')));
      await tester.pumpAndSettle();
      expect(find.text(KbPackS.noUnlockedPacksNotice), findsOneWidget);

      // Re-unlock pack (reads encrypted .enc.db via dart:io), advance clock past lease expiry,
      // and search -> auto-locks and shows lease expired notice.
      await tester.runAsync(() => controller.unlockPack('ynau-agri'));
      await tester.pumpAndSettle();
      expect(find.text(KbPackS.statusUnlocked), findsOneWidget);

      fakeNow = fakeNow.add(const Duration(hours: 31));
      await tester.enterText(find.byKey(const Key('kb_search_input')), '氮肥');
      await tester.tap(find.byKey(const Key('kb_search_button')));
      await tester.pumpAndSettle();

      expect(find.text(KbPackS.statusExpired), findsOneWidget);
      expect(find.text(KbPackS.leaseExpiredSearchNotice), findsOneWidget);
    });

    testWidgets('syncs pack via KbSyncClient and renders cleanly in dark theme', (WidgetTester tester) async {
      final Uint8List dek = _testDek(9);
      final KbDiffPayload signedDiff = (await tester.runAsync(
        () => _signedTestDiff(
          crypto: crypto,
          keyPair: signingPair,
          packId: 'ynau-soil',
          latestVersion: 2,
          entries: const <KbEntry>[
            KbEntry(
              entryId: 'soil-1',
              version: 2,
              category: 'lecture',
              title: '红壤酸化改良',
              content: '施用石灰与有机肥可有效提高云南红壤 pH 值。',
              sourceRef: 'soil-ch2',
              tags: '红壤,酸化',
              deleted: false,
              updatedAt: '2026-09-05T00:00:00Z',
            ),
          ],
        ),
      ))!;

      final KbSyncClient syncClient = KbSyncClient(
        baseUrl: 'https://kb.example.edu',
        tokenProvider: () async => 'test-sync-token',
        clientFactory: () => MockClient((http.Request req) async {
          if (req.url.path == '/api/v1/me') {
            return http.Response(
              jsonEncode(<String, dynamic>{
                'ok': true,
                'data': <String, dynamic>{
                  'user_id': 'u-1',
                  'email': 'student@example.edu',
                  'entitlement': <String, dynamic>{
                    'active': true,
                    'plan_code': 'PRO',
                    'expires_at': '2026-12-31T00:00:00Z',
                  },
                  'allowed_models': const <String>['deepseek-chat'],
                  'kb_packs': <Map<String, dynamic>>[
                    <String, dynamic>{
                      'pack_id': 'ynau-soil',
                      'name': '土壤学专题包',
                      'description': '云南红壤专题',
                      'school_scope': 'ynau',
                      'current_version': 2,
                      'key_version': 1,
                      'signing_pubkey': signedDiff.signingPubkey,
                      'updated_at': '2026-09-05T00:00:00Z',
                    },
                  ],
                },
              }),
              200,
              headers: const <String, String>{'content-type': 'application/json'},
            );
          }
          if (req.url.path == '/api/v1/kb/lease') {
            return http.Response(
              jsonEncode(<String, dynamic>{
                'ok': true,
                'data': <String, dynamic>{
                  'pack_id': 'ynau-soil',
                  'key_version': 1,
                  'dek_b64': base64Encode(dek),
                  'lease_expires_at':
                      fakeNow.add(const Duration(hours: 12)).toIso8601String(),
                  'ttl_hours': 12,
                },
              }),
              200,
              headers: const <String, String>{'content-type': 'application/json'},
            );
          }
          if (req.url.path == '/api/v1/kb/packs/ynau-soil/diff') {
            return http.Response(
              jsonEncode(<String, dynamic>{
                'ok': true,
                'data': signedDiff.toJson(),
              }),
              200,
              headers: const <String, String>{'content-type': 'application/json'},
            );
          }
          return http.Response('{"ok":false}', 404);
        }),
      );

      final KbPackController controller = KbPackController(
        engine: engine,
        syncClient: syncClient,
        clock: () => fakeNow,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _themedScaffold(
          brightness: Brightness.dark,
          child: KbPackPanel(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('土壤学专题包'), findsOneWidget);
      expect(find.text(KbPackS.statusUninstalled), findsOneWidget);

      expect(find.byKey(const Key('kb_sync_ynau-soil')), findsOneWidget);
      await tester.runAsync(() => controller.syncPack('ynau-soil'));
      await tester.pumpAndSettle();

      expect(find.text(KbPackS.statusUnlocked), findsOneWidget);
      expect(find.text('v2'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('LearnerProfilePanel UI', () {
    testWidgets('edits L3 profile, consolidates from L2, filters/adds/deletes L2 items, and toggles collapsible L1 events in light and dark themes', (WidgetTester tester) async {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      final LearnerMemoryEngine engine = LearnerMemoryEngine(
        db,
        clock: () => DateTime.utc(2026, 9, 10, 14, 0, 0),
      );

      engine.recordWeakness('土壤胶体', '阳离子交换量计算容易漏系数');
      engine.recordMastery('光合作用光反应', 0.9, detail: '掌握电子传递链步骤');

      await tester.pumpWidget(
        _themedScaffold(
          brightness: Brightness.light,
          child: LearnerProfilePanel(engine: engine),
        ),
      );
      await tester.pumpAndSettle();

      // Edit & save L3 profile fields.
      await tester.enterText(
        find.byKey(const Key('profile_field_major')),
        '植物保护',
      );
      await tester.enterText(
        find.byKey(const Key('profile_field_focus_courses')),
        '普通昆虫学、植物病理学',
      );
      await tester.enterText(
        find.byKey(const Key('profile_field_study_style')),
        '思维导图 + 刷题',
      );
      await tester.enterText(
        find.byKey(const Key('profile_field_citation_preference')),
        'GB/T 7714',
      );
      await tester.tap(find.byKey(const Key('profile_save_button')));
      await tester.pumpAndSettle();

      expect(engine.getProfileField(LearnerProfileKeys.major), '植物保护');
      expect(find.text(LearnerMemoryS.profileSaved), findsOneWidget);

      // Consolidate L2 -> L3.
      await tester.tap(find.byKey(const Key('profile_consolidate_button')));
      await tester.pumpAndSettle();

      expect(find.text(LearnerMemoryS.consolidatedSummaryTitle), findsOneWidget);
      expect(
        engine.getProfileField(LearnerProfileKeys.weakTopics),
        contains('土壤胶体'),
      );

      // Filter L2 items by weakness.
      final Finder outerScroll = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('l2_filter_weakness')),
        200,
        scrollable: outerScroll,
      );
      await tester.ensureVisible(find.byKey(const Key('l2_filter_weakness')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('l2_filter_weakness')));
      await tester.pumpAndSettle();

      expect(find.text('土壤胶体'), findsWidgets);
      expect(find.text('光合作用光反应'), findsNothing);

      // Switch back to all and add a new L2 item via dialog.
      await tester.ensureVisible(find.byKey(const Key('l2_filter_all')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('l2_filter_all')));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const Key('l2_add_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('l2_add_button')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('l2_dialog_title')),
        '期中复习计划',
      );
      await tester.enterText(
        find.byKey(const Key('l2_dialog_content')),
        '周末复盘三道经典昆虫分类题',
      );
      await tester.tap(find.byKey(const Key('l2_dialog_save')));
      await tester.pumpAndSettle();

      expect(find.text('期中复习计划'), findsOneWidget);
      final MemoryItemRecord added = engine
          .listItems()
          .firstWhere((MemoryItemRecord i) => i.title == '期中复习计划');

      // Delete the newly added L2 item.
      await tester.scrollUntilVisible(
        find.byKey(Key('l2_delete_${added.id}')),
        200,
        scrollable: outerScroll,
      );
      await tester.ensureVisible(find.byKey(Key('l2_delete_${added.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('l2_delete_${added.id}')));
      await tester.pumpAndSettle();
      expect(find.text('期中复习计划'), findsNothing);

      // Expand collapsible L1 recent activity events.
      await tester.scrollUntilVisible(
        find.byKey(const Key('l1_events_toggle')),
        200,
        scrollable: outerScroll,
      );
      await tester.ensureVisible(find.byKey(const Key('l1_events_toggle')));
      await tester.pumpAndSettle();
      expect(find.text('profile_consolidated'), findsNothing);
      await tester.tap(find.byKey(const Key('l1_events_toggle')));
      await tester.pumpAndSettle();
      expect(find.text('profile_consolidated'), findsOneWidget);

      // Re-pump in dark theme to confirm zero rendering/token issues.
      await tester.pumpWidget(
        _themedScaffold(
          brightness: Brightness.dark,
          child: LearnerProfilePanel(engine: engine),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
