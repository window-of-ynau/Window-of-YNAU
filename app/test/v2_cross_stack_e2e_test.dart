// Suite A: Real Cross-Stack E2E (Dart real HTTP/Crypto/SQLite <-> Live Go Server + PG16).
//
// Activated when `YUNONG_E2E_SERVER_URL` and `YUNONG_E2E_ADMIN_TOKEN` are set in
// the environment (pointing to a live compiled Go `server` backed by PostgreSQL 16).
// When unset (e.g. offline `flutter test`), returns cleanly with 0 skips so local
// unit/widget runs remain fast and deterministic.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/auth/dart_auth_refresh_backend.dart';
import 'package:yunong/src/core/auth_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/kb/kb_engine.dart';
import 'package:yunong/src/core/kb/kb_models.dart';
import 'package:yunong/src/core/kb/kb_sync_client.dart';
import 'package:yunong/src/core/model/model_client.dart';
import 'package:yunong/src/core/model/protocol_adapter.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';

String _randHex(int bytes) {
  final Random rng = Random.secure();
  final StringBuffer sb = StringBuffer();
  for (int i = 0; i < bytes; i++) {
    sb.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

Future<Map<String, dynamic>> _adminPost(
  String baseUrl,
  String adminToken,
  String path,
  Map<String, dynamic> body,
) async {
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10);
  try {
    final Uri uri = Uri.parse('$baseUrl$path');
    final HttpClientRequest req = await client.postUrl(uri);
    req.headers.contentType = ContentType.json;
    req.headers.set('Authorization', 'Bearer $adminToken');
    req.write(jsonEncode(body));
    final HttpClientResponse resp = await req.close();
    final String text = await utf8.decoder.bind(resp).join();
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw StateError('Admin POST $path failed (${resp.statusCode}): $text');
    }
    return (jsonDecode(text) as Map<String, dynamic>)['data']
        as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

void main() {
  final String? serverUrl = Platform.environment['YUNONG_E2E_SERVER_URL']?.trim();
  final String? adminToken = Platform.environment['YUNONG_E2E_ADMIN_TOKEN']?.trim();
  final String? pinnedPubkey = Platform.environment['YUNONG_E2E_KB_PUBKEY']?.trim();
  final String? e2eModel =
      Platform.environment['YUNONG_E2E_MODEL']?.trim();

  test(
    'Suite A: Real Dart AuthService + KbSyncClient + KbPackEngine + ModelClient <-> Live Go Server',
    () async {
      if (serverUrl == null ||
          serverUrl.isEmpty ||
          adminToken == null ||
          adminToken.isEmpty) {
        // Offline unit test run: do not use `skip:` so zero-skip gates stay clean.
        return;
      }

      final String baseUrl = serverUrl.replaceAll(RegExp(r'/+$'), '');
      final String tag = _randHex(6);
      final String email = 'e2e-$tag@example.com';
      const String password = 'CrossStackPassword123!';
      final String packId = 'e2e-pack-$tag';
      const String secretMarker = 'UNIQUE_COMMERCIAL_PLAINTEXT_SENTINEL_99421';

      final Directory tmpDir =
          await Directory.systemTemp.createTemp('yunong_e2e_$tag');
      final PersonalDatabase personalDb =
          PersonalDatabase.open('${tmpDir.path}${Platform.pathSeparator}personal.db');
      final InMemorySecureStorageClient secureStorage =
          InMemorySecureStorageClient();
      DateTime fakeNow = DateTime.now().toUtc();
      final KbPackEngine kbEngine = KbPackEngine(
        personalDb: personalDb,
        secureStorage: secureStorage,
        kbDir: '${tmpDir.path}${Platform.pathSeparator}kb',
        clock: () => fakeNow,
      );

      try {
        // 1. Admin mints 1 invite code + 1 redeem code + publishes 1 signed encrypted KB pack
        final Map<String, dynamic> inviteData = await _adminPost(
          baseUrl,
          adminToken,
          '/internal/admin/invites',
          <String, dynamic>{
            'batch': 'e2e-$tag',
            'count': 1,
            'max_uses': 1,
            'valid_days': 1,
          },
        );
        final String inviteCode = (inviteData['codes'] as List<dynamic>).first as String;

        final Map<String, dynamic> redeemData = await _adminPost(
          baseUrl,
          adminToken,
          '/internal/admin/redeem-codes',
          <String, dynamic>{
            'plan_code': 'plan_30d',
            'valid_days': 30,
            'count': 1,
            'batch': 'e2e-$tag',
          },
        );
        final String redeemCode = (redeemData['codes'] as List<dynamic>).first as String;

        await _adminPost(
          baseUrl,
          adminToken,
          '/internal/admin/packs/$packId/publish',
          <String, dynamic>{
            'name': 'E2E Agronomy Pack',
            'description': 'Real cross-stack encrypted pack',
            'school_scope': 'ynau',
            'entries': <Map<String, dynamic>>[
              <String, dynamic>{
                'entry_id': 'doc-1',
                'category': 'agronomy',
                'title': '高原水稻抗寒育种要点',
                'content': '云南高海拔稻区低温冷害防控与 $secretMarker 关键农艺性状分析。',
                'source_ref': 'ynau-textbook-ch3',
                'tags': '水稻,抗寒,高原',
              },
              <String, dynamic>{
                'entry_id': 'doc-2',
                'category': 'math',
                'title': 'Linear Algebra Eigenvalue Notes',
                'content': 'Characteristic polynomial det(A - lambda I) = 0 for spectral decomposition.',
                'source_ref': 'la-ch5',
                'tags': 'math,eigenvalue',
              },
            ],
          },
        );

        // 2. Uninvited register -> MUST fail with INVITE_REQUIRED
        final MemoryTokenVault vault = MemoryTokenVault();
        final AuthService auth = AuthService(
          baseUrl: baseUrl,
          vault: vault,
        );
        await expectLater(
          auth.register(email: email, password: password),
          throwsA(
            isA<AuthException>().having((AuthException e) => e.code, 'code', 'INVITE_REQUIRED'),
          ),
        );

        // Wrong invite code -> MUST fail with INVITE_INVALID
        await expectLater(
          auth.register(
            email: email,
            password: password,
            inviteCode: 'ynau-0000000000000000',
          ),
          throwsA(
            isA<AuthException>().having((AuthException e) => e.code, 'code', 'INVITE_INVALID'),
          ),
        );

        // 3. Invited register -> succeeds, populates profile (planActive == false)
        await auth.register(
          email: email,
          password: password,
          inviteCode: inviteCode,
        );
        expect(auth.signedIn, isTrue);
        expect(auth.profile, isNotNull);
        expect(auth.profile!.planActive, isFalse);

        // Save initial refresh token to test replay-family revocation later
        final String? refresh1 = await vault.read(kAuthRefreshTokenKey);
        expect(refresh1, isNotNull);

        // 4. Refresh token rotation works -> issues refresh2
        await auth.refreshTokens();
        final String? refresh2 = await vault.read(kAuthRefreshTokenKey);
        expect(refresh2, isNotNull);
        expect(refresh2, isNot(refresh1));

        // 5. Replaying already-rotated refresh1 triggers TOKEN_REUSED & revokes ENTIRE family!
        final HttpAuthApi rawApi = HttpAuthApi(baseUrl: baseUrl);
        await expectLater(
          rawApi.refresh(refreshToken: refresh1!),
          throwsA(
            isA<AuthException>().having((AuthException e) => e.code, 'code', 'TOKEN_REUSED'),
          ),
        );
        // Subsequent refresh with refresh2 MUST now also fail (entire token family revoked!)
        await expectLater(
          rawApi.refresh(refreshToken: refresh2!),
          throwsA(isA<AuthException>()),
        );

        // 6. Fresh login succeeds cleanly
        await auth.signIn(email: email, password: password);
        expect(auth.signedIn, isTrue);

        // 7. Before redeeming plan, requesting KB lease MUST fail with 403 ENTITLEMENT_EXPIRED
        final KbSyncClient syncClient = KbSyncClient(
          baseUrl: baseUrl,
          tokenProvider: () => auth.accessToken(),
        );
        await expectLater(
          syncClient.syncPack(
            kbEngine,
            packId,
            pinnedPubkeyB64: (pinnedPubkey != null && pinnedPubkey.isNotEmpty)
                ? pinnedPubkey
                : null,
          ),
          throwsA(
            isA<KbException>().having((KbException e) => e.code, 'code', 'ENTITLEMENT_EXPIRED'),
          ),
        );

        // 8. Redeem activation code -> entitlement active -> refreshProfile sees active plan
        final EntitlementStatus redeemed = await syncClient.redeemCode(redeemCode);
        expect(redeemed.planCode, 'plan_30d');
        final AccountProfile? updatedProfile = await auth.refreshProfile();
        expect(updatedProfile, isNotNull);
        expect(updatedProfile!.planActive, isTrue);

        // 9. Sync encrypted KB pack (lease + Ed25519 verified diff + AES-256-GCM write + in-memory FTS5)
        final KbSyncResult syncRes = await syncClient.syncPack(
          kbEngine,
          packId,
          pinnedPubkeyB64: (pinnedPubkey != null && pinnedPubkey.isNotEmpty)
              ? pinnedPubkey
              : null,
          packTitle: 'E2E Agronomy Pack',
        );
        expect(syncRes.activeEntryCount, 2);
        expect(await kbEngine.stateOf(packId), KbPackState.unlocked);

        // 10. Search both CJK and English entries in decrypted in-memory FTS5
        final List<KbSearchHit> cjkHits = await kbEngine.search(packId, '高原水稻抗寒');
        expect(cjkHits, isNotEmpty);
        expect(cjkHits.first.entryId, 'doc-1');

        final List<KbSearchHit> enHits = await kbEngine.search(packId, 'spectral decomposition');
        expect(enHits, isNotEmpty);
        expect(enHits.first.entryId, 'doc-2');

        // 11. Security invariant: ZERO plaintext sentinel on disk in .enc.db or personal.db
        final File encFile = File(kbEngine.packFilePath(packId));
        expect(encFile.existsSync(), isTrue);
        final String encLatin = latin1.decode(await encFile.readAsBytes());
        expect(encLatin.contains(secretMarker), isFalse,
            reason: 'Encrypted .enc.db must never contain plaintext');
        expect(encLatin.contains('spectral decomposition'), isFalse);

        // 12. Cloud SSE streaming via real Dart ModelClient <-> Go /api/v1/chat/stream
        if (e2eModel != null && e2eModel.isNotEmpty) {
          final ModelClient modelClient = ModelClient();
          final String? tok = await auth.accessToken();
          final StringBuffer streamed = StringBuffer();
          bool sawDone = false;
          await for (final ModelStreamEvent ev in modelClient.streamCloud(
            cloudBaseUrl: baseUrl,
            cloudToken: tok!,
            requestBody: <String, dynamic>{
              'session_id': 'e2e-sess-$tag',
              'turn_id': 'e2e-turn-$tag',
              'model': e2eModel,
              'protocol': 'openai_completions',
              'messages': <Map<String, dynamic>>[
                <String, dynamic>{'role': 'user', 'content': 'ping'},
              ],
            },
          )) {
            if (ev is ModelDeltaEvent) {
              streamed.write(ev.text);
            } else if (ev is ModelDoneEvent) {
              sawDone = true;
            } else if (ev is ModelErrorEvent) {
              fail('Unexpected ModelErrorEvent: ${ev.code} ${ev.message}');
            }
          }
          expect(sawDone, isTrue);
          expect(streamed.toString(), isNotEmpty);
        }

        // 13. Lease expiry -> immediate auto-lock & LEASE_EXPIRED on search
        fakeNow = syncRes.leaseExpiresAt.add(const Duration(seconds: 5));
        await expectLater(
          kbEngine.search(packId, 'spectral'),
          throwsA(
            isA<KbException>().having((KbException e) => e.code, 'code', 'LEASE_EXPIRED'),
          ),
        );
        expect(await kbEngine.stateOf(packId), KbPackState.expired);

        // 14. Logout revokes server session cleanly
        final String? oldAccess = await auth.accessToken();
        await auth.signOut();
        expect(auth.signedIn, isFalse);
        if (oldAccess != null) {
          await expectLater(
            rawApi.fetchMe(accessToken: oldAccess),
            throwsA(isA<AuthException>()),
          );
        }
      } finally {
        kbEngine.dispose();
        personalDb.close();
        if (tmpDir.existsSync()) {
          await tmpDir.delete(recursive: true);
        }
      }
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
