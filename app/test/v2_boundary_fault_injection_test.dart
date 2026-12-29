// Suite B - File A: Boundary, concurrency & fault-injection tests.
// Covers:
// (a) PersonalDatabase SQLITE_BUSY / WAL / busy_timeout=5000 concurrency & reopen persistence
// (b) Encrypted KB fault injection (corrupted ciphertext, truncated blob, tampered Ed25519,
//     expired DEK lease auto-lock + memory DEK wipe, zero plaintext byte-scan on disk)
// (c) 200-turn ultra-long conversation DSH-DCP compaction + exact memory_restore recall
// (d) Streaming SSE & UI resilience (chunked UTF-8 multi-byte, EOF / error, rapid session/tab switch)
// (e) .docx export & citation stress (XML injection, control chars, CJK+Emoji, GB/T 7714 & APA 7, [@fake] reject)
// (f) TimetablePage injected clock boundary (in-semester vs post-semester Week 17 > 16 -> Week 1 fallback)

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:yunong/main.dart';
import 'package:yunong/src/capabilities/capability_registry.dart';
import 'package:yunong/src/capabilities/paper/citation_engine.dart';
import 'package:yunong/src/capabilities/paper/docx_exporter.dart';
import 'package:yunong/src/capabilities/paper/paper_models.dart';
import 'package:yunong/src/campus/timetable_page.dart';
import 'package:yunong/src/chat/chat_page.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/chat_session_store.dart';
import 'package:yunong/src/core/core_status.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/kb/kb_crypto.dart';
import 'package:yunong/src/core/kb/kb_engine.dart';
import 'package:yunong/src/core/kb/kb_models.dart';
import 'package:yunong/src/core/kb/kb_sync_client.dart';
import 'package:yunong/src/core/model/model_client.dart';
import 'package:yunong/src/core/model/protocol_adapter.dart';
import 'package:yunong/src/core/model/sse_framer.dart';
import 'package:yunong/src/core/secret_service.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';
import 'package:yunong/src/core/timetable_service.dart';
import 'package:yunong/src/core/turn/context_compactor.dart';
import 'package:yunong/src/core/turn/tool_registry.dart';
import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/theme/theme_controller.dart';

import 'support/test_window.dart';

// ---------------------------------------------------------------------------
// Helpers & Fakes
// ---------------------------------------------------------------------------

class _ReadySecretBackend implements SecretBackend {
  @override
  Map<String, dynamic> getSecret({required String key, required String dbPath}) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': true, 'masked': 'sk-****test'},
      };

  @override
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  }) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': true, 'masked': 'sk-****test'},
      };

  @override
  Map<String, dynamic> deleteSecret({required String key, required String dbPath}) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'deleted': true},
      };
}

class _ControllableChatBackend implements ChatBackend {
  int nextHandle = 1;
  final Map<int, bool Function(String chunkJson)> activeCallbacks =
      <int, bool Function(String chunkJson)>{};
  final List<int> cancelledHandles = <int>[];

  @override
  int start(String requestJson, bool Function(String chunkJson) onChunk) {
    final int handle = nextHandle++;
    activeCallbacks[handle] = onChunk;
    return handle;
  }

  @override
  void cancel(int handle) {
    cancelledHandles.add(handle);
    activeCallbacks.remove(handle);
  }

  void emitDelta(int handle, String text) {
    activeCallbacks[handle]?.call(
      jsonEncode(<String, dynamic>{'type': 'delta', 'text': text}),
    );
  }

  void emitDone(int handle) {
    activeCallbacks[handle]?.call(
      jsonEncode(<String, dynamic>{'type': 'done', 'finish': 'stop'}),
    );
  }
}

class _TimetableStubCore implements CoreApi {
  List<StoredCourse> courses = const <StoredCourse>[];
  final List<TermSummary> terms = <TermSummary>[];

  @override
  String get version => 'test-clock-stub';

  @override
  CoreEnvelope importTimetable({
    required String html,
    required String term,
    required String dbPath,
  }) =>
      const CoreEnvelope(ok: false, code: 'UNUSED', message: 'unused');

  @override
  CoreEnvelope importScheduleJson({
    required String json,
    required String term,
    required String dbPath,
  }) =>
      const CoreEnvelope(ok: false, code: 'UNUSED', message: 'unused');

  @override
  CoreEnvelope exportIcs({
    required String term,
    required String outPath,
    required String dbPath,
  }) =>
      const CoreEnvelope(ok: false, code: 'UNUSED', message: 'unused');

  @override
  CoreEnvelope setTermStart({
    required String term,
    required String startsOn,
    required String dbPath,
  }) =>
      CoreEnvelope(
        ok: true,
        data: <String, dynamic>{'term': term, 'starts_on': startsOn},
      );

  @override
  CoreEnvelope listCourses({required String term, required String dbPath}) =>
      CoreEnvelope(
        ok: true,
        data: <String, dynamic>{
          'term': term,
          'courses': courses
              .map(
                (StoredCourse c) => <String, dynamic>{
                  'id': c.id,
                  'term': c.term,
                  'name': c.name,
                  'weekday': c.weekday,
                  'start_period': c.startPeriod,
                  'end_period': c.endPeriod,
                  'weeks': c.weeks,
                  'room': c.room,
                  'teacher': c.teacher,
                },
              )
              .toList(),
        },
      );

  @override
  CoreEnvelope listTerms({required String dbPath}) => CoreEnvelope(
        ok: true,
        data: <String, dynamic>{
          'terms': terms
              .map(
                (TermSummary t) => <String, dynamic>{
                  'term': t.term,
                  'starts_on': t.startsOn,
                },
              )
              .toList(),
        },
      );
}

bool _containsBytes(Uint8List haystack, List<int> needle) {
  if (needle.isEmpty || haystack.length < needle.length) {
    return false;
  }
  for (int i = 0; i <= haystack.length - needle.length; i++) {
    bool match = true;
    for (int j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) {
      return true;
    }
  }
  return false;
}

Future<int> _runWorkerInIsolate(String path) =>
    Isolate.run<int>(() => _isolateWriteBatch(path));

Future<int> _isolateWriteBatch(String path) async {
  final PersonalDatabase workerDb = PersonalDatabase.open(path);
  try {
    for (int i = 0; i < 20; i++) {
      workerDb.insertMemoryItem(
        kind: 'fact',
        title: 'Isolate-$i',
        content: 'concurrent-worker-payload-$i',
      );
    }
    return 20;
  } finally {
    workerDb.close();
  }
}

void main() {
  group('(a) PersonalDatabase concurrent write contention & reopen persistence', () {
    test('enforces WAL + busy_timeout=5000, surfaces SQLITE_BUSY under lock, and survives multi-isolate writes + reopen', () async {
      final Directory tempDir =
          Directory.systemTemp.createTempSync('ynau_db_contention_');
      addTearDown(() {
        PersonalDatabasePool.closeAll();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final String dbPath = '${tempDir.path}${Platform.pathSeparator}personal.db';
      final PersonalDatabase dbA = PersonalDatabase.open(dbPath);
      final PersonalDatabase dbB = PersonalDatabase.open(dbPath);

      final Map<String, Object?> pragmasA = dbA.inspectPragmas();
      final Map<String, Object?> pragmasB = dbB.inspectPragmas();
      expect(pragmasA['journal_mode'], 'wal');
      expect(pragmasA['busy_timeout'], 5000);
      expect(pragmasA['foreign_keys'], 1);
      expect(pragmasB['journal_mode'], 'wal');
      expect(pragmasB['busy_timeout'], 5000);

      // 1. Deterministic SQLITE_BUSY fault injection:
      // Hold an IMMEDIATE write lock on dbA, temporarily lower dbB busy_timeout
      // to avoid blocking the isolate for 5s, and confirm SQLITE_BUSY (code 5).
      dbA.raw.execute('BEGIN IMMEDIATE;');
      dbA.raw.execute(
        "INSERT INTO sessions (id, title, created_at, updated_at) VALUES ('s_lock', 'Locked', '2026-12-29T00:00:00Z', '2026-12-29T00:00:00Z');",
      );

      dbB.raw.execute('PRAGMA busy_timeout=25;');
      expect(
        () => dbB.insertMemoryItem(kind: 'note', title: 'Blocked', content: 'should fail'),
        throwsA(
          isA<SqliteException>().having((SqliteException e) => e.resultCode, 'resultCode', 5),
        ),
      );

      // Release dbA lock and restore dbB busy_timeout=5000 -> dbB succeeds immediately.
      dbA.raw.execute('COMMIT;');
      dbB.raw.execute('PRAGMA busy_timeout=5000;');
      final int afterLockId = dbB.insertMemoryItem(
        kind: 'note',
        title: 'Recovered',
        content: 'written after lock release',
      );
      expect(afterLockId, greaterThan(0));
      dbA.close();
      dbB.close();

      // 2. Real cross-isolate concurrent writes under WAL + busy_timeout=5000.
      final Future<int> workerFuture = _runWorkerInIsolate(dbPath);

      final PersonalDatabase mainDb = PersonalDatabase.open(dbPath);
      for (int i = 0; i < 20; i++) {
        mainDb.insertMemoryItem(
          kind: 'note',
          title: 'Main-$i',
          content: 'concurrent-main-payload-$i',
        );
      }
      final int workerCount = await workerFuture;
      expect(workerCount, 20);
      mainDb.close();

      // 3. Reopen across fresh PersonalDatabasePool handle and verify persistence.
      final PersonalDatabase reopened = PersonalDatabasePool.open(dbPath);
      expect(reopened.listSessions().map((SessionRecord s) => s.id), contains('s_lock'));
      final List<MemoryItemRecord> items = reopened.listMemoryItems(limit: 100);
      // 1 ('Recovered') + 20 (worker) + 20 (main) = 41 items.
      expect(items.length, 41);
      expect(
        reopened.searchPersonalFts('concurrent-worker-payload-19').length,
        greaterThanOrEqualTo(1),
      );
      expect(
        reopened.searchPersonalFts('concurrent-main-payload-19').length,
        greaterThanOrEqualTo(1),
      );
      PersonalDatabasePool.close(dbPath);
      expect(PersonalDatabasePool.isOpen(dbPath), isFalse);
    });
  });

  group('(b) Encrypted KB fault injection & zero-plaintext disk guarantee', () {
    test('rejects corrupted/truncated/tampered blobs, auto-locks on expired lease, wipes DEK, and stores zero plaintext', () async {
      final Directory tempDir =
          Directory.systemTemp.createTempSync('ynau_kb_fault_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final PersonalDatabase personalDb = PersonalDatabase.open(
        '${tempDir.path}${Platform.pathSeparator}personal.db',
      );
      addTearDown(personalDb.close);

      final InMemorySecureStorageClient storage = InMemorySecureStorageClient();
      final KbCrypto crypto = KbCrypto();
      final SimpleKeyPair keyPair = await crypto.generateTestKeyPair(
        seed: List<int>.generate(32, (int i) => i + 11),
      );
      final SimplePublicKey pubKey = await keyPair.extractPublicKey();
      final String pinnedPubB64 = base64Encode(pubKey.bytes);

      DateTime now = DateTime.utc(2026, 12, 29, 10, 0, 0);
      final KbPackEngine engine = KbPackEngine(
        personalDb: personalDb,
        secureStorage: storage,
        kbDir: '${tempDir.path}${Platform.pathSeparator}kb',
        clock: () => now,
        crypto: crypto,
      );
      addTearDown(engine.dispose);

      const String secretTitle = 'TOP_SECRET_YNAU_PLANT_PATHOLOGY_TITLE';
      const String secretBody = 'CONFIDENTIAL_KB_SECRET_MARKER_884219_DO_NOT_LEAK_PLAINTEXT';
      const String secretTag = 'SECRET_TAG_PHYTOPATHOLOGY_991';
      final Uint8List dek = Uint8List.fromList(
        List<int>.generate(32, (int i) => (i * 7 + 3) & 0xFF),
      );
      final String dekB64 = base64Encode(dek);

      final KbDiffPayload validDiff = await crypto.signDiffForTest(
        keyPair: keyPair,
        packId: 'agri-secret-pack',
        fromVersion: 0,
        latestVersion: 1,
        keyVersion: 1,
        entries: const <KbEntry>[
          KbEntry(
            entryId: 'secret-entry-001',
            version: 1,
            category: 'course',
            title: secretTitle,
            content: secretBody,
            sourceRef: 'internal://vault/doc-42',
            tags: secretTag,
            deleted: false,
            updatedAt: '2026-12-29T10:00:00Z',
          ),
        ],
      );

      final KbLease validLease = KbLease(
        packId: 'agri-secret-pack',
        keyVersion: 1,
        dekB64: dekB64,
        leaseExpiresAt: now.add(const Duration(minutes: 30)),
        ttlHours: 1,
      );

      // 1. Apply valid diff and verify on-disk file has YNKB1 header and ZERO plaintext.
      final int applied = await engine.applySignedDiff(
        validDiff,
        lease: validLease,
        pinnedPubkeyB64: pinnedPubB64,
        packTitle: 'Agri Secret',
      );
      expect(applied, 1);
      expect(await engine.stateOf('agri-secret-pack'), KbPackState.unlocked);

      final File encFile = File(engine.packFilePath('agri-secret-pack'));
      expect(encFile.existsSync(), isTrue);
      final Uint8List diskBytes = await encFile.readAsBytes();
      expect(utf8.decode(diskBytes.sublist(0, 5)), KbCrypto.envelopeMagic);

      // Explicit byte-scan assertions against raw disk bytes + lossy UTF-8 view.
      for (final String secret in const <String>[
        secretTitle,
        secretBody,
        secretTag,
        'secret-entry-001',
        'internal://vault/doc-42',
      ]) {
        expect(_containsBytes(diskBytes, utf8.encode(secret)), isFalse,
            reason: 'Disk file must not contain plaintext "$secret"');
      }
      final String lossyDisk = utf8.decode(diskBytes, allowMalformed: true);
      expect(lossyDisk.contains(secretBody), isFalse);
      expect(lossyDisk.contains(secretTitle), isFalse);

      // Also verify personal.db contains neither secret body nor DEK.
      final Uint8List personalDbBytes = await File(personalDb.path).readAsBytes();
      expect(_containsBytes(personalDbBytes, utf8.encode(secretBody)), isFalse);
      expect(_containsBytes(personalDbBytes, utf8.encode(dekB64)), isFalse);
      expect(_containsBytes(personalDbBytes, dek), isFalse);

      // Search succeeds while lease is active.
      final List<KbSearchHit> hits = await engine.search(
        'agri-secret-pack',
        'CONFIDENTIAL_KB_SECRET_MARKER_884219_DO_NOT_LEAK_PLAINTEXT',
      );
      expect(hits, hasLength(1));

      // 2. Tampered Ed25519 signature rejection (tamper content, signature, and pubkey).
      final KbDiffPayload tamperedContentDiff = KbDiffPayload(
        packId: validDiff.packId,
        fromVersion: 1,
        latestVersion: 2,
        keyVersion: 1,
        entries: const <KbEntry>[
          KbEntry(
            entryId: 'secret-entry-001',
            version: 2,
            category: 'course',
            title: secretTitle,
            content: 'TAMPERED_CONTENT',
            sourceRef: 'internal://vault/doc-42',
            tags: secretTag,
            deleted: false,
            updatedAt: '2026-12-29T10:05:00Z',
          ),
        ],
        signingPubkey: validDiff.signingPubkey,
        signature: validDiff.signature,
      );
      await expectLater(
        engine.applySignedDiff(
          tamperedContentDiff,
          lease: validLease,
          pinnedPubkeyB64: pinnedPubB64,
        ),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'SIGNATURE_INVALID'),
        ),
      );
      expect(await engine.stateOf('agri-secret-pack'), KbPackState.signatureInvalid);

      // Mismatched pinned pubkey rejection.
      final SimpleKeyPair rogueKeyPair = await crypto.generateTestKeyPair(
        seed: List<int>.generate(32, (int i) => 99 - i),
      );
      final KbDiffPayload rogueSigned = await crypto.signDiffForTest(
        keyPair: rogueKeyPair,
        packId: 'agri-secret-pack',
        fromVersion: 1,
        latestVersion: 2,
        keyVersion: 1,
        entries: tamperedContentDiff.entries,
      );
      await expectLater(
        engine.applySignedDiff(
          rogueSigned,
          lease: validLease,
          pinnedPubkeyB64: pinnedPubB64,
        ),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'SIGNATURE_INVALID'),
        ),
      );

      // Re-apply valid diff v1 to clear signatureInvalid state before testing lease & disk corruption.
      await engine.applySignedDiff(
        validDiff,
        lease: validLease,
        pinnedPubkeyB64: pinnedPubB64,
      );

      // 3. Expired DEK lease -> immediate lock, memory DEK cleared, LEASE_EXPIRED thrown.
      now = now.add(const Duration(minutes: 31));
      await expectLater(
        engine.search('agri-secret-pack', 'CONFIDENTIAL'),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'LEASE_EXPIRED'),
        ),
      );
      expect(await engine.stateOf('agri-secret-pack'), KbPackState.expired);
      await expectLater(
        engine.unlock('agri-secret-pack'),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'LEASE_EXPIRED'),
        ),
      );

      // 4. SyncClient 403 ENTITLEMENT_EXPIRED locks pack & revokes stored lease.
      now = DateTime.utc(2026, 12, 29, 10, 0, 0);
      await engine.unlock('agri-secret-pack', lease: validLease);
      final KbSyncClient syncClient = KbSyncClient(
        baseUrl: 'https://kb.example.com',
        tokenProvider: () async => 'tok-expired',
        clientFactory: () => MockClient((http.Request req) async {
          return http.Response(
            jsonEncode(<String, dynamic>{
              'ok': false,
              'error': <String, dynamic>{
                'code': 'ENTITLEMENT_EXPIRED',
                'message': 'Subscription expired',
              },
            }),
            403,
          );
        }),
      );
      await expectLater(
        syncClient.syncPack(engine, 'agri-secret-pack'),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'ENTITLEMENT_EXPIRED'),
        ),
      );
      expect(await engine.loadStoredLease('agri-secret-pack'), isNull);
      expect(await engine.stateOf('agri-secret-pack'), KbPackState.locked);

      // 5. Corrupted ciphertext bytes & truncated blob rejection.
      final Uint8List originalEncrypted = await encFile.readAsBytes();

      // Flip a ciphertext byte (after 5B magic + 12B nonce).
      final Uint8List corruptedCipher = Uint8List.fromList(originalEncrypted);
      corruptedCipher[20] ^= 0xFF;
      await encFile.writeAsBytes(corruptedCipher, flush: true);
      await expectLater(
        engine.unlock('agri-secret-pack', lease: validLease),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'DECRYPT_FAILED'),
        ),
      );

      // Corrupt magic header.
      final Uint8List badMagic = Uint8List.fromList(originalEncrypted);
      badMagic[0] = 0x58; // 'X'
      await encFile.writeAsBytes(badMagic, flush: true);
      await expectLater(
        engine.unlock('agri-secret-pack', lease: validLease),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'DECRYPT_FAILED'),
        ),
      );

      // Truncated blob (shorter than magic + nonce + mac = 33 bytes).
      await encFile.writeAsBytes(originalEncrypted.sublist(0, 12), flush: true);
      await expectLater(
        engine.unlock('agri-secret-pack', lease: validLease),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'DECRYPT_FAILED'),
        ),
      );
    });
  });

  group('(c) 200-turn ultra-long conversation DCP compaction & memory_restore recall', () {
    test('compacts 200 turns deterministically without splitting tool pairs and recalls exact details via memory_restore', () async {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);
      final PersonalDbBlobStore blobStore = PersonalDbBlobStore(db);

      const DcpConfig config = DcpConfig(
        contextWindowTokens: 12000,
        thresholdRatio: 0.70,
        headroomTokens: 2048,
        maxSummaryTokens: 1200,
        keepTailMessages: 6,
        maxToolOutputChars: 600,
        roundInterval: 50,
      );
      final DcpContextCompactor compactor = DcpContextCompactor(
        config: config,
        blobStore: blobStore,
      );

      const String earlyToolSecret = 'EXACT_FACT_ALPHA_2026_YNAU_SOIL_PH_6_42';
      const String midTurnSecret = 'EXACT_FACT_BETA_9981_GENE_LOCUS_OS03G';

      final List<DcpMessage> messages = <DcpMessage>[
        const DcpMessage(
          role: 'system',
          content: 'You are Yunong academic assistant. Always verify facts.',
        ),
      ];

      for (int turn = 1; turn <= 200; turn++) {
        messages.add(
          DcpMessage(
            role: 'user',
            turnId: 'turn-$turn',
            content: turn == 40
                ? 'Remember this marker in turn 40: $midTurnSecret and explain rice yield.'
                : 'Turn $turn question: analyze experimental plot #$turn and summarize findings in detail.',
          ),
        );

        if (turn == 15) {
          messages.add(
            const DcpMessage(
              role: 'assistant',
              turnId: 'turn-15',
              content: '',
              toolCalls: <Map<String, dynamic>>[
                <String, dynamic>{
                  'id': 'call_early_15',
                  'type': 'function',
                  'function': <String, dynamic>{
                    'name': 'memory_search',
                    'arguments': '{"query":"soil pH"}',
                  },
                },
              ],
            ),
          );
          messages.add(
            DcpMessage(
              role: 'tool',
              turnId: 'turn-15',
              toolCallId: 'call_early_15',
              toolName: 'memory_search',
              content:
                  'Lab log entry #15: $earlyToolSecret. ' +
                  List<String>.filled(40, 'Supplementary agronomic sensor reading normal. ').join(),
            ),
          );
        }

        messages.add(
          DcpMessage(
            role: 'assistant',
            turnId: 'turn-$turn',
            content:
                'Turn $turn analysis complete: recorded parameter P-$turn for Yunnan Agricultural University plot $turn.',
          ),
        );
      }

      // Attach a live tool_call / tool_result pair right at the tail boundary to verify
      // DCP never splits paired tool messages.
      messages.add(
        const DcpMessage(
          role: 'assistant',
          turnId: 'turn-tail',
          content: '',
          toolCalls: <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'call_tail_live',
              'type': 'function',
              'function': <String, dynamic>{
                'name': 'timetable_query',
                'arguments': '{"week":1}',
              },
            },
          ],
        ),
      );
      messages.add(
        const DcpMessage(
          role: 'tool',
          turnId: 'turn-tail',
          toolCallId: 'call_tail_live',
          toolName: 'timetable_query',
          content: 'Tail live tool result: Monday 1-2 Plant Physiology',
        ),
      );

      expect(compactor.shouldCompactByPressure(messages), isTrue);

      final DcpCompactionResult pruned = compactor.pruneOversizedToolOutputs(messages);
      expect(pruned.compacted, isTrue);
      expect(pruned.storedBlobIds, hasLength(1));
      final String earlyToolBlobId = pruned.storedBlobIds.first;

      final DcpCompactionResult compacted = compactor.compact(pruned.messages);
      expect(compacted.compacted, isTrue);
      expect(compacted.tokensAfter, lessThan(compacted.tokensBefore));
      expect(compacted.messages.first.role, 'system');
      expect(compacted.messages.first.isCheckpoint, isFalse);
      expect(compacted.checkpointMarkdown, startsWith(kDcpCheckpointHeader));
      expect(
        estimateTokens(compacted.checkpointMarkdown, cjkAware: config.cjkAware),
        lessThanOrEqualTo(config.maxSummaryTokens),
      );

      // Tail must retain the intact assistant(tool_calls) -> tool(result) pair.
      final int tailToolIdx = compacted.messages.indexWhere(
        (DcpMessage m) => m.role == 'tool' && m.toolCallId == 'call_tail_live',
      );
      expect(tailToolIdx, greaterThan(1));
      expect(compacted.messages[tailToolIdx - 1].role, 'assistant');
      expect(
        compacted.messages[tailToolIdx - 1].toolCalls.first['id'],
        'call_tail_live',
      );

      // Execute `memory_restore` via ToolRegistry to recall both early tool blob & pruned transcript blob.
      final ToolRegistry registry = ToolRegistry.withBuiltins();
      final ToolExecutionContext ctx = ToolExecutionContext(
        cancelToken: CancelToken(),
        blobStore: blobStore,
      );

      final ToolExecutionResult toolBlobRecall = await registry.execute(
        'memory_restore',
        <String, dynamic>{'ref': 'memory://$earlyToolBlobId', 'offset': 0, 'max_chars': 4000},
        ctx,
      );
      expect(toolBlobRecall.ok, isTrue);
      final Map<String, dynamic> toolData = toolBlobRecall.data as Map<String, dynamic>;
      expect(toolData['found'], isTrue);
      expect(toolData['content'] as String, contains(earlyToolSecret));

      // Recall from the pruned transcript blob (paginated if > 4000 chars).
      final String transcriptBlobId = compacted.storedBlobIds.first;
      final StringBuffer restoredTranscript = StringBuffer();
      int offset = 0;
      while (true) {
        final ToolExecutionResult page = await registry.execute(
          'memory_restore',
          <String, dynamic>{'ref': transcriptBlobId, 'offset': offset, 'max_chars': 8000},
          ctx,
        );
        expect(page.ok, isTrue);
        final Map<String, dynamic> data = page.data as Map<String, dynamic>;
        restoredTranscript.write(data['content'] as String);
        if (data['truncated'] != true) {
          break;
        }
        offset = data['next_offset'] as int;
      }
      expect(restoredTranscript.toString(), contains(midTurnSecret));
    });
  });

  group('(d) Streaming SSE & UI resilience', () {
    test('SseFramer + ModelClient handle arbitrary UTF-8 multi-byte splits, abrupt EOF, and mid-stream error cleanly', () async {
      // 1. Multi-byte CJK + Emoji split into 1-byte chunks across SSE lines.
      const String payloadText = '云农之窗🌾🎓测试多字节UTF8流式帧🚀';
      const String sseWire =
          ': keepalive\r\n'
          'event: message\r\n'
          'data: {"choices":[{"delta":{"content":"$payloadText"}}]}\r\n'
          '\r\n'
          'data: [DONE]\r\n'
          '\r\n';
      final List<int> rawBytes = utf8.encode(sseWire);
      final Stream<List<int>> oneByteStream = Stream<List<int>>.fromIterable(
        rawBytes.map((int b) => <int>[b]),
      );

      final List<SseFrame> frames = await oneByteStream.transform(const SseFramer()).toList();
      expect(frames, hasLength(2));
      expect(frames[0].data, contains(payloadText));
      expect(frames[0].data.contains('\uFFFD'), isFalse);
      expect(frames[1].isDone, isTrue);

      // 2. Abrupt EOF without [DONE] sentinel on ModelClient.
      final ModelClient eofClient = ModelClient(
        clientFactory: () => MockClient.streaming((http.BaseRequest req, _) async {
          final String partialSse =
              'data: ${jsonEncode(<String, dynamic>{
                'choices': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'delta': <String, dynamic>{'content': '半截输出'},
                  },
                ],
              })}\n\n'
              'data: {"choices":[{"delta":{"content":"unclosed-json';
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode(partialSse)),
            200,
            headers: const <String, String>{'content-type': 'text/event-stream'},
          );
        }),
      );

      final List<ModelStreamEvent> eofEvents = await eofClient
          .streamDirect(
            protocol: ChatProtocol.completions,
            baseUrl: 'https://api.example.com/v1',
            apiKey: 'sk-test',
            model: 'deepseek-flash',
            messages: const <ProtocolMessage>[ProtocolMessage(role: 'user', content: 'hi')],
          )
          .toList();
      expect(eofEvents.whereType<ModelDeltaEvent>().map((ModelDeltaEvent e) => e.text).join(), '半截输出');
      expect(eofEvents.whereType<ModelDoneEvent>(), hasLength(1));

      // 3. Mid-stream upstream error event + socket exception.
      final ModelClient errClient = ModelClient(
        clientFactory: () => MockClient.streaming((http.BaseRequest req, _) async {
          final StreamController<List<int>> ctrl = StreamController<List<int>>();
          ctrl.add(
            utf8.encode(
              'data: ${jsonEncode(<String, dynamic>{'type': 'delta', 'text': '前段'})}\n\n',
            ),
          );
          ctrl.addError(const SocketException('connection reset by peer'));
          unawaited(ctrl.close());
          return http.StreamedResponse(
            ctrl.stream,
            200,
            headers: const <String, String>{'content-type': 'text/event-stream'},
          );
        }),
      );

      final List<ModelStreamEvent> errEvents = await errClient
          .streamCloud(
            cloudBaseUrl: 'https://cloud.example.com',
            cloudToken: 'tok-test',
            requestBody: const <String, dynamic>{'model': 'deepseek-flash'},
          )
          .toList();
      expect(errEvents.whereType<ModelDeltaEvent>().single.text, '前段');
      expect(errEvents.whereType<ModelErrorEvent>(), hasLength(1));
      expect(errEvents.whereType<ModelErrorEvent>().single.code, 'UPSTREAM_ERROR');
    });

    testWidgets('rapid session switching & tab switching & dispose mid-stream cause zero Timer/ValueNotifier leak or setState crash', (WidgetTester tester) async {
      setTestWindow(tester, 1280, 800);
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      db.upsertSession(id: 'sess-alpha', title: 'Alpha Session');
      db.insertMessage(sessionId: 'sess-alpha', role: 'user', content: 'Alpha Q1');
      db.insertMessage(sessionId: 'sess-alpha', role: 'assistant', content: 'Alpha A1');

      final ChatSessionStore sessionStore = ChatSessionStore(database: db);
      addTearDown(sessionStore.dispose);

      final _ControllableChatBackend backend = _ControllableChatBackend();
      final ValueNotifier<int> newChatSignal = ValueNotifier<int>(0);
      addTearDown(newChatSignal.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatPage(
              service: ChatService(backend: backend),
              secretService: SecretService(backend: _ReadySecretBackend(), dbPath: ''),
              sessionStore: sessionStore,
              newChatSignal: newChatSignal,
              dbPath: ':memory:',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Start active streaming turn #1.
      await tester.enterText(find.byKey(const Key('composer-input')), 'Streaming query 1');
      await tester.tap(find.byKey(const Key('send-button')));
      await tester.pump();

      final int handle1 = backend.nextHandle - 1;
      backend.emitDelta(handle1, 'Streaming chunk 1 ');
      backend.emitDelta(handle1, 'chunk 2');
      await tester.pump(const Duration(milliseconds: 10));

      // Rapidly switch to a new session while deltaFlushTimer (32ms) and watchdogTimer (5s) are armed!
      newChatSignal.value += 1;
      await tester.pump();
      expect(backend.cancelledHandles, contains(handle1));
      expect(tester.takeException(), isNull);

      // Late arrival from cancelled stream #1 must be ignored cleanly.
      backend.emitDelta(handle1, 'STALE_CHUNK_MUST_NOT_APPEAR');
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.textContaining('STALE_CHUNK_MUST_NOT_APPEAR'), findsNothing);

      // Start streaming turn #2, emit chunk, then open history sheet & switch to sess-alpha mid-stream!
      await tester.enterText(find.byKey(const Key('composer-input')), 'Streaming query 2');
      await tester.tap(find.byKey(const Key('send-button')));
      await tester.pump();
      final int handle2 = backend.nextHandle - 1;
      backend.emitDelta(handle2, 'Turn 2 partial ');
      await tester.pump(const Duration(milliseconds: 5));

      await tester.tap(find.byKey(const Key('chat-history-button')));
      // Use bounded pump while stream is actively pulsing (PulsingStatusDot repeats).
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Alpha Session'));
      await tester.pumpAndSettle();

      expect(backend.cancelledHandles, contains(handle2));
      expect(find.textContaining('Alpha A1'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Start streaming turn #3 and dispose the widget tree immediately before timers fire!
      await tester.enterText(find.byKey(const Key('composer-input')), 'Streaming query 3');
      await tester.tap(find.byKey(const Key('send-button')));
      await tester.pump();
      final int handle3 = backend.nextHandle - 1;
      backend.emitDelta(handle3, 'Disposed mid-stream');

      await tester.pumpWidget(const SizedBox.shrink());
      // Advance past both 32ms deltaFlushTimer and 5s watchdogTimer.
      await tester.pump(const Duration(seconds: 6));
      expect(backend.cancelledHandles, contains(handle3));
      expect(tester.takeException(), isNull);

      // Also verify rapid HomeShell tab switching while ChatPage has an active stream.
      final PersonalDatabase shellDb = PersonalDatabase.openInMemory();
      addTearDown(shellDb.close);
      await tester.pumpWidget(
        YunongApp(
          themeController: ThemeController(store: MemorySettingsStore()),
          platformProfileOverride: AppPlatformProfile.desktop,
          databaseOverride: shellDb,
        ),
      );
      await tester.pumpAndSettle();

      for (int i = 0; i < 3; i++) {
        await tester.tap(find.byKey(const Key('nav-cap-reading')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('nav-cap-tutor')));
        await tester.pump();
        await tester.tap(find.text(UiS.navChat));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.byType(ChatPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('(e) .docx export & citation stress', () {
    test('escapes XML injection & control chars, handles long CJK+Emoji in GB/T 7714 & APA 7, and hard-rejects [@fake]', () {
      const PaperRecord cjkPaper = PaperRecord(
        id: 'paper-cjk-1',
        doi: '10.1000/ynau.2026.01',
        title: '高原特色农业生态研究 <测试> & "引号"',
        authors: <String>['张伟', '李娜'],
        year: 2026,
        venue: '云南农业大学学报',
      );
      const PaperRecord enPaper = PaperRecord(
        id: 'paper-en-2',
        arxivId: '2601.12345',
        title: "Resilient Crops & Soil <Microbiome> 'Analysis'",
        authors: <String>['Alice Bob', 'Carol Dan'],
        year: 2025,
      );
      final Map<String, PaperRecord> papersById = <String, PaperRecord>{
        cjkPaper.id: cjkPaper,
        enPaper.id: enPaper,
      };
      const List<WritingCitationRecord> bindings = <WritingCitationRecord>[
        WritingCitationRecord(
          projectId: 'proj-stress',
          paperId: 'paper-cjk-1',
          citeKey: 'zhang2026',
          createdAt: '2026-12-29T00:00:00Z',
        ),
        WritingCitationRecord(
          projectId: 'proj-stress',
          paperId: 'paper-en-2',
          citeKey: 'bob2025',
          createdAt: '2026-12-29T00:00:00Z',
        ),
      ];

      final String longCjkEmoji =
          List<String>.filled(25, '水稻抗逆性表达谱分析🌾🧬🎓').join('；');
      const String xmlInjection =
          '<script>alert("xss")</script> & \'single\' "double" > <\u0000\u0007\u000B\u001F';

      // 1. Valid GB/T 7714 export
      final WritingProjectRecord gbProject = WritingProjectRecord(
        id: 'proj-stress',
        title: '压力测试 <Title> & "Doc"',
        citationStyle: CitationStyle.gbT7714,
        draftMd: '# 引言\n\n$xmlInjection [@zhang2026]\n\n- $longCjkEmoji [@bob2025]',
        createdAt: '2026-12-29T00:00:00Z',
        updatedAt: '2026-12-29T00:00:00Z',
      );
      final Uint8List gbBytes = DocxExporter.exportDocxBytes(
        project: gbProject,
        papersById: papersById,
        citations: bindings,
      );
      expect(gbBytes.sublist(0, 4), <int>[0x50, 0x4B, 0x03, 0x04]);

      final Map<String, Uint8List> gbFiles = ZipArchiveReader.extractAll(gbBytes);
      expect(
        gbFiles.keys,
        containsAll(<String>[
          '[Content_Types].xml',
          '_rels/.rels',
          'word/_rels/document.xml.rels',
          'word/styles.xml',
          'word/document.xml',
        ]),
      );

      final String docXml = utf8.decode(gbFiles['word/document.xml']!);
      expect(docXml, contains('&lt;script&gt;alert(&quot;xss&quot;)&lt;/script&gt;'));
      expect(docXml, contains('&amp; &apos;single&apos; &quot;double&quot; &gt; &lt;'));
      expect(docXml, isNot(contains('<script>')));
      expect(docXml, isNot(contains('\u0000')));
      expect(docXml, isNot(contains('\u0007')));
      expect(docXml, isNot(contains('\u000B')));
      expect(docXml, isNot(contains('\u001F')));
      expect(docXml, contains('水稻抗逆性表达谱分析🌾🧬🎓'));
      expect(docXml, contains('[1]'));
      expect(docXml, contains('[2]'));

      // 2. Valid APA 7 export
      final WritingProjectRecord apaProject = gbProject.copyWith(
        citationStyle: CitationStyle.apa7,
      );
      final Uint8List apaBytes = DocxExporter.exportDocxBytes(
        project: apaProject,
        papersById: papersById,
        citations: bindings,
      );
      final Map<String, Uint8List> apaFiles = ZipArchiveReader.extractAll(apaBytes);
      final String apaDocXml = utf8.decode(apaFiles['word/document.xml']!);
      expect(apaDocXml, contains('(张伟 &amp; 李娜, 2026)'));
      expect(apaDocXml, contains('(Bob &amp; Dan, 2025)'));
      expect(apaDocXml, contains('References'));

      // 3. Hard-reject unverified [@fake] citation
      final WritingProjectRecord fakeCiteProject = gbProject.copyWith(
        draftMd: 'Claim supported by hallucinated source [@fake].',
      );
      expect(
        () => DocxExporter.exportDocxBytes(
          project: fakeCiteProject,
          papersById: papersById,
          citations: bindings,
          strictCitations: true,
        ),
        throwsA(
          isA<UnverifiedCitationException>().having(
            (UnverifiedCitationException e) => e.report.unboundKeys,
            'unboundKeys',
            contains('fake'),
          ),
        ),
      );
    });
  });

  group('(f) TimetablePage injected clock boundary test', () {
    testWidgets('shows current in-semester week and falls back cleanly to Week 1 when clock is post-semester (Week 17 > max 16)', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final _TimetableStubCore core = _TimetableStubCore()
        ..courses = const <StoredCourse>[
          StoredCourse(
            id: 1,
            term: '2026-2027-1',
            name: '植物生理学',
            weekday: 1,
            startPeriod: 1,
            endPeriod: 2,
            weeks: '1-16',
            room: '明理楼101',
            teacher: '李老师',
          ),
        ];
      final TimetableService service = TimetableService(core: core, dbPath: ':memory:');

      // 1. In-semester: 2026-09-14 is Week 2 Monday (termStart 2026-09-07).
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TimetablePage(
              service: service,
              initialTerm: '2026-2027-1',
              clock: () => DateTime(2026, 9, 14),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('第 2 周'), findsOneWidget);
      expect(find.text('本周'), findsOneWidget);
      expect(find.textContaining('植物生理学'), findsOneWidget);

      // 2. Post-semester: 2026-12-29 is Week 17 (> max course week 16 with weekcount == null).
      // Must cleanly fall back to Week 1 and display courses instead of a blank Week 17 grid.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TimetablePage(
              key: const ValueKey<String>('post-semester'),
              service: service,
              initialTerm: '2026-2027-1',
              clock: () => DateTime(2026, 12, 29),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('第 1 周'), findsWidgets);
      expect(find.text('本周'), findsNothing);
      expect(find.textContaining('植物生理学'), findsOneWidget);
      expect(find.text('本周无课'), findsNothing);
    });
  });
}
