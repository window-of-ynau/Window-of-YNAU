// BYOK 与账号凭据服务（v2 纯 Dart，默认接入 flutter_secure_storage：Android Keystore / Windows DPAPI）。
//
// 设计要点：
// - `status()` 只返回 `{set, masked, degraded, broken, reason}` —— UI 绝不回显明文；
// - `get()` 仅供内部可信模块（如纯 Dart 模型客户端）附加请求头使用，绝不进 UI 或日志；
// - 平台安全存储不可用时返回 `degraded: true` + `reason`，UI 明确显示「本次仅内存生效」。

import 'secrets/secure_secret_backend.dart';

/// 凭据状态（**不含明文**）。
class SecretStatus {
  const SecretStatus({
    required this.set,
    required this.masked,
    this.degraded = false,
    this.broken = false,
    this.reason,
  });

  factory SecretStatus.fromJson(Map<String, dynamic> json) => SecretStatus(
        set: json['set'] == true,
        masked: (json['masked'] as String?) ?? '',
        degraded: json['degraded'] == true,
        broken: json['broken'] == true,
        reason: json['reason'] as String?,
      );

  final bool set;

  /// 形如 `sk-****cdef`
  final String masked;

  /// true = 只存在内存里（重启失效）
  final bool degraded;

  /// 密文存在但解不开（DPAPI / Keystore 失败）：必须提示重新填写，不能当“已配置”。
  final bool broken;
  final String? reason;

  String get display => set ? masked : '未设置';

  /// 降级时的提示文案（后端给 reason 就用它，否则用通用文案）
  String get degradedHint => reason ?? '本次仅内存生效，重启需重新填写';

  /// 是否可用于发请求：已设置且密文可解。
  bool get usable => set && !broken;
}

/// 凭据后端接口（生产用 [SecureStorageSecretBackend]，测试可注入 [MemorySecretBackend] 或自定义 fake）。
abstract class SecretBackend {
  /// 写入；返回状态（含掩码/降级）。
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  });

  Map<String, dynamic> getSecret({
    required String key,
    required String dbPath,
  });

  Map<String, dynamic> deleteSecret({
    required String key,
    required String dbPath,
  });
}

/// 凭据服务：UI 与端侧核心模块统一依赖它。
class SecretService {
  SecretService({SecretBackend? backend, String? dbPath})
      : _backend = backend ?? SecureStorageSecretBackend(),
        _dbPath = dbPath ?? '';

  final SecretBackend _backend;
  final String _dbPath;

  /// BYOK Key 在安全存储里的固定 key 名。
  static const String byokKeyName = 'byok_api_key';

  /// 启动时预热系统安全存储缓存（仅对 [SecureStorageSecretBackend] 生效）。
  Future<void> preload({Iterable<String>? keys}) async {
    final SecretBackend backend = _backend;
    if (backend is SecureStorageSecretBackend) {
      await backend.preload(keys: keys);
    }
  }

  SecretStatus _parse(Map<String, dynamic> json) {
    if (json['ok'] == false) {
      throw SecretException(
        code: (json['code'] as String?) ?? 'INTERNAL',
        message: (json['message'] as String?) ?? '',
      );
    }
    return SecretStatus.fromJson(
      (json['data'] as Map<String, dynamic>?) ?? <String, dynamic>{},
    );
  }

  /// 查询凭据状态（不含明文）。
  Future<SecretStatus> status(String key) async {
    final SecretBackend backend = _backend;
    if (backend is SecureStorageSecretBackend) {
      return backend.status(key);
    }
    return _parse(backend.getSecret(key: key, dbPath: _dbPath));
  }

  /// 读取凭据明文（仅供内部可信请求链路使用，严禁回显到 UI 或日志）。
  Future<String?> get(String key) async {
    final SecretBackend backend = _backend;
    if (backend is SecureStorageSecretBackend) {
      return backend.get(key);
    }
    if (backend is MemorySecretBackend) {
      return backend.get(key);
    }
    return null;
  }

  /// 写入凭据。**调用方不应把明文存到任何 Dart 长期 UI 状态里**。
  Future<SecretStatus> save(String key, String value) async {
    final SecretBackend backend = _backend;
    if (backend is SecureStorageSecretBackend) {
      return backend.save(key, value);
    }
    return _parse(backend.setSecret(key: key, value: value, dbPath: _dbPath));
  }

  Future<bool> delete(String key) async {
    final SecretBackend backend = _backend;
    if (backend is SecureStorageSecretBackend) {
      return backend.delete(key);
    }
    final Map<String, dynamic> json =
        backend.deleteSecret(key: key, dbPath: _dbPath);
    if (json['ok'] == false) {
      throw SecretException(
        code: (json['code'] as String?) ?? 'INTERNAL',
        message: (json['message'] as String?) ?? '',
      );
    }
    return ((json['data'] as Map<String, dynamic>?) ??
            <String, dynamic>{})['deleted'] ==
        true;
  }
}

/// 凭据操作失败（文案按错误码给，不显示原始错误串）。
class SecretException implements Exception {
  const SecretException({required this.code, required this.message});

  final String code;
  final String message;

  String get userHint => switch (code) {
        'BAD_INPUT' => 'Key 名不合法或内容为空/过长',
        'STORAGE' => '凭据存储失败，请重试',
        _ => '保存失败，请稍后重试',
      };

  @override
  String toString() => 'SecretException($code)';
}
