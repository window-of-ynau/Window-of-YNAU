// 端侧安全凭据存储后端（v2 纯 Dart，基于 flutter_secure_storage：Android Keystore + Windows DPAPI）。
//
// 安全约束：
// - 严格校验 key 格式（^[a-z0-9_-]{1,64}$）与 value 长度（1..4096）；
// - 异常信息、状态对象与 `toString()` 绝不包含凭据明文；
// - 兼容旧同步契约 [SecretBackend]（通过预热缓存 + 异步落盘队列与 `flush()`）及 v2 异步 API；
// - 提供可测抽象 [SecureStorageClient]、[InMemorySecureStorageClient] 与 [MemorySecretBackend]，
//   确保离线单测 100% 确定性运行，不依赖平台通道插件。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import '../app_paths.dart';
import '../secret_service.dart';

/// 校验凭据 key 名是否合法（仅允许小写字母、数字、下划线、短横线，长度 1..64）。
bool isValidSecretKey(String key) => RegExp(r'^[a-z0-9_-]{1,64}$').hasMatch(key);

/// 凭据值最大长度（与原 Rust 侧一致）。
const int maxSecretValueLength = 4096;

/// 对凭据明文生成不可逆掩码（如 `sk-****cdef`；长度 <= 8 返回 `****`）。
String maskSecretValue(String value) {
  if (value.isEmpty) {
    return '';
  }
  if (value.length <= 8) {
    return '****';
  }
  return '${value.substring(0, 3)}****${value.substring(value.length - 4)}';
}

/// 推导当前平台的安全存储后端标识。
String defaultSecureStorageBackendName() {
  if (Platform.isWindows) {
    return 'windows-dpapi';
  }
  if (Platform.isAndroid) {
    return 'android-keystore';
  }
  if (Platform.isIOS || Platform.isMacOS) {
    return 'apple-keychain';
  }
  if (Platform.isLinux) {
    return 'linux-secret-service';
  }
  return 'flutter_secure_storage';
}

/// 扩展版凭据状态（兼容 [SecretStatus]，附带 [present] 别名与 [backend] 标识，永不含明文）。
class SecureSecretStatus extends SecretStatus {
  const SecureSecretStatus({
    required super.set,
    required super.masked,
    required this.backend,
    super.degraded = false,
    super.broken = false,
    super.reason,
  });

  /// 后端标识（如 `windows-dpapi` / `android-keystore` / `flutter_secure_storage` / `memory`）。
  final String backend;

  /// 是否已存在该凭据（与 [set] 等价）。
  bool get present => set;

  Map<String, dynamic> toDataJson() => <String, dynamic>{
        'set': set,
        'present': present,
        'masked': masked,
        'backend': backend,
        'degraded': degraded,
        'broken': broken,
        if (reason != null) 'reason': reason,
      };

  @override
  String toString() =>
      'SecureSecretStatus(present: $present, masked: $masked, backend: $backend, '
      'degraded: $degraded, broken: $broken)';
}

/// 底层安全存储客户端抽象（可替换为 [FlutterSecureStorageClient] 或测试用 [InMemorySecureStorageClient]）。
abstract class SecureStorageClient {
  Future<void> write({required String key, required String value});
  Future<String?> read({required String key});
  Future<void> delete({required String key});
  Future<Map<String, String>> readAll();
}

/// 生产实现：通过原生 MethodChannel `yunong/secure_storage` 接入
/// Windows DPAPI（CryptProtectData，零 ATL 依赖，落 `<secretsDir>/<hash>.dpapi`）
/// 与 Android KeyStore（AES-256-GCM + 私有 SharedPreferences）。
class FlutterSecureStorageClient implements SecureStorageClient {
  FlutterSecureStorageClient({
    MethodChannel? channel,
    this.keyPrefix = 'yunong.secret.',
    String Function()? secretsDirProvider,
  })  : _channel = channel ?? const MethodChannel('yunong/secure_storage'),
        _secretsDirProvider = secretsDirProvider;

  final MethodChannel _channel;
  final String keyPrefix;
  final String Function()? _secretsDirProvider;

  String _scopedKey(String key) => '$keyPrefix$key';

  String _secretsDir() => _secretsDirProvider?.call() ?? AppPaths.secretsDir;

  File _dpapiFileFor(String scopedKey) {
    final String digest = sha256.convert(utf8.encode(scopedKey)).toString();
    return File('${_secretsDir()}${Platform.pathSeparator}$digest.dpapi');
  }

  @override
  Future<void> write({required String key, required String value}) async {
    final String scoped = _scopedKey(key);
    if (Platform.isWindows) {
      final Uint8List plain = Uint8List.fromList(
        utf8.encode(jsonEncode(<String, String>{'k': scoped, 'v': value})),
      );
      final Uint8List? protected = await _channel.invokeMethod<Uint8List>(
        'protect',
        <String, Object>{'bytes': plain},
      );
      if (protected == null || protected.isEmpty) {
        throw PlatformException(
          code: 'DPAPI_PROTECT_FAILED',
          message: 'Empty protected payload',
        );
      }
      final Directory dir = Directory(_secretsDir());
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
      final File target = _dpapiFileFor(scoped);
      final File tmp = File('${target.path}.tmp');
      await tmp.writeAsBytes(protected, flush: true);
      await tmp.rename(target.path);
      return;
    }
    await _channel.invokeMethod<void>(
      'write',
      <String, Object>{'key': scoped, 'value': value},
    );
  }

  @override
  Future<String?> read({required String key}) async {
    final String scoped = _scopedKey(key);
    if (Platform.isWindows) {
      final File file = _dpapiFileFor(scoped);
      if (!file.existsSync()) {
        return null;
      }
      final Uint8List cipher = await file.readAsBytes();
      final Uint8List? plain = await _channel.invokeMethod<Uint8List>(
        'unprotect',
        <String, Object>{'bytes': cipher},
      );
      if (plain == null) {
        return null;
      }
      final Object? decoded = jsonDecode(utf8.decode(plain));
      if (decoded is Map<String, dynamic> && decoded['k'] == scoped) {
        final Object? val = decoded['v'];
        return val is String ? val : null;
      }
      return null;
    }
    return _channel.invokeMethod<String>(
      'read',
      <String, Object>{'key': scoped},
    );
  }

  @override
  Future<void> delete({required String key}) async {
    final String scoped = _scopedKey(key);
    if (Platform.isWindows) {
      final File file = _dpapiFileFor(scoped);
      if (file.existsSync()) {
        await file.delete();
      }
      return;
    }
    await _channel.invokeMethod<void>(
      'delete',
      <String, Object>{'key': scoped},
    );
  }

  @override
  Future<Map<String, String>> readAll() async {
    if (Platform.isWindows) {
      final Directory dir = Directory(_secretsDir());
      if (!dir.existsSync()) {
        return <String, String>{};
      }
      final Map<String, String> scoped = <String, String>{};
      await for (final FileSystemEntity entity in dir.list()) {
        if (entity is! File || !entity.path.endsWith('.dpapi')) {
          continue;
        }
        try {
          final Uint8List cipher = await entity.readAsBytes();
          final Uint8List? plain = await _channel.invokeMethod<Uint8List>(
            'unprotect',
            <String, Object>{'bytes': cipher},
          );
          if (plain == null) {
            continue;
          }
          final Object? decoded = jsonDecode(utf8.decode(plain));
          if (decoded is Map<String, dynamic>) {
            final Object? k = decoded['k'];
            final Object? v = decoded['v'];
            if (k is String && v is String && k.startsWith(keyPrefix)) {
              scoped[k.substring(keyPrefix.length)] = v;
            }
          }
        } on MissingPluginException {
          rethrow;
        } on Object {
          // Ignore single corrupted entry without blocking other secrets.
        }
      }
      return scoped;
    }
    final Map<Object?, Object?>? raw =
        await _channel.invokeMapMethod<Object?, Object?>('readAll');
    final Map<String, String> scoped = <String, String>{};
    if (raw != null) {
      for (final MapEntry<Object?, Object?> entry in raw.entries) {
        final Object? k = entry.key;
        final Object? v = entry.value;
        if (k is String && v is String && k.startsWith(keyPrefix)) {
          scoped[k.substring(keyPrefix.length)] = v;
        }
      }
    }
    return scoped;
  }
}

/// 确定性内存客户端（单测用，支持故障注入验证降级与损坏态）。
class InMemorySecureStorageClient implements SecureStorageClient {
  InMemorySecureStorageClient({
    Map<String, String>? initialValues,
    this.failWrites = false,
    this.failReads = false,
    this.failDeletes = false,
    this.failureMessage = 'simulated platform keystore error',
  }) : _store = <String, String>{...?initialValues};

  final Map<String, String> _store;
  bool failWrites;
  bool failReads;
  bool failDeletes;
  String failureMessage;

  Map<String, String> get rawEntries => Map<String, String>.unmodifiable(_store);

  @override
  Future<void> write({required String key, required String value}) async {
    if (failWrites) {
      throw StateError(failureMessage);
    }
    _store[key] = value;
  }

  @override
  Future<String?> read({required String key}) async {
    if (failReads) {
      throw StateError(failureMessage);
    }
    return _store[key];
  }

  @override
  Future<void> delete({required String key}) async {
    if (failDeletes) {
      throw StateError(failureMessage);
    }
    _store.remove(key);
  }

  @override
  Future<Map<String, String>> readAll() async {
    if (failReads) {
      throw StateError(failureMessage);
    }
    return Map<String, String>.from(_store);
  }
}

/// 安全凭据后端：同时实现同步 [SecretBackend] 与 v2 异步凭据操作。
class SecureStorageSecretBackend implements SecretBackend {
  SecureStorageSecretBackend({
    SecureStorageClient? client,
    String? backendName,
    this.degradeOnWriteFailure = true,
  })  : _client = client ?? FlutterSecureStorageClient(),
        backendName = backendName ?? defaultSecureStorageBackendName();

  final SecureStorageClient _client;

  /// 当前后端名称（如 `windows-dpapi` / `android-keystore` / `flutter_secure_storage`）。
  final String backendName;

  /// 当平台安全存储不可写时，是否允许降级为仅内存态并标记 `degraded: true`。
  final bool degradeOnWriteFailure;

  final Map<String, String> _cache = <String, String>{};
  final Set<String> _degradedKeys = <String>{};
  final Set<String> _brokenKeys = <String>{};
  final Map<String, String> _reasons = <String, String>{};
  Future<void> _pendingChain = Future<void>.value();

  /// 从安全存储预热缓存（建议在应用启动阶段调用一次，确保同步 `SecretService` 立即读取到已存凭据）。
  Future<void> preload({Iterable<String>? keys}) async {
    if (keys == null) {
      try {
        final Map<String, String> all = await _client.readAll();
        for (final MapEntry<String, String> entry in all.entries) {
          if (isValidSecretKey(entry.key) && entry.value.isNotEmpty) {
            _cache[entry.key] = entry.value;
            _brokenKeys.remove(entry.key);
            _degradedKeys.remove(entry.key);
            _reasons.remove(entry.key);
          }
        }
      } on Object {
        // 平台读全部失败时不抛明文，由具体 key 的读取按需报告损坏/不可用态。
      }
      return;
    }

    for (final String key in keys) {
      if (!isValidSecretKey(key)) {
        continue;
      }
      await status(key);
    }
  }

  /// 等待所有通过同步 [SecretBackend] 接口触发的后台写入/删除落盘完成。
  Future<void> flush() => _pendingChain;

  void _validateKeyOrThrow(String key) {
    if (!isValidSecretKey(key)) {
      throw const SecretException(
        code: 'BAD_INPUT',
        message: 'invalid secret key format',
      );
    }
  }

  void _validateValueOrThrow(String value) {
    if (value.trim().isEmpty) {
      throw const SecretException(
        code: 'BAD_INPUT',
        message: 'secret value must not be empty',
      );
    }
    if (value.length > maxSecretValueLength) {
      throw const SecretException(
        code: 'BAD_INPUT',
        message: 'secret value exceeds maximum length',
      );
    }
  }

  /// 异步保存凭据并落盘到系统安全存储，返回不含明文的 [SecureSecretStatus]。
  Future<SecureSecretStatus> save(String key, String value) async {
    _validateKeyOrThrow(key);
    _validateValueOrThrow(value);

    _cache[key] = value;
    _brokenKeys.remove(key);

    try {
      await _client.write(key: key, value: value);
      _degradedKeys.remove(key);
      _reasons.remove(key);
      return SecureSecretStatus(
        set: true,
        masked: maskSecretValue(value),
        backend: backendName,
      );
    } on Object {
      if (!degradeOnWriteFailure) {
        _cache.remove(key);
        throw const SecretException(
          code: 'STORAGE',
          message: 'secure storage write failed',
        );
      }
      const String reason = '系统安全存储不可用，本次仅内存生效，重启需重新填写';
      _degradedKeys.add(key);
      _reasons[key] = reason;
      return SecureSecretStatus(
        set: true,
        masked: maskSecretValue(value),
        backend: backendName,
        degraded: true,
        reason: reason,
      );
    }
  }

  /// 异步读取凭据明文（仅供可信内部模块如 LLM HTTP 客户端附带请求头使用，禁止回显到 UI/日志）。
  Future<String?> get(String key) async {
    _validateKeyOrThrow(key);
    if (_degradedKeys.contains(key)) {
      return _cache[key];
    }
    try {
      final String? value = await _client.read(key: key);
      _brokenKeys.remove(key);
      if (value == null || value.isEmpty) {
        _cache.remove(key);
        return null;
      }
      _cache[key] = value;
      return value;
    } on MissingPluginException {
      return _cache[key];
    } on Object {
      _brokenKeys.add(key);
      _reasons[key] = '安全存储密文无法解密，请重新填写凭据';
      throw const SecretException(
        code: 'STORAGE',
        message: 'secure storage read failed',
      );
    }
  }

  /// 异步查询凭据状态（永不返回明文）。
  Future<SecureSecretStatus> status(String key) async {
    _validateKeyOrThrow(key);
    if (_degradedKeys.contains(key)) {
      final String? cached = _cache[key];
      return SecureSecretStatus(
        set: cached != null && cached.isNotEmpty,
        masked: cached == null ? '' : maskSecretValue(cached),
        backend: backendName,
        degraded: true,
        reason: _reasons[key] ?? '本次仅内存生效，重启需重新填写',
      );
    }
    try {
      final String? value = await _client.read(key: key);
      _brokenKeys.remove(key);
      _reasons.remove(key);
      if (value == null || value.isEmpty) {
        _cache.remove(key);
        return SecureSecretStatus(
          set: false,
          masked: '',
          backend: backendName,
        );
      }
      _cache[key] = value;
      return SecureSecretStatus(
        set: true,
        masked: maskSecretValue(value),
        backend: backendName,
      );
    } on MissingPluginException {
      final String? cached = _cache[key];
      return SecureSecretStatus(
        set: cached != null && cached.isNotEmpty,
        masked: cached == null ? '' : maskSecretValue(cached),
        backend: backendName,
      );
    } on Object {
      _brokenKeys.add(key);
      const String reason = '安全存储密文无法解密，请重新填写凭据';
      _reasons[key] = reason;
      return SecureSecretStatus(
        set: true,
        masked: '****',
        backend: backendName,
        broken: true,
        reason: reason,
      );
    }
  }

  /// 异步删除凭据（幂等）。
  Future<bool> delete(String key) async {
    _validateKeyOrThrow(key);
    final bool hadCached = _cache.remove(key) != null;
    final bool wasDegraded = _degradedKeys.remove(key);
    final bool wasBroken = _brokenKeys.remove(key);
    _reasons.remove(key);

    bool existedInStorage = false;
    try {
      final String? existing = await _client.read(key: key);
      existedInStorage = existing != null && existing.isNotEmpty;
    } on Object {
      existedInStorage = wasBroken;
    }

    try {
      await _client.delete(key: key);
    } on Object {
      if (!wasDegraded) {
        throw const SecretException(
          code: 'STORAGE',
          message: 'secure storage delete failed',
        );
      }
    }
    return hadCached || existedInStorage || wasBroken;
  }

  void _enqueue(Future<void> Function() op) {
    _pendingChain = _pendingChain.then((_) => op()).catchError((Object _) {
      // 错误已在 op 内部转换为状态标记，避免未捕获异步异常。
    });
  }

  // ---------------------------------------------------------------------------
  // SecretBackend 同步契约适配（与既有 SecretService 零改动对接）
  // ---------------------------------------------------------------------------

  @override
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  }) {
    if (!isValidSecretKey(key)) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': 'key 不合法',
      };
    }
    if (value.trim().isEmpty) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': '值不能为空',
      };
    }
    if (value.length > maxSecretValueLength) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': '值超长',
      };
    }

    _cache[key] = value;
    _brokenKeys.remove(key);
    _enqueue(() async {
      try {
        await _client.write(key: key, value: value);
        _degradedKeys.remove(key);
        _reasons.remove(key);
      } on Object {
        if (degradeOnWriteFailure) {
          _degradedKeys.add(key);
          _reasons[key] = '系统安全存储不可用，本次仅内存生效，重启需重新填写';
        }
      }
    });

    final SecureSecretStatus snapshot = SecureSecretStatus(
      set: true,
      masked: maskSecretValue(value),
      backend: backendName,
      degraded: _degradedKeys.contains(key),
      reason: _reasons[key],
    );
    return <String, dynamic>{'ok': true, 'data': snapshot.toDataJson()};
  }

  @override
  Map<String, dynamic> getSecret({
    required String key,
    required String dbPath,
  }) {
    if (!isValidSecretKey(key)) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': 'key 不合法',
      };
    }
    final bool broken = _brokenKeys.contains(key);
    final String? value = _cache[key];
    final bool present = broken || (value != null && value.isNotEmpty);
    final SecureSecretStatus snapshot = SecureSecretStatus(
      set: present,
      masked: broken ? '****' : (value == null ? '' : maskSecretValue(value)),
      backend: backendName,
      degraded: _degradedKeys.contains(key),
      broken: broken,
      reason: _reasons[key],
    );
    return <String, dynamic>{'ok': true, 'data': snapshot.toDataJson()};
  }

  @override
  Map<String, dynamic> deleteSecret({
    required String key,
    required String dbPath,
  }) {
    if (!isValidSecretKey(key)) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': 'key 不合法',
      };
    }
    final bool deleted = _cache.remove(key) != null || _brokenKeys.remove(key);
    _degradedKeys.remove(key);
    _reasons.remove(key);
    _enqueue(() async {
      try {
        await _client.delete(key: key);
      } on Object {
        // 删除失败不回放明文
      }
    });
    return <String, dynamic>{
      'ok': true,
      'data': <String, dynamic>{'deleted': deleted},
    };
  }

  @override
  String toString() =>
      'SecureStorageSecretBackend(backend: $backendName, cachedKeys: ${_cache.length})';
}

/// 纯内存凭据后端（测试或无持久化降级场景用，绝不暴露明文到 `toString()` / 异常）。
class MemorySecretBackend implements SecretBackend {
  MemorySecretBackend({
    this.degraded = false,
    this.backendName = 'memory',
    this.degradedReason = '本次仅内存生效，重启需重新填写',
  });

  final bool degraded;
  final String backendName;
  final String degradedReason;
  final Map<String, String> _entries = <String, String>{};

  Future<SecureSecretStatus> save(String key, String value) async {
    if (!isValidSecretKey(key)) {
      throw const SecretException(
        code: 'BAD_INPUT',
        message: 'invalid secret key format',
      );
    }
    if (value.trim().isEmpty || value.length > maxSecretValueLength) {
      throw const SecretException(
        code: 'BAD_INPUT',
        message: 'invalid secret value length',
      );
    }
    _entries[key] = value;
    return SecureSecretStatus(
      set: true,
      masked: maskSecretValue(value),
      backend: backendName,
      degraded: degraded,
      reason: degraded ? degradedReason : null,
    );
  }

  Future<String?> get(String key) async {
    if (!isValidSecretKey(key)) {
      throw const SecretException(
        code: 'BAD_INPUT',
        message: 'invalid secret key format',
      );
    }
    return _entries[key];
  }

  Future<SecureSecretStatus> status(String key) async {
    if (!isValidSecretKey(key)) {
      throw const SecretException(
        code: 'BAD_INPUT',
        message: 'invalid secret key format',
      );
    }
    final String? value = _entries[key];
    return SecureSecretStatus(
      set: value != null && value.isNotEmpty,
      masked: value == null ? '' : maskSecretValue(value),
      backend: backendName,
      degraded: degraded,
      reason: degraded ? degradedReason : null,
    );
  }

  Future<bool> delete(String key) async {
    if (!isValidSecretKey(key)) {
      throw const SecretException(
        code: 'BAD_INPUT',
        message: 'invalid secret key format',
      );
    }
    return _entries.remove(key) != null;
  }

  @override
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  }) {
    if (!isValidSecretKey(key)) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': 'key 不合法',
      };
    }
    if (value.trim().isEmpty) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': '值不能为空',
      };
    }
    if (value.length > maxSecretValueLength) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': '值超长',
      };
    }
    _entries[key] = value;
    final SecureSecretStatus status = SecureSecretStatus(
      set: true,
      masked: maskSecretValue(value),
      backend: backendName,
      degraded: degraded,
      reason: degraded ? degradedReason : null,
    );
    return <String, dynamic>{'ok': true, 'data': status.toDataJson()};
  }

  @override
  Map<String, dynamic> getSecret({
    required String key,
    required String dbPath,
  }) {
    if (!isValidSecretKey(key)) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': 'key 不合法',
      };
    }
    final String? value = _entries[key];
    final SecureSecretStatus status = SecureSecretStatus(
      set: value != null && value.isNotEmpty,
      masked: value == null ? '' : maskSecretValue(value),
      backend: backendName,
      degraded: degraded,
      reason: degraded ? degradedReason : null,
    );
    return <String, dynamic>{'ok': true, 'data': status.toDataJson()};
  }

  @override
  Map<String, dynamic> deleteSecret({
    required String key,
    required String dbPath,
  }) {
    if (!isValidSecretKey(key)) {
      return <String, dynamic>{
        'ok': false,
        'code': 'BAD_INPUT',
        'message': 'key 不合法',
      };
    }
    return <String, dynamic>{
      'ok': true,
      'data': <String, dynamic>{'deleted': _entries.remove(key) != null},
    };
  }

  @override
  String toString() =>
      'MemorySecretBackend(backend: $backendName, count: ${_entries.length}, degraded: $degraded)';
}
