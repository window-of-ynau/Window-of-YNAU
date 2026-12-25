// Pure-Dart Auth refresh backend + secure TokenVault backed by
// `flutter_secure_storage` (wrapping `SecretBackend` cleanly and eliminating
// the legacy `'rust-managed'` placeholder).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import '../auth_service.dart';
import '../secret_service.dart';

/// Storage key constants matching `AuthService`.
const String kAuthAccessTokenKey = 'auth_access_token';
const String kAuthRefreshTokenKey = 'auth_refresh_token';
const String kAuthEmailKey = 'auth_email';

/// Minimal async key-value store abstraction for [FlutterSecureStorage] so
/// tests can inject an in-memory store without requiring platform channels.
abstract class SecureKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Production [SecureKeyValueStore] backed by `flutter_secure_storage`.
class FlutterSecureKeyValueStore implements SecureKeyValueStore {
  FlutterSecureKeyValueStore({
    FlutterSecureStorage? storage,
    this.keyPrefix = 'yunong.auth.',
  }) : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  final String keyPrefix;

  String _scoped(String key) => '$keyPrefix$key';

  @override
  Future<String?> read(String key) => _storage.read(key: _scoped(key));

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: _scoped(key), value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: _scoped(key));
}

/// Persistent [TokenVault] that stores access/refresh tokens securely in
/// `flutter_secure_storage` and optionally synchronizes with a [SecretBackend].
///
/// Explicitly rejects/ignores the legacy `'rust-managed'` placeholder so real
/// refresh tokens are always persisted and rotated properly.
class SecretTokenVault implements TokenVault {
  SecretTokenVault({
    SecretBackend? secretBackend,
    SecureKeyValueStore? secureStore,
    this.dbPath = '',
  })  : _secretBackend = secretBackend,
        _secureStore = secureStore ?? FlutterSecureKeyValueStore();

  static const String _legacyPlaceholder = 'rust-managed';

  final SecretBackend? _secretBackend;
  final SecureKeyValueStore _secureStore;
  final String dbPath;
  final Map<String, String> _memoryFallback = <String, String>{};

  @override
  Future<String?> read(String key) async {
    String? stored;
    try {
      stored = await _secureStore.read(key);
    } on MissingPluginException {
      stored = _memoryFallback[key];
    }
    if (stored != null && stored.isNotEmpty && stored != _legacyPlaceholder) {
      return stored;
    }
    final SecretBackend? backend = _secretBackend;
    if (backend != null) {
      try {
        final Map<String, dynamic> resp = backend.getSecret(
          key: key,
          dbPath: dbPath,
        );
        final Object? data = resp['data'];
        if (resp['ok'] == true && data is Map<String, dynamic>) {
          final Object? rawValue = data['value'];
          if (rawValue is String &&
              rawValue.isNotEmpty &&
              rawValue != _legacyPlaceholder) {
            return rawValue;
          }
        }
      } on Object {
        // Ignore backend fallback errors.
      }
    }
    return null;
  }

  @override
  Future<void> write(String key, String value) async {
    if (value == _legacyPlaceholder) {
      return;
    }
    _memoryFallback[key] = value;
    try {
      await _secureStore.write(key, value);
    } on MissingPluginException {
      // Keep in-memory fallback for widget/unit tests without platform channel.
    }
    final SecretBackend? backend = _secretBackend;
    if (backend != null) {
      try {
        backend.setSecret(key: key, value: value, dbPath: dbPath);
      } on Object {
        // Best-effort sync to SecretBackend.
      }
    }
  }

  @override
  Future<void> delete(String key) async {
    _memoryFallback.remove(key);
    try {
      await _secureStore.delete(key);
    } on MissingPluginException {
      // Ignore missing platform channel in tests.
    }
    final SecretBackend? backend = _secretBackend;
    if (backend != null) {
      try {
        backend.deleteSecret(key: key, dbPath: dbPath);
      } on Object {
        // Best-effort delete from SecretBackend.
      }
    }
  }
}

/// Resolves the refresh endpoint `<serverUrl>/api/v1/auth/refresh`, avoiding
/// duplicate `/api/v1/api/v1` segments.
Uri resolveAuthRefreshEndpoint(String baseUrl) {
  final String trimmed = baseUrl.trim();
  if (trimmed.isEmpty ||
      (!trimmed.startsWith('http://') && !trimmed.startsWith('https://'))) {
    throw const AuthException('BAD_INPUT', '服务端地址无效');
  }
  String base = trimmed.replaceAll(RegExp(r'/+$'), '');
  if (base.endsWith('/api/v1/auth/refresh')) {
    return Uri.parse(base);
  }
  if (base.endsWith('/api/v1')) {
    base = base.substring(0, base.length - '/api/v1'.length);
  }
  return Uri.parse('$base/api/v1/auth/refresh');
}

/// Pure-Dart HTTP implementation of [AuthRefreshBackend].
///
/// Calls `POST <serverUrl>/api/v1/auth/refresh` using an injectable
/// `http.Client`, rotates tokens in [TokenVault], and enforces strict failure
/// semantics:
/// - 401/403 → clears local tokens and returns/throws `UNAUTHORIZED`.
/// - Network/timeout/5xx/429 → preserves local tokens and reports `NETWORK`.
class DartAuthRefreshBackend implements AuthRefreshBackend {
  DartAuthRefreshBackend({
    required this.baseUrl,
    required TokenVault vault,
    http.Client Function()? clientFactory,
    this.timeout = const Duration(seconds: 10),
  })  : _vault = vault,
        _clientFactory = clientFactory ?? http.Client.new;

  final String baseUrl;
  final TokenVault _vault;
  final http.Client Function() _clientFactory;
  final Duration timeout;

  /// Performs an HTTP refresh request and returns updated [AuthTokens].
  /// Throws [AuthException] on failure.
  Future<AuthTokens> refresh({required String refreshToken}) async {
    final String trimmed = refreshToken.trim();
    if (trimmed.isEmpty || trimmed == 'rust-managed') {
      throw const AuthException('UNAUTHORIZED', '登录已失效，请重新登录');
    }

    final Uri uri = resolveAuthRefreshEndpoint(baseUrl);
    final http.Client client = _clientFactory();
    try {
      final http.Response response = await client
          .post(
            uri,
            headers: const <String, String>{
              'Content-Type': 'application/json',
              'Accept': 'application/json',
            },
            body: jsonEncode(<String, dynamic>{'refresh_token': trimmed}),
          )
          .timeout(timeout);

      final String bodyText =
          utf8.decode(response.bodyBytes, allowMalformed: true);

      if (response.statusCode == 200) {
        final Map<String, dynamic> decoded = _decodeJsonMap(bodyText);
        final String? access = _pickString(
          decoded,
          const <String>['access_token', 'accessToken', 'token'],
        );
        final String? rotatedRefresh = _pickString(
          decoded,
          const <String>['refresh_token', 'refreshToken'],
        );
        if (access == null || access.isEmpty) {
          throw const AuthException('SERVER', '服务端响应缺少访问令牌');
        }
        return AuthTokens(
          accessToken: access,
          refreshToken:
              (rotatedRefresh != null && rotatedRefresh.isNotEmpty)
                  ? rotatedRefresh
                  : trimmed,
        );
      }

      if (response.statusCode == 401 || response.statusCode == 403) {
        throw const AuthException('UNAUTHORIZED', '登录已失效，请重新登录');
      }
      if (response.statusCode == 429 || response.statusCode >= 500) {
        throw const AuthException('NETWORK', '服务端暂时不可用，请稍后重试');
      }
      throw const AuthException('SERVER', '刷新登录状态失败，请稍后重试');
    } on AuthException {
      rethrow;
    } on TimeoutException {
      throw const AuthException('NETWORK', '网络连接超时，请检查网络后重试');
    } on Object {
      throw const AuthException('NETWORK', '网络不可达，请检查网络后重试');
    } finally {
      client.close();
    }
  }

  /// Reads the stored refresh token from [TokenVault], rotates tokens via HTTP,
  /// and writes updated tokens back into [TokenVault].
  @override
  Future<Map<String, dynamic>> refreshFromStore() async {
    final String? storedRefresh = await _vault.read(kAuthRefreshTokenKey);
    if (storedRefresh == null ||
        storedRefresh.trim().isEmpty ||
        storedRefresh == 'rust-managed') {
      return const <String, dynamic>{
        'ok': false,
        'code': 'UNAUTHORIZED',
        'message': '登录已失效，请重新登录',
      };
    }

    try {
      final AuthTokens updated = await refresh(refreshToken: storedRefresh);
      final bool rotated = updated.refreshToken != storedRefresh;
      await _vault.write(kAuthAccessTokenKey, updated.accessToken);
      await _vault.write(kAuthRefreshTokenKey, updated.refreshToken);
      return <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{
          'access_token': updated.accessToken,
          'refresh_token': updated.refreshToken,
          'rotated': rotated,
        },
      };
    } on AuthException catch (err) {
      if (err.code == 'UNAUTHORIZED') {
        await _vault.delete(kAuthAccessTokenKey);
        await _vault.delete(kAuthRefreshTokenKey);
        return <String, dynamic>{
          'ok': false,
          'code': 'UNAUTHORIZED',
          'message': err.userHint,
        };
      }
      // Preserve local tokens on transient network / server errors!
      return <String, dynamic>{
        'ok': false,
        'code': err.code == 'BAD_INPUT' ? 'BAD_INPUT' : 'NETWORK',
        'message': err.userHint,
      };
    }
  }

  Map<String, dynamic> _decodeJsonMap(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    } on FormatException {
      return <String, dynamic>{};
    }
  }

  String? _pickString(Map<String, dynamic> root, List<String> keys) {
    final List<Map<String, dynamic>> candidates = <Map<String, dynamic>>[
      root,
      if (root['data'] is Map<String, dynamic>)
        root['data'] as Map<String, dynamic>,
      if (root['tokens'] is Map<String, dynamic>)
        root['tokens'] as Map<String, dynamic>,
    ];
    for (final Map<String, dynamic> map in candidates) {
      for (final String key in keys) {
        final Object? val = map[key];
        if (val is String && val.isNotEmpty) {
          return val;
        }
      }
    }
    return null;
  }
}
