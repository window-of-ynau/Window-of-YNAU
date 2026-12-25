// 端侧核心运行时状态与兼容契约（v2 纯 Dart，零 FFI / 零原生 DLL）。
//
// 客户端已全面迁移至纯 Dart 引擎（sqlite3 + flutter_secure_storage + http + html），
// 不再依赖 `yunong_core.dll` / `libyunong_core.so`，任何 ABI / 平台启动即就绪。

import 'dart:convert';

/// 通用 JSON 信封（供过渡期课表测试 fake 与旧接口兼容使用）。
class CoreEnvelope {
  const CoreEnvelope({required this.ok, this.data, this.code, this.message});

  final bool ok;
  final Map<String, dynamic>? data;
  final String? code;
  final String? message;

  factory CoreEnvelope.parse(String text) {
    final Object? decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('核心返回的不是 JSON 对象');
    }
    final Object? data = decoded['data'];
    return CoreEnvelope(
      ok: decoded['ok'] == true,
      data: data is Map<String, dynamic> ? data : null,
      code: decoded['code'] as String?,
      message: decoded['message'] as String?,
    );
  }
}

/// 课表测试注入接口（生产路径直接使用纯 Dart `PersonalDatabase` + `YnauCampusAdapter`）。
abstract class CoreApi {
  String get version;

  CoreEnvelope importTimetable({
    required String html,
    required String term,
    required String dbPath,
  });

  CoreEnvelope listCourses({required String term, required String dbPath});

  CoreEnvelope listTerms({required String dbPath});

  CoreEnvelope importScheduleJson({
    required String json,
    required String term,
    required String dbPath,
  });

  CoreEnvelope exportIcs({
    required String term,
    required String outPath,
    required String dbPath,
  });

  CoreEnvelope setTermStart({
    required String term,
    required String startsOn,
    required String dbPath,
  });
}

/// 端侧纯 Dart 引擎状态（设置页「关于」常驻展示）。
class CoreStatus {
  /// 纯 Dart 默认就绪态（无 DLL 路径、无 ABI 限制）。
  const CoreStatus.pureDart()
      : ok = true,
        engine = 'pure-dart',
        version = '2.0.0-dart',
        sizeBytes = null,
        detail = '已就绪（pure-dart 2.0.0-dart）';

  /// 测试用构造（可注入失败态或自定义文案，不触发 IO）。
  const CoreStatus.testOnly({
    required this.ok,
    required this.detail,
    this.engine = 'pure-dart',
    this.sizeBytes,
    this.version,
  });

  /// 引擎是否就绪（[ready] 为兼容语义别名）。
  final bool ok;
  bool get ready => ok;

  /// 运行时引擎标识（v2 恒为 `'pure-dart'`）。
  final String engine;

  /// 可读状态说明。
  final String detail;

  /// 可选体积字段（纯 Dart 引擎无外部库，为 `null`；保留给旧测试断言）。
  final int? sizeBytes;

  /// 引擎版本号（v2 默认 `'2.0.0-dart'`）。
  final String? version;

  static CoreStatus? _latest;

  /// 最近一次探测结果（未探测过返回 `null`）。
  static CoreStatus? get latest => _latest;

  /// 测试/启动注入。
  static set debugLatest(CoreStatus? value) => _latest = value;

  /// 探测端侧引擎：v2 纯 Dart 引擎无需 dlopen，恒定返回就绪态。
  static CoreStatus probe() {
    const CoreStatus status = CoreStatus.pureDart();
    _latest = status;
    return status;
  }

  /// 设置页/关于页显示的一行文案。
  String get label {
    if (!ok) {
      return '端侧核心：$detail';
    }
    final int? bytes = sizeBytes;
    if (bytes == null) {
      return '端侧核心：$detail';
    }
    final String size = bytes >= 1024 * 1024
        ? '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB'
        : '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '端侧核心：已就绪（$engine $size）';
  }
}

/// 过渡期兼容异常（供尚未切换的 UI/测试 `on CoreUnavailable` 分支捕获）。
class CoreUnavailable implements Exception {
  const CoreUnavailable(this.detail);

  final String detail;

  @override
  String toString() => '端侧核心未就绪：$detail';
}
