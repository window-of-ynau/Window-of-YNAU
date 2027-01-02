// 课表领域模型 + 服务层 + 校务取数接口（v2 纯 Dart）。
//
// 分层：
//   SchoolFetcher（WebView/调试导入）→ 页面 HTML / 门户周 JSON
//        ↓
//   TimetableService（这里）：纯 Dart DOM/JSON 解析（YnauCampusAdapter）
//     + 统一 SQLite 个人库（PersonalDatabase：`personal.db`）
//     + RFC 5545 ICS 导出（ics_exporter.dart）
//
// 隐私（ADR-02 / ADR-11）：这里**不碰 Cookie**，也不打印 HTML；
// 落库的只有结构化课程。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;

import '../adapters/campus_ynau/ynau_campus_adapter.dart';
import '../campus/capture_cache.dart';
import '../campus/portal_api.dart';
import '../l10n/strings.dart';
import 'app_paths.dart';
import 'calendar/ics_exporter.dart';
import 'calendar/timetable_parser.dart';
import 'calendar/week_parser.dart';
import 'core_status.dart';
import 'db/personal_database.dart';

/// 一门已入库的课。
class StoredCourse {
  const StoredCourse({
    required this.id,
    required this.term,
    required this.name,
    required this.weekday,
    required this.startPeriod,
    required this.endPeriod,
    required this.weeks,
    this.room,
    this.teacher,
  });

  final int id;
  final String term;
  final String name;

  /// 1 = 周一 … 7 = 周日
  final int weekday;
  final int startPeriod;
  final int endPeriod;
  final String weeks;
  final String? room;
  final String? teacher;

  factory StoredCourse.fromJson(Map<String, dynamic> json) => StoredCourse(
        id: json['id'] as int? ?? 0,
        term: json['term'] as String? ?? '',
        name: json['name'] as String? ?? '',
        weekday: json['weekday'] as int? ?? 1,
        startPeriod: json['start_period'] as int? ?? 0,
        endPeriod: json['end_period'] as int? ?? 0,
        weeks: json['weeks'] as String? ?? '',
        room: json['room'] as String?,
        teacher: json['teacher'] as String?,
      );

  String get weekdayLabel =>
      const <String>['一', '二', '三', '四', '五', '六', '日'][(weekday - 1).clamp(0, 6)];

  String get periodLabel => '第 $startPeriod-$endPeriod 节';
}

/// 一次导入的结果。
class ImportOutcome {
  const ImportOutcome({
    required this.term,
    required this.imported,
    required this.warnings,
  });

  final String term;
  final int imported;

  /// 解析告警（"解析不完整，请核对后反馈"），不影响已入库课程。
  final List<String> warnings;
}

/// 门户周数据入库的结果（W6）。
class ScheduleImportOutcome {
  const ScheduleImportOutcome({
    required this.term,
    required this.imported,
    required this.warnings,
    required this.weeksSeen,
    required this.missingWeeks,
    required this.partial,
    this.weekcount,
  });

  final String term;
  final int imported;
  final List<String> warnings;
  final List<int> weeksSeen;
  final List<int> missingWeeks;

  /// 部分周没拉到但仍入库（不整体失败）
  final bool partial;
  final int? weekcount;
}

/// 一次 ICS 导出的结果。
class IcsExportResult {
  const IcsExportResult({required this.path, required this.events});

  final String path;

  /// 展开后的独立事件数（= 课程 × 周次；0 表示这学期还没排课）
  final int events;
}

/// 导出文件名（纯函数，便于单测）：`云农之窗-课表-<term>.ics`。
/// 对 `term` 做路径穿越与非法文件名字符清理，防止越出导出目录。
String icsFileName(String term) {
  final String safe = term
      .trim()
      .replaceAll('..', '_')
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
  final String label = safe.isEmpty ? 'timetable' : safe;
  return '云农之窗-课表-$label.ics';
}

/// 不静默覆盖：目标已存在时依次尝试 `… (2).ics`、`… (3).ics`（最多到 99）。
///
/// `exists` 由调用方注入（生产用 `File(...).existsSync()`），单测可以完全离线。
String uniqueIcsPath({
  required String directory,
  required String fileName,
  required bool Function(String path) exists,
  int maxAttempts = 99,
}) {
  final String separator =
      directory.endsWith('/') || directory.endsWith(r'\') ? '' : Platform.pathSeparator;
  final String base =
      fileName.endsWith('.ics') ? fileName.substring(0, fileName.length - 4) : fileName;
  String candidate = '$directory$separator$fileName';
  int attempt = 2;
  while (exists(candidate)) {
    if (attempt > maxAttempts) {
      throw const TimetableException(
        code: 'EXPORT_PATH_BUSY',
        userHint: '导出目录里同名文件太多了，请清理后重试',
        message: 'too many existing ics files',
      );
    }
    candidate = '$directory$separator$base ($attempt).ics';
    attempt += 1;
  }
  return candidate;
}

/// 学期一条记录（`starts_on` 是用户确认过的开学日，空串=未确认）。
class TermSummary {
  const TermSummary({required this.term, required this.startsOn});

  final String term;
  final String startsOn;

  bool get hasStart => startsOn.isNotEmpty;
}

/// 课表相关的用户可见失败。
///
/// `userHint` 是**大字号给用户看的那句**；`message` 是原始细节（小字/日志）。
class TimetableException implements Exception {
  const TimetableException({
    required this.code,
    required this.userHint,
    required this.message,
    this.showRaw = true,
  });

  final String code;
  final String userHint;
  final String message;

  /// 是否允许 UI 展开原始错误串（导出类错误恒 false：只给可读文案）。
  final bool showRaw;

  @override
  String toString() => 'TimetableException($code): $message';
}

/// 从"错误码 + 原始信息"生成用户可见提示。
///
/// 这条映射是全 app 唯一的：**解析失败绝不能显示成空课表**。
TimetableException describeFailure(String? code, String? message) {
  final String detail = message?.trim().isNotEmpty == true ? message! : '未知原因';
  switch (code) {
    case 'PARSE_FAILED':
      return TimetableException(
        code: code!,
        userHint: '学校页面可能已更新，请反馈',
        message: detail,
      );
    case 'CARD_NOT_FOUND':
      return TimetableException(
        code: code!,
        userHint: '没抓到课表接口：请先在门户里打开一次课表卡片',
        message: detail,
      );
    case 'AUTH_REQUIRED':
      return TimetableException(
        code: code!,
        userHint: '登录态已失效，请重新登录',
        message: detail,
      );
    case 'TERM_START_UNKNOWN':
      return TimetableException(
        code: code!,
        userHint: '本学期的第 1 周日期还没确认，无法换算具体日期',
        message: detail,
      );
    case 'PARSE_EMPTY':
      return TimetableException(
        code: code!,
        userHint: '未解析到课程：请确认本学期是否已排课',
        message: detail,
      );
    case 'BAD_INPUT':
      return TimetableException(
        code: code!,
        userHint: '内容为空或格式不合法，请重新确认',
        message: detail,
      );
    case 'STORAGE':
      return TimetableException(
        code: code!,
        userHint: CommonS.localSaveFailed,
        message: detail,
      );
    case 'TERM_START_WRITE_FAILED':
      return TimetableException(
        code: code!,
        userHint: CommonS.localSaveFailed,
        message: detail,
      );
    default:
      return TimetableException(
        code: code ?? 'INTERNAL',
        userHint: '内部错误，请稍后重试',
        message: detail,
      );
  }
}

/// 导出失败只给用户可读提示：原始异常串留在日志/诊断里，不进失败卡片。
TimetableException readableExportFailure(TimetableException failure) => TimetableException(
      code: failure.code,
      userHint: failure.userHint,
      message: failure.message,
      showRaw: false,
    );

/// 校务页面取数入口（WebView 版 / 调试导入都实现它）。
abstract class SchoolFetcher {
  /// 打开校务入口、等用户登录、抓取课表页 **HTML 原文**。
  Future<FetchedPage> fetchTimetablePage({required String entryUrl});

  /// W6 新形态：直接取门户周数据（默认不支持 → 调用方退回 HTML 路径）。
  Future<ScheduleApiResult> fetchSchedule({required String entryUrl, String? term}) =>
      Future<ScheduleApiResult>.error(
        UnsupportedError('该取数实现不支持门户接口，请退回 HTML 路径'),
      );

  /// 这个实现当前能不能用（Windows 上 WebView 未初始化时 UI 要给出解释）。
  bool get isAvailable;

  /// 不可用时的原因（直接显示给用户）。
  String? get unavailableReason;
}

/// 一次抓取的结果。
class FetchedPage {
  const FetchedPage({required this.html, required this.url});

  final String html;
  final String url;
}

/// 取数失败（未登录 / 页面改版 / 用户取消）。
class FetchException implements Exception {
  const FetchException({required this.code, required this.userHint, this.message});

  final String code;
  final String userHint;
  final String? message;

  @override
  String toString() => 'FetchException($code): ${message ?? userHint}';
}

/// 【t146】抓取重试：HTML 太短 / 不含课表关键字时，**间隔 [delay] 自动重试一次**。
Future<HtmlFetchAttempt> fetchHtmlWithRetry({
  required Future<String> Function() fetch,
  Duration delay = const Duration(milliseconds: 800),
  int minLength = 2000,
  int maxAttempts = 2,
}) async {
  HtmlFetchAttempt attempt = const HtmlFetchAttempt(html: '', tries: 0);
  for (int i = 0; i < maxAttempts; i++) {
    final String html = await fetch();
    attempt = HtmlFetchAttempt(html: html, tries: i + 1);
    if (!attempt.looksEmpty(minLength: minLength)) {
      return attempt;
    }
    if (i + 1 < maxAttempts) {
      await Future<void>.delayed(delay);
    }
  }
  return attempt;
}

/// 一次 HTML 抓取的结果（含诊断信息，**不记录原始 HTML**）。
class HtmlFetchAttempt {
  const HtmlFetchAttempt({required this.html, required this.tries});

  final String html;

  /// 第几次尝试（1 = 首次）。
  final int tries;

  int get length => html.length;

  /// 是否含课表关键字（既用于诊断，也用于判断是否需要重试）。
  bool get hasTimetableMark =>
      RegExp(r'timetable|课程|节次|课表|周次', caseSensitive: false).hasMatch(html);

  /// "空壳"：太短或不含课表关键字。
  bool looksEmpty({int minLength = 2000}) => length < minLength || !hasTimetableMark;

  /// 诊断行：`html 长度=N / 是否含课表关键字=true|false（第 N 次）`
  String get diagnostics =>
      'html 长度=$length / 是否含课表关键字=$hasTimetableMark（第 $tries 次）';
}

/// 【t151】`PARSE_EMPTY`（解析出 0 门课）也要可重试：最多 3 次（首发 + 2 次重试），间隔 800ms。
Future<ParseRetryResult> importHtmlWithParseRetry({
  required Future<String> Function() fetchHtml,
  required Future<ImportOutcome> Function(String html) importHtml,
  int maxAttempts = 3,
  Duration delay = const Duration(milliseconds: 800),
  int Function(String html)? rowCountOf,
}) async {
  final List<ParseAttempt> attempts = <ParseAttempt>[];
  String html = '';
  ImportOutcome? lastOutcome;
  for (int i = 1; i <= maxAttempts; i++) {
    try {
      html = await fetchHtml();
    } on Object {
      // 取不到就用上一次的 html 再解析一次（比直接失败更有用）
    }
    lastOutcome = await importHtml(html);
    attempts.add(ParseAttempt(
      index: i,
      htmlLength: html.length,
      rowCount: rowCountOf?.call(html) ?? -1,
      parseEmpty: lastOutcome.imported == 0,
    ));
    if (lastOutcome.imported > 0) {
      return ParseRetryResult(outcome: lastOutcome, attempts: attempts);
    }
    if (i < maxAttempts) {
      await Future<void>.delayed(delay);
    }
  }
  return ParseRetryResult(outcome: lastOutcome!, attempts: attempts);
}

/// 一次解析尝试的记录（诊断用，不含 HTML 原文）。
class ParseAttempt {
  const ParseAttempt({
    required this.index,
    required this.htmlLength,
    required this.rowCount,
    required this.parseEmpty,
  });

  final int index;
  final int htmlLength;
  final int rowCount;
  final bool parseEmpty;

  String get diagnostics =>
      '第 $index 次：html 长度=$htmlLength / 课程行数=${rowCount < 0 ? '未知' : rowCount} / '
      'PARSE_EMPTY=${parseEmpty ? '是' : '否'}';
}

/// 带重试的导入结果。
class ParseRetryResult {
  const ParseRetryResult({required this.outcome, required this.attempts});

  final ImportOutcome outcome;
  final List<ParseAttempt> attempts;

  bool get ok => outcome.imported > 0;

  String get diagnostics {
    final String detail = attempts.map((ParseAttempt a) => a.diagnostics).join('；');
    final String cardId = describeCachedCardId();
    return '$detail；$cardId';
  }
}

/// 课表服务：纯 Dart 解析 + 统一 `personal.db` 落库与查询 + RFC 5545 ICS 导出。
class TimetableService {
  TimetableService({
    CoreApi? core,
    PersonalDatabase? database,
    YnauCampusAdapter? adapter,
    String? dbPath,
    String? exportDir,
    bool Function(String path)? pathExists,
  })  : _core = core,
        _injectedDb = database,
        _adapter = adapter ?? const YnauCampusAdapter(),
        _dbPath = dbPath,
        _exportDir = exportDir,
        _pathExists = pathExists;

  /// 可选测试注入（旧 widget 测试 fake）；生产恒为 `null`，走 100% 纯 Dart 路径。
  final CoreApi? _core;
  final PersonalDatabase? _injectedDb;
  final YnauCampusAdapter _adapter;
  final String? _dbPath;
  final String? _exportDir;
  final bool Function(String path)? _pathExists;

  /// 数据库路径：与聊天 / 记忆 / 搜索共用统一 `personal.db`（[AppPaths.databasePath]）。
  String get dbPath {
    final String? override = _dbPath;
    if (override != null && override.trim().isNotEmpty) {
      return override;
    }
    return AppPaths.databasePath;
  }

  PersonalDatabase _openDb() {
    final PersonalDatabase? injected = _injectedDb;
    if (injected != null) {
      return injected;
    }
    return PersonalDatabasePool.open(dbPath);
  }

  static List<CourseDraft> _toCourseDrafts(List<StoredCourse> courses) {
    return courses.map((StoredCourse c) {
      final List<int> parsedWeeks = parseWeeks(c.weeks);
      return CourseDraft(
        name: c.name,
        teacher: c.teacher ?? '',
        room: c.room ?? '',
        weekday: c.weekday,
        startSection: c.startPeriod,
        endSection: c.endPeriod,
        weeks: parsedWeeks,
        rawWeeks: c.weeks,
      );
    }).toList(growable: false);
  }

  /// 导入一份课表 HTML（WebView 抓取或调试粘贴都走这里）。
  Future<ImportOutcome> importHtml({
    required String html,
    required String term,
  }) async {
    final CoreApi? legacyCore = _core;
    if (legacyCore != null) {
      return _importHtmlLegacy(legacyCore, html: html, term: term);
    }

    final String trimmedTerm = term.trim();
    if (trimmedTerm.isEmpty) {
      throw describeFailure('BAD_INPUT', '学期不能为空');
    }

    final TimetableParseResult parsed;
    try {
      parsed = _adapter.parseHtml(html, term: trimmedTerm);
    } on TimetableParseException catch (err) {
      throw err.toTimetableException();
    } on Object catch (err) {
      throw describeFailure('PARSE_FAILED', '课表解析失败：$err');
    }

    try {
      final PersonalDatabase db = _openDb();
      final int imported = db.replaceCoursesForTerm(
        term: trimmedTerm,
        courses: _toCourseDrafts(parsed.courses),
      );
      return ImportOutcome(
        term: trimmedTerm,
        imported: imported,
        warnings: parsed.warnings,
      );
    } on TimetableException {
      rethrow;
    } on Object catch (err) {
      throw describeFailure('STORAGE', '保存课表到本地数据库失败：$err（数据库：$dbPath）');
    }
  }

  Future<ImportOutcome> _importHtmlLegacy(
    CoreApi library, {
    required String html,
    required String term,
  }) async {
    final CoreEnvelope envelope;
    try {
      envelope = library.importTimetable(
        html: html,
        term: term,
        dbPath: dbPath,
      );
    } on CoreUnavailable {
      rethrow;
    } on Object catch (err) {
      throw describeFailure('INTERNAL', '调用端侧核心失败：$err');
    }
    if (!envelope.ok) {
      throw describeFailure(envelope.code, envelope.message);
    }
    final Map<String, dynamic> data = envelope.data ?? const <String, dynamic>{};
    return ImportOutcome(
      term: data['term'] as String? ?? term,
      imported: data['imported'] as int? ?? 0,
      warnings: (data['warnings'] as List<dynamic>? ?? const <dynamic>[])
          .map((dynamic item) => item.toString())
          .toList(growable: false),
    );
  }

  /// 门户周数据 JSON 入库（W6 新形态）。
  Future<ScheduleImportOutcome> importScheduleJson({
    required String scheduleJson,
    required String term,
  }) async {
    final CoreApi? legacyCore = _core;
    if (legacyCore != null) {
      return _importScheduleJsonLegacy(legacyCore, scheduleJson: scheduleJson, term: term);
    }

    final String trimmedTerm = term.trim();
    if (trimmedTerm.isEmpty) {
      throw describeFailure('BAD_INPUT', '学期不能为空');
    }

    final ScheduleMergeResult merged;
    try {
      merged = _adapter.parseJson(scheduleJson, term: trimmedTerm);
    } on TimetableParseException catch (err) {
      throw err.toTimetableException();
    } on Object catch (err) {
      throw describeFailure('PARSE_FAILED', '课表 JSON 解析失败：$err');
    }

    try {
      final PersonalDatabase db = _openDb();
      final int imported = db.replaceCoursesForTerm(
        term: trimmedTerm,
        courses: _toCourseDrafts(merged.courses),
      );
      return ScheduleImportOutcome(
        term: trimmedTerm,
        imported: imported,
        warnings: merged.warnings,
        weeksSeen: merged.weeksSeen,
        missingWeeks: merged.missingWeeks,
        partial: merged.partial,
        weekcount: merged.weekcount,
      );
    } on TimetableException {
      rethrow;
    } on Object catch (err) {
      throw describeFailure('STORAGE', '保存课表到本地数据库失败：$err（数据库：$dbPath）');
    }
  }

  Future<ScheduleImportOutcome> _importScheduleJsonLegacy(
    CoreApi library, {
    required String scheduleJson,
    required String term,
  }) async {
    final CoreEnvelope envelope;
    try {
      envelope = library.importScheduleJson(
        json: scheduleJson,
        term: term,
        dbPath: dbPath,
      );
    } on CoreUnavailable {
      rethrow;
    } on Object catch (err) {
      throw describeFailure('INTERNAL', '调用端侧核心失败：$err');
    }
    if (!envelope.ok) {
      throw describeFailure(envelope.code, envelope.message);
    }
    final Map<String, dynamic> data = envelope.data ?? const <String, dynamic>{};
    return ScheduleImportOutcome(
      term: data['term'] as String? ?? term,
      imported: data['imported'] as int? ?? 0,
      warnings: (data['warnings'] as List<dynamic>? ?? const <dynamic>[])
          .map((dynamic item) => item.toString())
          .toList(growable: false),
      weeksSeen: (data['weeks_seen'] as List<dynamic>? ?? const <dynamic>[])
          .map((dynamic item) => item is int ? item : int.tryParse('$item') ?? 0)
          .where((int week) => week > 0)
          .toList(growable: false),
      missingWeeks: (data['missing_weeks'] as List<dynamic>? ?? const <dynamic>[])
          .map((dynamic item) => item is int ? item : int.tryParse('$item') ?? 0)
          .where((int week) => week > 0)
          .toList(growable: false),
      partial: data['partial'] == true,
      weekcount: data['weekcount'] as int?,
    );
  }

  /// 设置/修正学期开始日（严格校验 `YYYY-MM-DD`，空串=清空）。
  Future<void> setTermStart({required String term, required String startsOn}) async {
    final String path = dbPath;
    final CoreApi? legacyCore = _core;
    if (legacyCore != null) {
      return _setTermStartLegacy(legacyCore, term: term, startsOn: startsOn, path: path);
    }

    try {
      final PersonalDatabase db = _openDb();
      db.setTermStart(term: term, startDate: startsOn);
    } on FormatException catch (err) {
      throw describeFailure('BAD_INPUT', '${err.message}（数据库：$path）');
    } on ArgumentError catch (err) {
      throw describeFailure('BAD_INPUT', '${err.message}（数据库：$path）');
    } on Object catch (err) {
      throw describeFailure('TERM_START_WRITE_FAILED', '保存学期开始日失败：$err（数据库：$path）');
    }
  }

  Future<void> _setTermStartLegacy(
    CoreApi library, {
    required String term,
    required String startsOn,
    required String path,
  }) async {
    final CoreEnvelope envelope;
    try {
      envelope = library.setTermStart(term: term, startsOn: startsOn, dbPath: path);
    } on CoreUnavailable catch (failure) {
      throw TimetableException(
        code: 'CORE_UNAVAILABLE',
        userHint: '端侧核心未就绪，无法保存学期开始日',
        message: '${failure.detail}（数据库：$path）',
      );
    } on Object catch (err) {
      throw describeFailure('TERM_START_WRITE_FAILED', '调用端侧核心失败：$err（数据库：$path）');
    }
    if (!envelope.ok) {
      final String detail = (envelope.message ?? '').trim();
      final String rawCode = envelope.code ?? '';
      final String code =
          rawCode == 'INTERNAL' || rawCode.isEmpty ? 'TERM_START_WRITE_FAILED' : rawCode;
      throw describeFailure(
        code,
        '${detail.isEmpty ? '未知原因' : detail}（数据库：$path）',
      );
    }
  }

  /// 学期记录（含用户确认过的开学日）。
  Future<List<TermSummary>> listTermRecords() async {
    final CoreApi? legacyCore = _core;
    if (legacyCore != null) {
      final CoreEnvelope envelope = legacyCore.listTerms(dbPath: dbPath);
      if (!envelope.ok) {
        throw describeFailure(envelope.code, envelope.message);
      }
      final List<dynamic> terms =
          (envelope.data?['terms'] as List<dynamic>? ?? const <dynamic>[]);
      return terms
          .whereType<Map<String, dynamic>>()
          .map((Map<String, dynamic> item) => TermSummary(
                term: item['term'] as String? ?? '',
                startsOn: item['starts_on'] as String? ?? '',
              ))
          .where((TermSummary item) => item.term.isNotEmpty)
          .toList(growable: false);
    }

    try {
      final PersonalDatabase db = _openDb();
      return db
          .listTerms()
          .map((TermRecord record) => record.toTermSummary())
          .toList(growable: false);
    } on Object catch (err) {
      throw describeFailure('STORAGE', '读取学期列表失败：$err');
    }
  }

  /// ICS 导出目录（t12 F2）：**与 dbPath 同一个数据根** `<AppPaths.dataDir>/exports`。
  static String exportDirectoryUnder(String dataDir) =>
      <String>[dataDir, 'exports'].join(Platform.pathSeparator);

  String get exportDirectory => _exportDir ?? exportDirectoryUnder(AppPaths.dataDir);

  /// 导出某学期课表为 `.ics`（RFC 5545，UTF-8 无 BOM，CRLF，稳定 UID）。
  Future<IcsExportResult> exportIcs({required String term}) async {
    final CoreApi? legacyCore = _core;
    if (legacyCore != null) {
      final String path = uniqueIcsPath(
        directory: exportDirectory,
        fileName: icsFileName(term),
        exists: _pathExists ?? (String candidate) => File(candidate).existsSync(),
      );
      final CoreEnvelope envelope;
      try {
        envelope = legacyCore.exportIcs(term: term, outPath: path, dbPath: dbPath);
      } on CoreUnavailable {
        rethrow;
      } on Object catch (err) {
        throw readableExportFailure(describeFailure('INTERNAL', '调用端侧核心失败：$err'));
      }
      if (!envelope.ok) {
        throw readableExportFailure(describeFailure(envelope.code, envelope.message));
      }
      final Map<String, dynamic> data = envelope.data ?? const <String, dynamic>{};
      return IcsExportResult(
        path: data['path'] as String? ?? path,
        events: data['events'] as int? ?? 0,
      );
    }

    final PersonalDatabase db;
    final String termStartIso;
    final List<StoredCourse> courses;
    try {
      db = _openDb();
      termStartIso = db.getTermStart(term) ?? '';
      courses = db
          .queryCourses(term: term)
          .map((CourseRecord c) => c.toStoredCourse())
          .toList(growable: false);
    } on Object catch (err) {
      throw readableExportFailure(describeFailure('STORAGE', '读取课表数据失败：$err'));
    }

    return exportIcsToFile(
      term: term,
      termStartIso: termStartIso,
      courses: courses,
      directory: exportDirectory,
      pathExists: _pathExists,
    );
  }

  /// 查某学期的课程，支持按 [week]（过滤 `weeks_json`）与 [weekday]（1..7）精准过滤。
  ///
  /// 省略 [term] 时自动取最近更新的学期。
  Future<List<StoredCourse>> listCourses({
    String? term,
    int? week,
    int? weekday,
  }) async {
    final CoreApi? legacyCore = _core;
    if (legacyCore != null) {
      final String effectiveTerm = (term != null && term.trim().isNotEmpty)
          ? term.trim()
          : ((await listTerms()).firstOrNull ?? '');
      if (effectiveTerm.isEmpty) {
        return const <StoredCourse>[];
      }
      final CoreEnvelope envelope =
          legacyCore.listCourses(term: effectiveTerm, dbPath: dbPath);
      if (!envelope.ok) {
        throw describeFailure(envelope.code, envelope.message);
      }
      final List<dynamic> courses =
          (envelope.data?['courses'] as List<dynamic>? ?? const <dynamic>[]);
      Iterable<StoredCourse> items =
          courses.whereType<Map<String, dynamic>>().map(StoredCourse.fromJson);
      if (weekday != null) {
        items = items.where((StoredCourse c) => c.weekday == weekday);
      }
      if (week != null) {
        items = items.where((StoredCourse c) => parseWeeks(c.weeks).contains(week));
      }
      return items.toList(growable: false);
    }

    try {
      final PersonalDatabase db = _openDb();
      String effectiveTerm = (term ?? '').trim();
      if (effectiveTerm.isEmpty) {
        final List<TermRecord> terms = db.listTerms();
        if (terms.isEmpty) {
          return const <StoredCourse>[];
        }
        effectiveTerm = terms.first.term;
      }
      return db
          .queryCourses(term: effectiveTerm, week: week, weekday: weekday)
          .map((CourseRecord c) => c.toStoredCourse())
          .toList(growable: false);
    } on RangeError catch (err) {
      throw describeFailure('BAD_INPUT', err.toString());
    } on Object catch (err) {
      throw describeFailure('STORAGE', '查询课程失败：$err');
    }
  }

  /// 所有学期（最近的在前）。
  Future<List<String>> listTerms() async {
    final CoreApi? legacyCore = _core;
    if (legacyCore != null) {
      final CoreEnvelope envelope = legacyCore.listTerms(dbPath: dbPath);
      if (!envelope.ok) {
        throw describeFailure(envelope.code, envelope.message);
      }
      final List<dynamic> terms =
          (envelope.data?['terms'] as List<dynamic>? ?? const <dynamic>[]);
      return terms
          .map((dynamic item) => item is Map<String, dynamic> ? item['term'] : item)
          .map((dynamic item) => item?.toString() ?? '')
          .where((String item) => item.isNotEmpty)
          .toList(growable: false);
    }

    final List<TermSummary> records = await listTermRecords();
    return records.map((TermSummary item) => item.term).toList(growable: false);
  }
}

/// 内置调试样本：正常课表页 / 改版后的页面。
class DebugFixtures {
  static const String samplePage = 'assets/fixtures/timetable_sample.html';
  static const String revampedPage = 'assets/fixtures/timetable_revamp.html';

  static Future<String> load(String asset) => rootBundle.loadString(asset);

  /// 课表页的抓取脚本说明（WebView 注入用，见 `webview_fetcher.dart`）。
  static String get extractionScriptDescription => jsonEncode(<String, String>{
        'detect': '页面出现课表 table 或已登录特征 → 回传 login_done',
        'extract': '取 table#timetable 的 outerHTML，postMessage 回传 timetable',
        'fallback': '找不到表 → 回传 error(HTML_CHANGED)，',
        'privacy': '不读取、不回传 Cookie；脚本不写日志',
      });
}
