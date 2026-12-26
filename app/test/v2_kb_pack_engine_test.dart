import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash_crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/kb/kb_crypto.dart';
import 'package:yunong/src/core/kb/kb_engine.dart';
import 'package:yunong/src/core/kb/kb_models.dart';
import 'package:yunong/src/core/kb/kb_sync_client.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';

Uint8List _dekFromSeed(int seed) =>
    Uint8List.fromList(List<int>.generate(32, (int i) => (seed + i * 17) & 0xff));

KbLease _makeLease({
  required String packId,
  required Uint8List dek,
  required DateTime expiresAt,
  int keyVersion = 1,
  int ttlHours = 48,
}) {
  return KbLease(
    packId: packId,
    keyVersion: keyVersion,
    dekB64: base64Encode(dek),
    leaseExpiresAt: expiresAt.toUtc(),
    ttlHours: ttlHours,
  );
}

void main() {
  group('KbCrypto canonical Ed25519 & AES-256-GCM', () {
    test('canonicalKbDiffBytes matches Go wire spec and sorts deterministically', () {
      const KbEntry eB = KbEntry(
        entryId: 'entry-b',
        version: 2,
        category: 'course',
        title: '高等数学',
        content: '多元微积分与级数',
        sourceRef: 'math-ch3',
        tags: 'math,calculus',
        deleted: false,
        updatedAt: '2026-09-01T00:00:00Z',
      );
      const KbEntry eA = KbEntry(
        entryId: 'entry-a',
        version: 1,
        category: 'rule',
        title: '校规',
        content: '学籍管理规定全文',
        sourceRef: 'handbook-2026',
        tags: 'policy',
        deleted: false,
        updatedAt: '2026-09-01T00:00:00Z',
      );

      final Uint8List forward = canonicalKbDiffBytes(
        packId: 'ynau-core',
        fromVersion: 0,
        latestVersion: 2,
        keyVersion: 1,
        entries: const <KbEntry>[eA, eB],
      );
      final Uint8List reversed = canonicalKbDiffBytes(
        packId: 'ynau-core',
        fromVersion: 0,
        latestVersion: 2,
        keyVersion: 1,
        entries: const <KbEntry>[eB, eA],
      );
      expect(forward, equals(reversed));

      final List<String> lines = utf8.decode(forward).split('\n');
      expect(lines, hasLength(4));
      expect(lines[0], 'yunong-kb-diff-v1');
      expect(lines[1], 'ynau-core|0|2|1|2');

      final String expectedHashA = hash_crypto.sha256
          .convert(
            utf8.encode(
              'entry-a\x001\x00rule\x00校规\x00学籍管理规定全文\x00handbook-2026\x00policy\x000',
            ),
          )
          .toString();
      expect(lines[2], expectedHashA);
    });

    test('verifies valid Ed25519 signature and rejects tampered content, version, or pinned key', () async {
      final KbCrypto crypto = KbCrypto();
      final SimpleKeyPair keyPair =
          await crypto.generateTestKeyPair(seed: List<int>.filled(32, 7));
      final SimpleKeyPair otherPair =
          await crypto.generateTestKeyPair(seed: List<int>.filled(32, 9));
      final String pinnedPub = base64Encode((await keyPair.extractPublicKey()).bytes);
      final String wrongPinnedPub = base64Encode((await otherPair.extractPublicKey()).bytes);

      const KbEntry entry = KbEntry(
        entryId: 'e1',
        version: 1,
        category: 'rule',
        title: '校规摘要',
        content: '补考与重修细则',
        sourceRef: 'doc-1',
        tags: '校规',
        deleted: false,
        updatedAt: '2026-09-01T00:00:00Z',
      );

      final KbDiffPayload signed = await crypto.signDiffForTest(
        keyPair: keyPair,
        packId: 'ynau-rules',
        fromVersion: 0,
        latestVersion: 1,
        keyVersion: 1,
        entries: const <KbEntry>[entry],
      );

      expect(await crypto.verifyDiffSignature(signed), isTrue);
      expect(
        await crypto.verifyDiffSignature(signed, pinnedPubkeyB64: pinnedPub),
        isTrue,
      );

      // Wrong pinned public key -> rejected
      expect(
        await crypto.verifyDiffSignature(signed, pinnedPubkeyB64: wrongPinnedPub),
        isFalse,
      );

      // Tampered entry content -> rejected
      final KbDiffPayload tamperedContent = KbDiffPayload(
        packId: signed.packId,
        fromVersion: signed.fromVersion,
        latestVersion: signed.latestVersion,
        keyVersion: signed.keyVersion,
        entries: const <KbEntry>[
          KbEntry(
            entryId: 'e1',
            version: 1,
            category: 'rule',
            title: '校规摘要',
            content: '被篡改的正文',
            sourceRef: 'doc-1',
            tags: '校规',
            deleted: false,
            updatedAt: '2026-09-01T00:00:00Z',
          ),
        ],
        signingPubkey: signed.signingPubkey,
        signature: signed.signature,
      );
      expect(await crypto.verifyDiffSignature(tamperedContent), isFalse);

      // Tampered version header -> rejected
      final KbDiffPayload tamperedVersion = KbDiffPayload(
        packId: signed.packId,
        fromVersion: signed.fromVersion,
        latestVersion: 99,
        keyVersion: signed.keyVersion,
        entries: signed.entries,
        signingPubkey: signed.signingPubkey,
        signature: signed.signature,
      );
      expect(await crypto.verifyDiffSignature(tamperedVersion), isFalse);
    });

    test('AES-256-GCM envelope encrypts cleanly and rejects wrong DEK, tampered bytes, or swapped pack AAD', () async {
      final KbCrypto crypto = KbCrypto();
      final Uint8List dek1 = _dekFromSeed(11);
      final Uint8List dek2 = _dekFromSeed(22);
      final Uint8List plain = Uint8List.fromList(utf8.encode('绝密商业知识包内容-高等数学'));

      final Uint8List env =
          await crypto.encryptPackPayload(plain, dek1, packId: 'pack-a');
      expect(utf8.decode(env.sublist(0, 5)), 'YNKB1');
      expect(utf8.decode(env, allowMalformed: true), isNot(contains('高等数学')));

      final Uint8List decrypted =
          await crypto.decryptPackPayload(env, dek1, packId: 'pack-a');
      expect(decrypted, equals(plain));

      // Wrong DEK
      await expectLater(
        crypto.decryptPackPayload(env, dek2, packId: 'pack-a'),
        throwsA(isA<KbException>().having((KbException e) => e.code, 'code', 'DECRYPT_FAILED')),
      );

      // Swapped packId AAD
      await expectLater(
        crypto.decryptPackPayload(env, dek1, packId: 'pack-b'),
        throwsA(isA<KbException>().having((KbException e) => e.code, 'code', 'DECRYPT_FAILED')),
      );

      // Tampered ciphertext byte
      final Uint8List tampered = Uint8List.fromList(env);
      tampered[20] ^= 0xff;
      await expectLater(
        crypto.decryptPackPayload(tampered, dek1, packId: 'pack-a'),
        throwsA(isA<KbException>().having((KbException e) => e.code, 'code', 'DECRYPT_FAILED')),
      );
    });
  });

  group('KbPackEngine encrypted storage, incremental diffs, CJK FTS5 & lease expiry', () {
    test('zero plaintext on disk, no DEK in personal.db, v0->v2->v3 merge + tombstone + CJK search', () async {
      final Directory tempDir = Directory.systemTemp.createTempSync('yn_kb_engine_');
      final PersonalDatabase personalDb = PersonalDatabase.openInMemory();
      final InMemorySecureStorageClient secureStorage = InMemorySecureStorageClient();
      DateTime now = DateTime.utc(2026, 9, 10, 8, 0, 0);
      final KbCrypto crypto = KbCrypto();
      final SimpleKeyPair keyPair =
          await crypto.generateTestKeyPair(seed: List<int>.filled(32, 3));
      final String pinnedPub = base64Encode((await keyPair.extractPublicKey()).bytes);

      final KbPackEngine engine = KbPackEngine(
        personalDb: personalDb,
        secureStorage: secureStorage,
        kbDir: tempDir.path,
        clock: () => now,
        crypto: crypto,
      );
      addTearDown(() {
        engine.dispose();
        personalDb.close();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      expect(await engine.stateOf('ynau-study'), KbPackState.uninstalled);

      final Uint8List dek = _dekFromSeed(42);
      final KbLease lease = _makeLease(
        packId: 'ynau-study',
        dek: dek,
        expiresAt: now.add(const Duration(hours: 24)),
      );

      // Invalid signature must be rejected before writing anything.
      final KbDiffPayload badSig = KbDiffPayload(
        packId: 'ynau-study',
        fromVersion: 0,
        latestVersion: 1,
        keyVersion: 1,
        entries: const <KbEntry>[
          KbEntry(
            entryId: 'bad',
            version: 1,
            category: 'rule',
            title: '伪造',
            content: '伪造内容',
            sourceRef: '',
            tags: '',
            deleted: false,
            updatedAt: '2026-09-10T00:00:00Z',
          ),
        ],
        signingPubkey: pinnedPub,
        signature: base64Encode(Uint8List(64)),
      );
      await expectLater(
        engine.applySignedDiff(badSig, lease: lease, pinnedPubkeyB64: pinnedPub),
        throwsA(isA<KbException>().having((KbException e) => e.code, 'code', 'SIGNATURE_INVALID')),
      );
      expect(await engine.stateOf('ynau-study'), KbPackState.signatureInvalid);
      expect(File(engine.packFilePath('ynau-study')).existsSync(), isFalse);

      // Apply v0 -> v2 signed diff
      final KbDiffPayload diffV2 = await crypto.signDiffForTest(
        keyPair: keyPair,
        packId: 'ynau-study',
        fromVersion: 0,
        latestVersion: 2,
        keyVersion: 1,
        entries: const <KbEntry>[
          KbEntry(
            entryId: 'math-1',
            version: 1,
            category: 'course',
            title: '高等数学复习提纲',
            content: '多元函数微分学、重积分与无穷级数判别法总结',
            sourceRef: 'math-2026',
            tags: '数学,考研',
            deleted: false,
            updatedAt: '2026-09-10T01:00:00Z',
          ),
          KbEntry(
            entryId: 'rule-1',
            version: 2,
            category: 'policy',
            title: '云南农业大学学生手册',
            content: '关于本科生学籍管理、校规违纪处分与奖学金评定的核心条款',
            sourceRef: 'handbook-v2',
            tags: '校规,奖学金',
            deleted: false,
            updatedAt: '2026-09-10T02:00:00Z',
          ),
          KbEntry(
            entryId: 'temp-1',
            version: 2,
            category: 'notice',
            title: '临时停电通知',
            content: '本周五晚上东校区停电检修',
            sourceRef: 'notice-1',
            tags: '通知',
            deleted: false,
            updatedAt: '2026-09-10T02:00:00Z',
          ),
        ],
      );

      final int activeV2 = await engine.applySignedDiff(
        diffV2,
        lease: lease,
        pinnedPubkeyB64: pinnedPub,
        packTitle: '云农核心知识包',
      );
      expect(activeV2, 3);
      expect(engine.installedVersion('ynau-study'), 2);
      expect(await engine.stateOf('ynau-study'), KbPackState.unlocked);

      // Verify on-disk .enc.db has ZERO plaintext leakage
      final Uint8List diskBytes = File(engine.packFilePath('ynau-study')).readAsBytesSync();
      expect(utf8.decode(diskBytes.sublist(0, 5)), 'YNKB1');
      final String diskText = utf8.decode(diskBytes, allowMalformed: true);
      expect(diskText, isNot(contains('高等数学')));
      expect(diskText, isNot(contains('学籍管理')));
      expect(diskText, isNot(contains('math-1')));

      // Verify personal.db installed_kb_packs does NOT contain DEK
      final List<InstalledKbPackRecord> installed = engine.listInstalledPacks();
      expect(installed, hasLength(1));
      expect(installed.single.packId, 'ynau-study');
      expect(installed.single.version, 2);
      final String rawRowsDump =
          personalDb.raw.select('SELECT * FROM installed_kb_packs;').toString();
      expect(rawRowsDump, isNot(contains(lease.dekB64)));

      // Verify FTS5 & CJK searches (full phrase, CJK abbreviation, CJK substring)
      final List<KbSearchHit> fullHits = await engine.search('ynau-study', '高等数学');
      expect(fullHits, hasLength(1));
      expect(fullHits.single.entryId, 'math-1');

      final List<KbSearchHit> abbrHits = await engine.search('ynau-study', '高数');
      expect(abbrHits, hasLength(1));
      expect(abbrHits.single.entryId, 'math-1');

      final List<KbSearchHit> ruleHits = await engine.search('ynau-study', '校规');
      expect(ruleHits, hasLength(1));
      expect(ruleHits.single.entryId, 'rule-1');

      // Lock and unlock from encrypted disk file (cold restart simulation)
      await engine.lock('ynau-study');
      expect(await engine.stateOf('ynau-study'), KbPackState.locked);
      await expectLater(
        engine.search('ynau-study', '高数'),
        throwsA(isA<KbException>().having((KbException e) => e.code, 'code', 'PACK_LOCKED')),
      );

      await engine.unlock('ynau-study');
      expect(await engine.stateOf('ynau-study'), KbPackState.unlocked);
      expect((await engine.search('ynau-study', '高数')).single.entryId, 'math-1');

      // Apply incremental v2 -> v3: update math-1, delete temp-1 tombstone, add bio-1
      final KbDiffPayload diffV3 = await crypto.signDiffForTest(
        keyPair: keyPair,
        packId: 'ynau-study',
        fromVersion: 2,
        latestVersion: 3,
        keyVersion: 1,
        entries: const <KbEntry>[
          KbEntry(
            entryId: 'math-1',
            version: 3,
            category: 'course',
            title: '高等数学复习提纲（第三版）',
            content: '新增曲线曲面积分与傅里叶级数真题解析',
            sourceRef: 'math-2026-v3',
            tags: '数学,考研',
            deleted: false,
            updatedAt: '2026-09-11T00:00:00Z',
          ),
          KbEntry(
            entryId: 'temp-1',
            version: 3,
            category: 'notice',
            title: '',
            content: '',
            sourceRef: '',
            tags: '',
            deleted: true,
            updatedAt: '2026-09-11T00:00:00Z',
          ),
          KbEntry(
            entryId: 'bio-1',
            version: 3,
            category: 'course',
            title: '植物生理学重点',
            content: '光合作用光反应与卡尔文循环详解',
            sourceRef: 'bio-ch2',
            tags: '农学',
            deleted: false,
            updatedAt: '2026-09-11T00:00:00Z',
          ),
        ],
      );

      final int activeV3 = await engine.applySignedDiff(
        diffV3,
        lease: lease,
        pinnedPubkeyB64: pinnedPub,
      );
      expect(activeV3, 3);
      expect(engine.installedVersion('ynau-study'), 3);

      // Tombstoned entry is completely removed from search
      expect(await engine.search('ynau-study', '停电'), isEmpty);
      // Updated entry reflects v3 content
      final List<KbSearchHit> updatedMath = await engine.search('ynau-study', '傅里叶');
      expect(updatedMath, hasLength(1));
      expect(updatedMath.single.title, contains('第三版'));
      // Newly added entry is searchable via searchAllUnlocked
      final List<KbSearchHit> bioHits = await engine.searchAllUnlocked('卡尔文循环');
      expect(bioHits, hasLength(1));
      expect(bioHits.single.entryId, 'bio-1');

      // Advance clock past lease expiry -> auto-locks, wipes in-memory DB, blocks search
      now = now.add(const Duration(hours: 25));
      await expectLater(
        engine.search('ynau-study', '高数'),
        throwsA(isA<KbException>().having((KbException e) => e.code, 'code', 'LEASE_EXPIRED')),
      );
      expect(await engine.stateOf('ynau-study'), KbPackState.expired);

      await expectLater(
        engine.unlock('ynau-study'),
        throwsA(isA<KbException>().having((KbException e) => e.code, 'code', 'LEASE_EXPIRED')),
      );

      // Renewed lease unlocks cleanly again
      final KbLease renewed = _makeLease(
        packId: 'ynau-study',
        dek: dek,
        expiresAt: now.add(const Duration(hours: 48)),
      );
      await engine.unlock('ynau-study', lease: renewed);
      expect(await engine.stateOf('ynau-study'), KbPackState.unlocked);
      expect(await engine.search('ynau-study', '校规'), hasLength(1));
    });
  });

  group('KbSyncClient end-to-end with in-process dart:io HttpServer', () {
    test('fetchMe, redeemCode, listPacks, syncPack, search, and 403 ENTITLEMENT_EXPIRED auto-revoke', () async {
      final Directory tempDir = Directory.systemTemp.createTempSync('yn_kb_sync_');
      final PersonalDatabase personalDb = PersonalDatabase.openInMemory();
      final InMemorySecureStorageClient secureStorage = InMemorySecureStorageClient();
      final KbCrypto crypto = KbCrypto();
      final SimpleKeyPair keyPair =
          await crypto.generateTestKeyPair(seed: List<int>.filled(32, 99));
      final String pubkeyB64 = base64Encode((await keyPair.extractPublicKey()).bytes);
      final Uint8List serverDek = _dekFromSeed(77);

      bool entitled = false;
      final DateTime baseNow = DateTime.utc(2026, 9, 15, 10, 0, 0);

      final KbDiffPayload signedDiff = await crypto.signDiffForTest(
        keyPair: keyPair,
        packId: 'ynau-pro',
        fromVersion: 0,
        latestVersion: 2,
        keyVersion: 1,
        entries: const <KbEntry>[
          KbEntry(
            entryId: 'k1',
            version: 1,
            category: 'course',
            title: '高等数学核心考点',
            content: '中值定理与泰勒展开高频考题精讲',
            sourceRef: 'pro-math-1',
            tags: '高数,考试',
            deleted: false,
            updatedAt: '2026-09-15T00:00:00Z',
          ),
          KbEntry(
            entryId: 'k2',
            version: 2,
            category: 'policy',
            title: '推免保研校规细则',
            content: '云南农业大学推免综合测评加分细则与成绩要求',
            sourceRef: 'pro-rule-2',
            tags: '校规,保研',
            deleted: false,
            updatedAt: '2026-09-15T01:00:00Z',
          ),
        ],
      );

      final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest req) async {
        final String auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
        if (auth != 'Bearer test-jwt-token') {
          req.response
            ..statusCode = HttpStatus.unauthorized
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, dynamic>{
              'ok': false,
              'error': <String, dynamic>{
                'code': 'UNAUTHORIZED',
                'message': 'missing bearer token',
              },
            }));
          await req.response.close();
          return;
        }

        final String bodyText = await utf8.decoder.bind(req).join();
        final String path = req.uri.path;

        if (req.method == 'GET' && path == '/api/v1/me') {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, dynamic>{
              'ok': true,
              'data': <String, dynamic>{
                'user_id': 'u-1001',
                'email': 'student@ynau.edu.cn',
                'entitlement': <String, dynamic>{
                  'active': entitled,
                  'plan_code': entitled ? 'pro_semester' : '',
                  'expires_at': entitled
                      ? baseNow.add(const Duration(days: 120)).toIso8601String()
                      : null,
                },
                'allowed_models': <String>['deepseek-flash', 'deepseek-v4-pro'],
                'kb_packs': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'pack_id': 'ynau-pro',
                    'name': '云农进阶知识包',
                    'description': '校规与核心课程提纲',
                    'school_scope': 'ynau',
                    'current_version': 2,
                    'key_version': 1,
                    'signing_pubkey': pubkeyB64,
                    'updated_at': '2026-09-15T01:00:00Z',
                  },
                ],
              },
            }));
          await req.response.close();
          return;
        }

        if (req.method == 'POST' && path == '/api/v1/entitlements/redeem') {
          final Map<String, dynamic> body =
              jsonDecode(bodyText) as Map<String, dynamic>;
          if (body['code'] == 'YNAU-2026-PRO') {
            entitled = true;
            req.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(<String, dynamic>{
                'ok': true,
                'data': <String, dynamic>{
                  'plan_code': 'pro_semester',
                  'starts_at': baseNow.toIso8601String(),
                  'expires_at':
                      baseNow.add(const Duration(days: 120)).toIso8601String(),
                },
              }));
          } else {
            req.response
              ..statusCode = HttpStatus.badRequest
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(<String, dynamic>{
                'ok': false,
                'error': <String, dynamic>{
                  'code': 'INVALID_CODE',
                  'message': 'unknown redeem code',
                },
              }));
          }
          await req.response.close();
          return;
        }

        if (req.method == 'GET' && path == '/api/v1/kb/packs') {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, dynamic>{
              'ok': true,
              'data': <String, dynamic>{
                'packs': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'pack_id': 'ynau-pro',
                    'name': '云农进阶知识包',
                    'description': '校规与核心课程提纲',
                    'school_scope': 'ynau',
                    'current_version': 2,
                    'key_version': 1,
                    'signing_pubkey': pubkeyB64,
                    'updated_at': '2026-09-15T01:00:00Z',
                  },
                ],
              },
            }));
          await req.response.close();
          return;
        }

        if (req.method == 'POST' && path == '/api/v1/kb/lease') {
          if (!entitled) {
            req.response
              ..statusCode = HttpStatus.forbidden
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(<String, dynamic>{
                'ok': false,
                'error': <String, dynamic>{
                  'code': 'ENTITLEMENT_EXPIRED',
                  'message': 'subscription expired',
                },
              }));
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, dynamic>{
              'ok': true,
              'data': <String, dynamic>{
                'pack_id': 'ynau-pro',
                'key_version': 1,
                'dek_b64': base64Encode(serverDek),
                'lease_expires_at':
                    baseNow.add(const Duration(hours: 48)).toIso8601String(),
                'ttl_hours': 48,
              },
            }));
          await req.response.close();
          return;
        }

        if (req.method == 'GET' && path == '/api/v1/kb/packs/ynau-pro/diff') {
          if (!entitled) {
            req.response
              ..statusCode = HttpStatus.forbidden
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(<String, dynamic>{
                'ok': false,
                'error': <String, dynamic>{
                  'code': 'ENTITLEMENT_EXPIRED',
                  'message': 'subscription expired',
                },
              }));
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, dynamic>{
              'ok': true,
              'data': signedDiff.toJson(),
            }));
          await req.response.close();
          return;
        }

        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final KbPackEngine engine = KbPackEngine(
        personalDb: personalDb,
        secureStorage: secureStorage,
        kbDir: tempDir.path,
        clock: () => baseNow,
        crypto: crypto,
      );
      addTearDown(() {
        engine.dispose();
        personalDb.close();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final KbSyncClient client = KbSyncClient(
        baseUrl: 'http://127.0.0.1:${server.port}',
        tokenProvider: () async => 'test-jwt-token',
      );

      // 1. Before redeem: /api/v1/me shows inactive entitlement
      final UserProfile beforeMe = await client.fetchMe();
      expect(beforeMe.userId, 'u-1001');
      expect(beforeMe.entitlement.active, isFalse);
      expect(beforeMe.allowedModels, contains('deepseek-flash'));

      // 2. Redeem code activates entitlement
      final EntitlementStatus redeemed = await client.redeemCode('YNAU-2026-PRO');
      expect(redeemed.planCode, 'pro_semester');
      expect(redeemed.expiresAt, isNotNull);

      final UserProfile afterMe = await client.fetchMe();
      expect(afterMe.entitlement.active, isTrue);

      // 3. List packs & syncPack end-to-end
      final List<KbPackMeta> packs = await client.listPacks();
      expect(packs, hasLength(1));
      expect(packs.single.packId, 'ynau-pro');

      final KbSyncResult synced = await client.syncPack(
        engine,
        'ynau-pro',
        pinnedPubkeyB64: pubkeyB64,
        packTitle: packs.single.name,
      );
      expect(synced.fromVersion, 0);
      expect(synced.latestVersion, 2);
      expect(synced.appliedEntries, 2);
      expect(synced.activeEntryCount, 2);

      // Search unlocked pack immediately succeeds
      final List<KbSearchHit> hits = await engine.search('ynau-pro', '保研');
      expect(hits, hasLength(1));
      expect(hits.single.entryId, 'k2');
      expect(await engine.loadStoredLease('ynau-pro'), isNotNull);

      // 4. Server entitlement expires -> 403 ENTITLEMENT_EXPIRED must immediately lock & revoke lease!
      entitled = false;
      await expectLater(
        client.syncPack(engine, 'ynau-pro', pinnedPubkeyB64: pubkeyB64),
        throwsA(
          isA<KbException>()
              .having((KbException e) => e.code, 'code', 'ENTITLEMENT_EXPIRED'),
        ),
      );

      expect(await engine.stateOf('ynau-pro'), KbPackState.locked);
      expect(await engine.loadStoredLease('ynau-pro'), isNull);
      await expectLater(
        engine.search('ynau-pro', '保研'),
        throwsA(
          isA<KbException>().having((KbException e) => e.code, 'code', 'PACK_LOCKED'),
        ),
      );
    });

    test('verifies live Go server Ed25519 signature & applies Go-issued DEK lease byte-for-byte', () async {
      // Exact diff + lease JSON emitted by live compiled Go server (`server/internal/kb`).
      const Map<String, dynamic> goDiffJson = <String, dynamic>{
        'pack_id': 'ynau-cross',
        'from_version': 0,
        'latest_version': 1,
        'key_version': 1,
        'signing_pubkey': 'ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ=',
        'signature':
            '8xBl0qQoElZoekjkRd/9vS4ZX3pc/yiXNLsGHi9aiiRh5b3nkTIjmkFRamIVnsZZzUyhRyfLYnX5zz7ZuJ1qAQ==',
        'entries': <Map<String, dynamic>>[
          <String, dynamic>{
            'entry_id': 'a-entry',
            'version': 1,
            'category': 'course',
            'title': '高等数学',
            'content': '每周一三五上午主楼上课',
            'source_ref': 'doc-1',
            'tags': '高数,必修',
            'deleted': false,
            'updated_at': '2026-12-26T05:32:11.656976Z',
          },
          <String, dynamic>{
            'entry_id': 'b-entry',
            'version': 1,
            'category': 'handbook',
            'title': '学分要求',
            'content': '本科毕业需修满规定学分',
            'source_ref': 'doc-2',
            'tags': '毕业,学分',
            'deleted': false,
            'updated_at': '2026-12-26T05:32:11.656976Z',
          },
        ],
      };
      const Map<String, dynamic> goLeaseJson = <String, dynamic>{
        'pack_id': 'ynau-cross',
        'key_version': 1,
        'dek_b64': 'RnoYN18ICDdz5rkudc51veZZJS4iOcy3T5odf6VqZSQ=',
        'lease_expires_at': '2026-12-28T05:32:11.6597068Z',
        'ttl_hours': 48,
      };

      final KbDiffPayload diff = KbDiffPayload.fromJson(goDiffJson);
      final KbLease lease = KbLease.fromJson(goLeaseJson);

      final Directory tempDir = Directory.systemTemp.createTempSync('yn_kb_cross_');
      final PersonalDatabase personalDb = PersonalDatabase.openInMemory();
      final KbPackEngine engine = KbPackEngine(
        kbDir: tempDir.path,
        personalDb: personalDb,
        secureStorage: InMemorySecureStorageClient(),
        clock: () => DateTime.utc(2026, 12, 26, 6, 0),
      );
      addTearDown(() {
        engine.dispose();
        personalDb.close();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final KbCrypto crypto = KbCrypto();
      expect(
        await crypto.verifyDiffSignature(
          diff,
          pinnedPubkeyB64: 'ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ=',
        ),
        isTrue,
        reason: 'Dart Ed25519 must verify live Go canonical diff signature byte-for-byte',
      );

      await engine.applySignedDiff(
        diff,
        lease: lease,
        pinnedPubkeyB64: 'ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ=',
        packTitle: '云农跨语言验签测试包',
      );

      final List<KbSearchHit> hits = await engine.search('ynau-cross', '高数');
      expect(hits, hasLength(1));
      expect(hits.single.entryId, 'a-entry');
      expect(hits.single.title, '高等数学');
    });
  });
}
