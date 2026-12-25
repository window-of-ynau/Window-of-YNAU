// 套餐通道的登录 / 令牌持久化 / 自动刷新 / 登出（v2 纯 Dart）。
//
// 安全约定：
// - access / refresh 令牌默认经 [SecretTokenVault] 落 `flutter_secure_storage`
//   （Android Keystore / Windows DPAPI），**不落明文、不回显**；界面只显示打码邮箱（`f***@qq.com`）；
// - 彻底移除旧版 `'rust-managed'` 占位符缺陷：启动恢复与轮换均持久化真实 refresh_token；
// - refresh 失效（401/403）→ **清本地令牌 + 回未登录态**；网络异常 → **保留本地令牌不踢下线**。

import 'dart:convert';
import 'dart:io';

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
  /// 返回 `{ok: true, data: {access_token, refresh_token?, rotated}}` 或 `{ok: false, code, message}`。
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

/// 登录/刷新/登出的 HTTP 接口（可注入 fake）。
abstract class AuthApi {
  Future<AuthTokens> login({required String email, required String password});

  Future<AuthTokens> refresh({required String refreshToken});

  Future<void> logout({required String accessToken});
}

/// 认证失败（带可读文案）。
class AuthException implements Exception {
  const AuthException(this.code, this.userHint);

  /// `WRONG_CREDENTIALS` / `UNAUTHORIZED` / `NETWORK` / `SERVER` / `BAD_INPUT`
  final String code;
  final String userHint;

  @override
  String toString() => 'AuthException($code)';
}

/// 端侧套餐通道会话。
class AuthService {
  AuthService({
    AuthApi? api,
    TokenVault? vault,
    SecretService? secrets,
    String? baseUrl,
    AuthRefreshBackend? refreshBackend,
  }) : _secrets = secrets {
    final String resolvedBaseUrl = baseUrl ?? _defaultBaseUrl;
    _api = api ?? HttpAuthApi(baseUrl: resolvedBaseUrl);
    _vault = vault ?? SecretTokenVault();
    // 若调用方未注入自定义 AuthApi，默认挂纯 Dart HTTP 刷新后端实现重启免登录；
    // 若测试注入了 FakeAuthApi 且未指定 refreshBackend，则直接走 _api.refresh 路径。
    _refreshBackend = refreshBackend ??
        (api == null
            ? DartAuthRefreshBackend(baseUrl: resolvedBaseUrl, vault: _vault)
            : null);
  }

  static const String _accessKey = kAuthAccessTokenKey;
  static const String _refreshKey = kAuthRefreshTokenKey;
  static const String _emailKey = kAuthEmailKey;
  static const String _legacyPlaceholder = 'rust-managed';

  /// 默认服务端地址：可由 `--dart-define=YUNONG_API_BASE=...` 覆盖。
  static const String _defaultBaseUrl = String.fromEnvironment(
    'YUNONG_API_BASE',
    defaultValue: 'http://127.0.0.1:8080',
  );

  late final AuthApi _api;
  late final TokenVault _vault;
  late final AuthRefreshBackend? _refreshBackend;
  SecretService? _secrets;

  /// 最近一次失败原因（UI 用；NETWORK 时不应登出）。
  String? lastIssue;

  String? _accessToken;
  String? _refreshToken;
  String? _email;

  bool get signedIn => _accessToken != null;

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

  /// 登录：成功后令牌落安全存储，内存只留会话状态。
  Future<void> signIn({required String email, required String password}) async {
    final AuthTokens tokens = await _api.login(email: email, password: password);
    await _persist(tokens, email);
  }

  /// 启动时恢复会话：优先走 [AuthRefreshBackend]（纯 Dart HTTP 轮换），
  /// 否则从 [TokenVault] 读出 refresh token 调 [_api.refresh]。
  ///
  /// 分级语义：
  /// - ok → 已登录（同步真实 rotated refresh_token，绝不写 `'rust-managed'`）；
  /// - UNAUTHORIZED → 清本地令牌、未登录；
  /// - NETWORK → **保留令牌**、维持已有登录态并记录提示。
  Future<bool> restore() async {
    final bool? backendResult = await _tryRefreshFromStore();
    if (backendResult != null) {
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
      return signedIn;
    } on AuthException catch (failure) {
      if (failure.code == 'NETWORK') {
        lastIssue = '网络不可用，稍后会自动重试';
        return _accessToken != null;
      }
      await _clearLocal();
      return false;
    } on Object {
      await _clearLocal();
      return false;
    }
  }

  /// 尝试通过 [AuthRefreshBackend] 执行持久化刷新。
  ///
  /// 返回 `null` = 未配置或不可用（降级到 vault 路径）；`true/false` = 明确结果。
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
          // **保留令牌、不登出**：一次断网不该把用户踢下线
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

  /// 主动刷新；认证失效会清本地并抛 [AuthException]（调用方显示"请重新登录"）。
  Future<void> refreshTokens() async {
    final String? refresh = _refreshToken ?? await _read(_refreshKey);
    if (refresh == null || refresh.isEmpty || refresh == _legacyPlaceholder) {
      await _clearLocal();
      throw const AuthException('UNAUTHORIZED', '登录已失效，请重新登录套餐账号');
    }
    try {
      final AuthTokens tokens = await _api.refresh(refreshToken: refresh);
      await _persist(tokens, _email ?? '');
    } on AuthException catch (failure) {
      if (failure.code == 'NETWORK') {
        lastIssue = failure.userHint;
        rethrow;
      }
      await _clearLocal();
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

/// 真实 HTTP 实现：`/api/v1/auth/{login,refresh,logout}`。
///
/// 响应容错：服务端信封可能是 `{ok,data:{...}}` 或直接平铺，字段名兼容
/// `access_token` / `accessToken`。
class HttpAuthApi implements AuthApi {
  HttpAuthApi({required this.baseUrl});

  final String baseUrl;

  @override
  Future<AuthTokens> login({required String email, required String password}) =>
      _post('/api/v1/auth/login', <String, dynamic>{
        'email': email,
        'password': password,
      });

  @override
  Future<AuthTokens> refresh({required String refreshToken}) =>
      _post('/api/v1/auth/refresh', <String, dynamic>{
        'refresh_token': refreshToken,
      });

  @override
  Future<void> logout({required String accessToken}) async {
    await _send('/api/v1/auth/logout', <String, dynamic>{},
        accessToken: accessToken);
  }

  Future<AuthTokens> _post(
    String path,
    Map<String, dynamic> body, {
    String? accessToken,
  }) async {
    final Map<String, dynamic> response =
        await _send(path, body, accessToken: accessToken);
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
    String path,
    Map<String, dynamic> body, {
    String? accessToken,
  }) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    final Uri uri = Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}$path');
    try {
      final HttpClientRequest request =
          await client.postUrl(uri).timeout(const Duration(seconds: 10));
      request.headers.contentType = ContentType.json;
      if (accessToken != null) {
        request.headers.set('Authorization', 'Bearer $accessToken');
      }
      request.write(jsonEncode(body));
      final HttpClientResponse response =
          await request.close().timeout(const Duration(seconds: 10));
      final String text = await utf8.decoder.bind(response).join();
      if (response.statusCode == 200 || response.statusCode == 204) {
        if (text.isEmpty) {
          return <String, dynamic>{};
        }
        final Object? decoded = jsonDecode(text);
        return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw const AuthException('WRONG_CREDENTIALS', '邮箱或密码不正确');
      }
      if (response.statusCode >= 500) {
        throw const AuthException('SERVER', '服务端暂时不可用，请稍后重试');
      }
      throw const AuthException('BAD_INPUT', '请求被拒绝，请检查输入');
    } on AuthException {
      rethrow;
    } on Object {
      throw const AuthException('NETWORK', '网络不可达，请检查网络后重试');
    } finally {
      client.close(force: true);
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
