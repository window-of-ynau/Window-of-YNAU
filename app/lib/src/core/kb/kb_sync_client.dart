// HTTP sync client for Go server account, entitlement, and encrypted KB pack APIs.
//
// Endpoints:
// - `GET  /api/v1/me`
// - `POST /api/v1/entitlements/redeem`
// - `GET  /api/v1/kb/packs`
// - `GET  /api/v1/kb/packs/{pack_id}/diff?since=<int>`
// - `POST /api/v1/kb/lease`

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'kb_engine.dart';
import 'kb_models.dart';

/// Result of a single [KbSyncClient.syncPack] operation.
class KbSyncResult {
  const KbSyncResult({
    required this.packId,
    required this.fromVersion,
    required this.latestVersion,
    required this.appliedEntries,
    required this.activeEntryCount,
    required this.leaseExpiresAt,
  });

  final String packId;
  final int fromVersion;
  final int latestVersion;
  final int appliedEntries;
  final int activeEntryCount;
  final DateTime leaseExpiresAt;
}

/// Pure-Dart HTTP client for syncing commercial KB packs and checking entitlements.
class KbSyncClient {
  KbSyncClient({
    required String baseUrl,
    required Future<String?> Function() tokenProvider,
    http.Client Function()? clientFactory,
    this.timeout = const Duration(seconds: 20),
  })  : _baseUrl = _normalizeBaseUrl(baseUrl),
        _tokenProvider = tokenProvider,
        _clientFactory = clientFactory ?? http.Client.new;

  final String _baseUrl;
  final Future<String?> Function() _tokenProvider;
  final http.Client Function() _clientFactory;
  final Duration timeout;

  static String _normalizeBaseUrl(String raw) {
    final String trimmed = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty ||
        (!trimmed.startsWith('http://') && !trimmed.startsWith('https://'))) {
      throw KbException('BAD_INPUT', 'Invalid KB server baseUrl: $raw');
    }
    if (trimmed.endsWith('/api/v1')) {
      return trimmed.substring(0, trimmed.length - '/api/v1'.length);
    }
    return trimmed;
  }

  /// Fetches account profile, active entitlement, allowed models, and KB packs.
  Future<UserProfile> fetchMe() async {
    final Map<String, dynamic> data = await _getJson('/api/v1/me');
    return UserProfile.fromJson(data);
  }

  /// Redeems an activation/entitlement code via `POST /api/v1/entitlements/redeem`.
  Future<EntitlementStatus> redeemCode(String code) async {
    final String trimmed = code.trim();
    if (trimmed.isEmpty) {
      throw const KbException('BAD_INPUT', 'Redeem code must not be empty');
    }
    final Map<String, dynamic> data = await _postJson(
      '/api/v1/entitlements/redeem',
      <String, dynamic>{'code': trimmed},
    );
    return EntitlementStatus.fromJson(data);
  }

  /// Lists available commercial KB packs via `GET /api/v1/kb/packs`.
  Future<List<KbPackMeta>> listPacks() async {
    final Map<String, dynamic> data = await _getJson('/api/v1/kb/packs');
    final List<dynamic> raw =
        (data['packs'] as List<dynamic>?) ?? const <dynamic>[];
    return raw
        .whereType<Map<String, dynamic>>()
        .map(KbPackMeta.fromJson)
        .toList(growable: false);
  }

  /// Fetches a signed incremental diff since [sinceVersion].
  Future<KbDiffPayload> fetchDiff(
    String packId, {
    required int sinceVersion,
  }) async {
    final String encodedPack = Uri.encodeComponent(packId.trim());
    final int safeSince = sinceVersion < 0 ? 0 : sinceVersion;
    final Map<String, dynamic> data = await _getJson(
      '/api/v1/kb/packs/$encodedPack/diff',
      queryParameters: <String, String>{'since': '$safeSince'},
    );
    return KbDiffPayload.fromJson(data);
  }

  /// Requests or renews a time-limited DEK lease via `POST /api/v1/kb/lease`.
  Future<KbLease> requestLease(String packId) async {
    final String trimmed = packId.trim();
    if (trimmed.isEmpty) {
      throw const KbException('BAD_INPUT', 'pack_id must not be empty');
    }
    final Map<String, dynamic> data = await _postJson(
      '/api/v1/kb/lease',
      <String, dynamic>{'pack_id': trimmed},
    );
    return KbLease.fromJson(data);
  }

  /// End-to-end sync for [packId]:
  /// 1. Requests/renews DEK lease;
  /// 2. Fetches signed incremental diff since local installed version;
  /// 3. Verifies Ed25519 signature & applies encrypted diff to [engine].
  ///
  /// On `403 ENTITLEMENT_EXPIRED`, immediately locks [packId] and revokes its
  /// local lease before rethrowing [KbException].
  Future<KbSyncResult> syncPack(
    KbPackEngine engine,
    String packId, {
    String? pinnedPubkeyB64,
    String packTitle = '',
  }) async {
    try {
      final KbLease lease = await requestLease(packId);
      final int sinceVersion = engine.installedVersion(packId);
      final KbDiffPayload diff = await fetchDiff(
        packId,
        sinceVersion: sinceVersion,
      );
      final int activeEntries = await engine.applySignedDiff(
        diff,
        lease: lease,
        pinnedPubkeyB64: pinnedPubkeyB64,
        packTitle: packTitle,
      );
      return KbSyncResult(
        packId: packId,
        fromVersion: diff.fromVersion,
        latestVersion: diff.latestVersion,
        appliedEntries: diff.entries.length,
        activeEntryCount: activeEntries,
        leaseExpiresAt: lease.leaseExpiresAt,
      );
    } on KbException catch (err) {
      if (err.code == 'ENTITLEMENT_EXPIRED') {
        await engine.lock(packId, revokeLease: true);
      }
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // HTTP transport helpers
  // ---------------------------------------------------------------------------

  Future<String> _requireBearerToken() async {
    final String? token = (await _tokenProvider())?.trim();
    if (token == null || token.isEmpty) {
      throw const KbException('UNAUTHORIZED', 'Missing Bearer access token');
    }
    return token;
  }

  Future<Map<String, dynamic>> _getJson(
    String path, {
    Map<String, String>? queryParameters,
  }) async {
    final String token = await _requireBearerToken();
    final Uri uri = Uri.parse('$_baseUrl$path').replace(
      queryParameters: queryParameters,
    );
    final http.Client client = _clientFactory();
    try {
      final http.Response resp = await client
          .get(
            uri,
            headers: <String, String>{
              'Accept': 'application/json',
              'Authorization': 'Bearer $token',
            },
          )
          .timeout(timeout);
      return _decodeEnvelope(resp);
    } on KbException {
      rethrow;
    } on TimeoutException {
      throw const KbException('NETWORK_ERROR', 'KB API request timed out');
    } on Object catch (err) {
      throw KbException('NETWORK_ERROR', 'KB API network error: $err');
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> body,
  ) async {
    final String token = await _requireBearerToken();
    final Uri uri = Uri.parse('$_baseUrl$path');
    final http.Client client = _clientFactory();
    try {
      final http.Response resp = await client
          .post(
            uri,
            headers: <String, String>{
              'Accept': 'application/json',
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode(body),
          )
          .timeout(timeout);
      return _decodeEnvelope(resp);
    } on KbException {
      rethrow;
    } on TimeoutException {
      throw const KbException('NETWORK_ERROR', 'KB API request timed out');
    } on Object catch (err) {
      throw KbException('NETWORK_ERROR', 'KB API network error: $err');
    } finally {
      client.close();
    }
  }

  Map<String, dynamic> _decodeEnvelope(http.Response resp) {
    final String bodyText = utf8.decode(resp.bodyBytes, allowMalformed: true);
    Map<String, dynamic>? decoded;
    if (bodyText.trim().isNotEmpty) {
      try {
        final Object? parsed = jsonDecode(bodyText);
        if (parsed is Map<String, dynamic>) {
          decoded = parsed;
        }
      } on FormatException {
        decoded = null;
      }
    }

    if (resp.statusCode < 200 || resp.statusCode >= 300 || decoded?['ok'] == false) {
      final Object? errObj = decoded?['error'];
      String? code;
      String? message;
      if (errObj is Map<String, dynamic>) {
        code = errObj['code'] as String?;
        message = errObj['message'] as String?;
      }
      code ??= decoded?['code'] as String?;
      message ??= decoded?['message'] as String?;

      if (code == null || code.isEmpty) {
        if (resp.statusCode == 401) {
          code = 'UNAUTHORIZED';
        } else if (resp.statusCode == 403) {
          code = 'ENTITLEMENT_EXPIRED';
        } else if (resp.statusCode == 404) {
          code = 'PACK_NOT_FOUND';
        } else if (resp.statusCode >= 500) {
          code = 'SERVER_ERROR';
        } else {
          code = 'BAD_INPUT';
        }
      }
      throw KbException(code, message ?? 'HTTP ${resp.statusCode}');
    }

    final Object? data = decoded?['data'];
    if (data is Map<String, dynamic>) {
      return data;
    }
    throw const KbException('SERVER_ERROR', 'Malformed JSON response envelope');
  }
}
