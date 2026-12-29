// 套餐通道与商业化自有账号的登录 / 注册 / 令牌持久化 / 自动刷新 / 登出（v2 纯 Dart）。
//
// 架构约定（双轨解耦）：
// - 自有账号（邮箱注册/登录）用于云端套餐、托管搜索与加密知识包租约；
// - 校务登录态仅保留在本机 WebView，绝不上传服务端，也不作为主账号前提；
// - access / refresh 令牌经 [SecretTokenVault] 落 Windows DPAPI / Android Keystore。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../l10n/strings.dart';
import 'auth/dart_auth_refresh_backend.dart';
import 'secret_service.dart';

/// 令牌保管接口（生产默认 [SecretTokenVault]，测试可注入 [MemoryTokenVault]）。
abstract class TokenVault {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// 内存保管（本次会话或测试使用）。
class MemoryTokenVault implements TokenVault {
  final Map<String, String> _values = <String, String>{};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async => _values[key] = value;

  @override
  Future<void> delete(String key) async => _values.remove(key);
}

/// 启动免登录刷新后端（生产默认 [DartAuthRefreshBackend]，测试可注入 fake）。
abstract class AuthRefreshBackend {
  Future<Map<String, dynamic>> refreshFromStore();
}

/// 免登录刷新不可用时抛此异常，调用方安全回退到 vault / 重新登录流程。
class AuthRefreshUnavailable implements Exception {
  const AuthRefreshUnavailable(this.reason);

  final String reason;
}

/// 令牌对。
class AuthTokens {
  const AuthTokens({required this.accessToken, required this.refreshToken});

  final String accessToken;
  final String refreshToken;
}

/// 当前自有账号权益摘要（来自 `GET /api/v1/me`）。
@immutable
class AccountProfile {
  const AccountProfile({
    required this.email,
    required this.planActive,
    this.planCode = '',
    this.expiresAt = '',
  });

  final String email;
  final bool planActive;
  final String planCode;
  final String expiresAt;
}

/// 登录/刷新/登出的基础 HTTP 接口（向后兼容既有 `implements AuthApi` 测试桩）。
abstract class AuthApi {
  Future<AuthTokens> login({required String email, required String password});

  Future<AuthTokens> refresh({required String refreshToken});

  Future<void> logout({required String accessToken});
}

/// 扩展账号接口（注册 + `/api/v1/me` 权益查询），由 [HttpAuthApi] 实现。
abstract class AuthAccountApi implements AuthApi {
  Future<AuthTokens> register({
    required String email,
    required String password,
    String? inviteCode,
  });

  Future<AccountProfile?> fetchMe({required String accessToken});
}

/// 认证失败（带可读文案）。
class AuthException implements Exception {
  const AuthException(this.code, this.userHint);

  /// `WRONG_CREDENTIALS` / `UNAUTHORIZED` / `INVITE_REQUIRED` / `EMAIL_EXISTS` / `RATE_LIMITED` / `NETWORK` / `SERVER` / `BAD_INPUT`
  final String code;
  final String userHint;

  @override
  String toString() => 'AuthException($code)';
}

/// 端侧自有账号会话（ChangeNotifier：登录/注册/登出后全站组件实时同步）。
class AuthService extends ChangeNotifier {
  AuthService({
    AuthApi? api,
    TokenVault? vault,
    SecretService? secrets,
    String? baseUrl,
    AuthRefreshBackend? refreshBackend,
  })  : _secrets = secrets,
        _customApi = api != null,
        _customRefreshBackend = refreshBackend != null {
    _serverBaseUrl = _normalizeBaseUrl(baseUrl ?? _defaultBaseUrl);
    _api = api ?? HttpAuthApi(baseUrl: _serverBaseUrl);
    _vault = vault ?? SecretTokenVault();
    _refreshBackend = refreshBackend ??
        (api == null
            ? DartAuthRefreshBackend(baseUrl: _serverBaseUrl, vault: _vault)
            : null);
  }

  static const String _accessKey = kAuthAccessTokenKey;
  static const String _refreshKey = kAuthRefreshTokenKey;
  static const String _emailKey = kAuthEmailKey;
  static const String _legacyPlaceholder = 'rust-managed';
  static const String serverBaseUrlSettingsKey = 'cloud.serverBaseUrl';

  /// 默认服务端地址：可由 `--dart-define=YUNONG_API_BASE=...` 覆盖，也可在界面配置。
  static const String _defaultBaseUrl = String.fromEnvironment(
    'YUNONG_API_BASE',
    defaultValue: 'http://127.0.0.1:8080',
  );

  final bool _customApi;
  final bool _customRefreshBackend;
  late AuthApi _api;
  late final TokenVault _vault;
  AuthRefreshBackend? _refreshBackend;
  SecretService? _secrets;
  late String _serverBaseUrl;

  /// 最近一次失败原因（UI 用；NETWORK 时不应登出）。
  String? lastIssue;

  String? _accessToken;
  String? _refreshToken;
  String? _email;
  AccountProfile? _profile;

  bool get signedIn => _accessToken != null;
  String get serverBaseUrl => _serverBaseUrl;
  AccountProfile? get profile => _profile;

  /// 运行时切换云端服务地址（不重建 AuthService 实例）。
  void setServerBaseUrl(String rawUrl) {
    final String normalized = _normalizeBaseUrl(rawUrl);
    if (normalized.isEmpty || normalized == _serverBaseUrl) {
      return;
    }
    _serverBaseUrl = normalized;
    if (!_customApi) {
      _api = HttpAuthApi(baseUrl: _serverBaseUrl);
    }
    if (!_customRefreshBackend && !_customApi) {
      _refreshBackend =
          DartAuthRefreshBackend(baseUrl: _serverBaseUrl, vault: _vault);
    }
    notifyListeners();
  }

  static String _normalizeBaseUrl(String raw) =>
      raw.trim().replaceAll(RegExp(r'/+$'), '');

  /// 打码邮箱：`fan@qq.com` → `f***@qq.com`
  String get maskedEmail {
    final String email = _email ?? '';
    final int at = email.indexOf('@');
    if (at <= 0) {
      return email;
    }
    return '${email.substring(0, 1)}***${email.substring(at)}';
  }

  static String maskEmailStatic(String email) {
    final int at = email.indexOf('@');
    if (at <= 0) {
      return email;
    }
    return '${email.substring(0, 1)}***${email.substring(at)}';
  }

  /// 登录：成功后令牌落安全存储，内存只留会话状态并通知 UI。
  Future<void> signIn({required String email, required String password}) async {
    final AuthTokens tokens = await _api.login(email: email, password: password);
    await _persist(tokens, email);
    lastIssue = null;
    notifyListeners();
    await refreshProfile();
  }

  /// 注册自有账号并自动登录（支持可选邀请码）。
  Future<void> register({
    required String email,
    required String password,
    String? inviteCode,
  }) async {
    final AuthApi api = _api;
    if (api is! AuthAccountApi) {
      throw const AuthException('UNSUPPORTED', AuthS.errorRegisterUnsupported);
    }
    final AuthTokens tokens = await api.register(
      email: email,
      password: password,
      inviteCode: inviteCode,
    );
    await _persist(tokens, email);
    lastIssue = null;
    notifyListeners();
    await refreshProfile();
  }

  /// 拉取当前账号与套餐状态（失败静默降级，不阻断登录）。
  Future<AccountProfile?> refreshProfile() async {
    final String? token = _accessToken;
    final AuthApi api = _api;
    if (token == null || token.isEmpty || api is! AuthAccountApi) {
      return null;
    }
    try {
      final AccountProfile? next = await api.fetchMe(accessToken: token);
      if (next != null) {
        _profile = next;
        notifyListeners();
      }
      return _profile;
    } on Object {
      return _profile;
    }
  }

  /// 启动时恢复会话：优先走 [AuthRefreshBackend]（纯 Dart HTTP 轮换），
  /// 否则从 [TokenVault] 读出 refresh token 调 [_api.refresh]。
  Future<bool> restore() async {
    final bool? backendResult = await _tryRefreshFromStore();
    if (backendResult != null) {
      notifyListeners();
      if (backendResult) {
        await refreshProfile();
      }
      return backendResult;
    }
    try {
      final String? access = await _read(_accessKey);
      final String? refresh = await _read(_refreshKey);
      final String? email = await _read(_emailKey);
      if (refresh == null || refresh.isEmpty || refresh == _legacyPlaceholder) {
        return false;
      }
      _accessToken = access;
      _refreshToken = refresh;
      _email = email;
      await refreshTokens();
      notifyListeners();
      if (signedIn) {
        await refreshProfile();
      }
      return signedIn;
    } on AuthException catch (failure) {
      if (failure.code == 'NETWORK') {
        lastIssue = '网络不可用，稍后会自动重试';
        notifyListeners();
        return _accessToken != null;
      }
      await _clearLocal();
      notifyListeners();
      return false;
    } on Object {
      await _clearLocal();
      notifyListeners();
      return false;
    }
  }

  Future<bool?> _tryRefreshFromStore() async {
    final AuthRefreshBackend? backend = _refreshBackend;
    if (backend == null) {
      return null;
    }
    try {
      final Map<String, dynamic> json = await backend.refreshFromStore();
      final String? code = json['code'] as String?;
      if (json['ok'] == true) {
        final Object? data = json['data'];
        final String? access = data is Map<String, dynamic>
            ? data['access_token'] as String?
            : null;
        final String? rotatedRefresh = data is Map<String, dynamic>
            ? data['refresh_token'] as String?
            : null;
        if (access != null && access.isNotEmpty) {
          _accessToken = access;
          await _vault.write(_accessKey, access);
          if (rotatedRefresh != null &&
              rotatedRefresh.isNotEmpty &&
              rotatedRefresh != _legacyPlaceholder) {
            _refreshToken = rotatedRefresh;
            await _vault.write(_refreshKey, rotatedRefresh);
          } else {
            final String? storedRefresh = await _read(_refreshKey);
            if (storedRefresh != null &&
                storedRefresh.isNotEmpty &&
                storedRefresh != _legacyPlaceholder) {
              _refreshToken = storedRefresh;
            }
          }
          _email ??= await _read(_emailKey);
          lastIssue = null;
          return true;
        }
        return false;
      }
      switch (code) {
        case 'UNAUTHORIZED':
          await _clearLocal();
          lastIssue = '登录已失效，请重新登录';
          return false;
        case 'NETWORK':
          lastIssue = '网络不可用，稍后会自动重试';
          _accessToken ??= await _read(_accessKey);
          _refreshToken ??= await _read(_refreshKey);
          _email ??= await _read(_emailKey);
          return _accessToken != null;
        default:
          lastIssue = '登录状态未知，请重新登录';
          return false;
      }
    } on AuthRefreshUnavailable {
      return null;
    } on Object {
      return null;
    }
  }

  /// 主动刷新；认证失效会清本地并抛 [AuthException]。
  Future<void> refreshTokens() async {
    final String? refresh = _refreshToken ?? await _read(_refreshKey);
    if (refresh == null || refresh.isEmpty || refresh == _legacyPlaceholder) {
      await _clearLocal();
      notifyListeners();
      throw const AuthException('UNAUTHORIZED', '登录已失效，请重新登录套餐账号');
    }
    try {
      final AuthTokens tokens = await _api.refresh(refreshToken: refresh);
      await _persist(tokens, _email ?? '');
      notifyListeners();
    } on AuthException catch (failure) {
      if (failure.code == 'NETWORK') {
        lastIssue = failure.userHint;
        notifyListeners();
        rethrow;
      }
      await _clearLocal();
      notifyListeners();
      throw AuthException(failure.code, '登录已失效，请重新登录套餐账号');
    }
  }

  /// 发请求前取 access token；调用方收到 401 时可 `forceRefresh: true` 再试一次。
  Future<String?> accessToken({bool forceRefresh = false}) async {
    if (forceRefresh || _accessToken == null) {
      final String? refresh = _refreshToken ?? await _read(_refreshKey);
      if (refresh == null || refresh.isEmpty || refresh == _legacyPlaceholder) {
        return null;
      }
      _refreshToken = refresh;
      await refreshTokens();
    }
    return _accessToken;
  }

  /// 登出：先让服务端吊销 refresh（失败也继续清本地，安全优先）。
  Future<void> signOut() async {
    final String? access = _accessToken;
    if (access != null) {
      try {
        await _api.logout(accessToken: access);
      } on Object {
        // 网络失败不阻止登出：本地必须清干净
      }
    }
    await _clearLocal();
    notifyListeners();
  }

  Future<void> _persist(AuthTokens tokens, String email) async {
    _accessToken = tokens.accessToken;
    _refreshToken = tokens.refreshToken;
    if (email.isNotEmpty) {
      _email = email;
      await _vault.write(_emailKey, email);
      await _persistSecret(_emailKey, email);
    }
    await _vault.write(_accessKey, tokens.accessToken);
    await _vault.write(_refreshKey, tokens.refreshToken);
    await _persistSecret(_accessKey, tokens.accessToken);
    await _persistSecret(_refreshKey, tokens.refreshToken);
  }

  Future<void> _clearLocal() async {
    _accessToken = null;
    _refreshToken = null;
    _email = null;
    _profile = null;
    for (final String key in const <String>[_accessKey, _refreshKey, _emailKey]) {
      await _vault.delete(key);
      await _deleteSecret(key);
    }
  }

  SecretService? _store() => _secrets;

  Future<void> _persistSecret(String key, String value) async {
    try {
      await _store()?.save(key, value);
    } on Object {
      // 落盘失败不影响本次会话
    }
  }

  Future<void> _deleteSecret(String key) async {
    try {
      await _store()?.delete(key);
    } on Object {
      // 删除失败不阻塞登出
    }
  }

  Future<String?> _read(String key) async {
    try {
      final String? cached = await _vault.read(key);
      if (cached != null && cached.isNotEmpty && cached != _legacyPlaceholder) {
        return cached;
      }
      final String? fromSecret = await _store()?.get(key);
      if (fromSecret != null &&
          fromSecret.isNotEmpty &&
          fromSecret != _legacyPlaceholder) {
        return fromSecret;
      }
      return null;
    } on Object {
      return null;
    }
  }
}

/// 真实 HTTP 实现：`/api/v1/auth/{register,login,refresh,logout}` + `/api/v1/me`。
class HttpAuthApi implements AuthAccountApi {
  HttpAuthApi({required this.baseUrl});

  final String baseUrl;

  @override
  Future<AuthTokens> login({required String email, required String password}) =>
      _post('/api/v1/auth/login', <String, dynamic>{
        'email': email,
        'password': password,
      });

  @override
  Future<AuthTokens> register({
    required String email,
    required String password,
    String? inviteCode,
  }) =>
      _post('/api/v1/auth/register', <String, dynamic>{
        'email': email,
        'password': password,
        if (inviteCode != null && inviteCode.trim().isNotEmpty)
          'invite_code': inviteCode.trim(),
      });

  @override
  Future<AuthTokens> refresh({required String refreshToken}) =>
      _post('/api/v1/auth/refresh', <String, dynamic>{
        'refresh_token': refreshToken,
      });

  @override
  Future<void> logout({required String accessToken}) async {
    await _send('POST', '/api/v1/auth/logout',
        body: const <String, dynamic>{}, accessToken: accessToken);
  }

  @override
  Future<AccountProfile?> fetchMe({required String accessToken}) async {
    final Map<String, dynamic> response = await _send(
      'GET',
      '/api/v1/me',
      accessToken: accessToken,
    );
    final Map<String, dynamic> data = response['data'] is Map<String, dynamic>
        ? response['data'] as Map<String, dynamic>
        : response;
    final Object? entRaw = data['entitlement'];
    final Map<String, dynamic>? ent =
        entRaw is Map<String, dynamic> ? entRaw : null;
    final String email = (data['email'] as String?) ?? '';
    final bool active = (ent?['active'] as bool?) ??
        (data['entitlement_active'] as bool?) ??
        false;
    final String planCode =
        (ent?['plan_code'] as String?) ?? (data['plan_code'] as String?) ?? '';
    final String expiresAt =
        (ent?['expires_at'] as String?) ?? (data['expires_at'] as String?) ?? '';
    return AccountProfile(
      email: email,
      planActive: active,
      planCode: planCode,
      expiresAt: expiresAt,
    );
  }

  Future<AuthTokens> _post(
    String path,
    Map<String, dynamic> body, {
    String? accessToken,
  }) async {
    final Map<String, dynamic> response = await _send(
      'POST',
      path,
      body: body,
      accessToken: accessToken,
    );
    final String? access =
        _pick(response, const <String>['access_token', 'accessToken', 'token']);
    final String? refresh =
        _pick(response, const <String>['refresh_token', 'refreshToken']);
    if (access == null || refresh == null) {
      throw const AuthException('SERVER', '服务端响应缺少令牌字段');
    }
    return AuthTokens(accessToken: access, refreshToken: refresh);
  }

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? accessToken,
  }) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    final Uri uri = Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}$path');
    try {
      final HttpClientRequest request = method == 'GET'
          ? await client.getUrl(uri).timeout(const Duration(seconds: 10))
          : await client.postUrl(uri).timeout(const Duration(seconds: 10));
      if (body != null) {
        request.headers.contentType = ContentType.json;
      }
      if (accessToken != null) {
        request.headers.set('Authorization', 'Bearer $accessToken');
      }
      if (body != null) {
        request.write(jsonEncode(body));
      }
      final HttpClientResponse response =
          await request.close().timeout(const Duration(seconds: 10));
      final String text = await utf8.decoder.bind(response).join();
      final Map<String, dynamic> decodedMap = _tryDecodeMap(text);
      if (response.statusCode == 200 ||
          response.statusCode == 201 ||
          response.statusCode == 204) {
        return decodedMap;
      }
      final Map<String, dynamic>? errObj =
          decodedMap['error'] is Map<String, dynamic>
              ? decodedMap['error'] as Map<String, dynamic>
              : null;
      final String? serverCode = errObj?['code'] as String?;
      final String? serverMsg = errObj?['message'] as String?;

      if (serverCode == 'INVITE_REQUIRED' ||
          serverCode == 'INVITE_INVALID' ||
          serverCode == 'INVALID_INVITE') {
        throw AuthException(
          serverCode!,
          serverMsg ?? AuthS.errorInviteRequired,
        );
      }
      if (serverCode == 'TOKEN_REUSED' ||
          serverCode == 'TOKEN_EXPIRED' ||
          serverCode == 'USER_DISABLED') {
        throw AuthException(
          serverCode!,
          serverMsg ?? AuthS.errorUnexpected,
        );
      }
      if (serverCode == 'EMAIL_EXISTS' || response.statusCode == 409) {
        throw AuthException(
          'EMAIL_EXISTS',
          serverMsg ?? AuthS.errorEmailExists,
        );
      }
      if (response.statusCode == 429) {
        throw AuthException(
          'RATE_LIMITED',
          serverMsg ?? AuthS.errorRateLimited,
        );
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw AuthException(
          'WRONG_CREDENTIALS',
          serverMsg ?? '邮箱或密码不正确',
        );
      }
      if (response.statusCode >= 500) {
        throw const AuthException('SERVER', '服务端暂时不可用，请稍后重试');
      }
      throw AuthException('BAD_INPUT', serverMsg ?? '请求被拒绝，请检查输入');
    } on AuthException {
      rethrow;
    } on Object {
      throw const AuthException('NETWORK', '网络不可达，请检查网络或服务地址后重试');
    } finally {
      client.close(force: true);
    }
  }

  Map<String, dynamic> _tryDecodeMap(String text) {
    if (text.isEmpty) {
      return <String, dynamic>{};
    }
    try {
      final Object? decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    } on Object {
      return <String, dynamic>{};
    }
  }

  String? _pick(Map<String, dynamic> response, List<String> keys) {
    final List<Map<String, dynamic>> candidates = <Map<String, dynamic>>[
      response,
      if (response['data'] is Map<String, dynamic>)
        response['data'] as Map<String, dynamic>,
      if (response['tokens'] is Map<String, dynamic>)
        response['tokens'] as Map<String, dynamic>,
    ];
    for (final Map<String, dynamic> map in candidates) {
      for (final String key in keys) {
        final Object? value = map[key];
        if (value is String && value.isNotEmpty) {
          return value;
        }
      }
    }
    return null;
  }
}
