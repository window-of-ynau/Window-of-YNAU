// 门户课表接口（`queryAWeekSchedule`）的端侧取数（W6 新形态）。
//
// 真实形态：门户是 React 单页，课表来自
//   GET /api/uppcard/kbsz/queryAWeekSchedule?years=<学期>&results=<周>&cardId=<卡片>&_t=...
// `cardId` 每人不同、`years` 是当前学期，**都不能写死**：注入脚本 hook
// `fetch`/`XMLHttpRequest`，捕获一次真实请求当模板，然后按模板批量拉 1..weekcount 周。
//
// 合并（相邻节次、周集合压缩）在 Rust 侧 `crate::schedule` 里做，这里只负责"取数 + 原样回传"。
//
// 失败姿势：
// - 401 / 被踢回登录页（返回 HTML 而不是 JSON）→ `auth_required`，回到登录流程；
// - 一次都没捕获到请求 → `CARD_NOT_FOUND`；
// - 部分周失败 → 照常回传成功的周，`missing_weeks` 如实上报（不整体失败）。

import 'dart:convert';

import '../core/calendar/week_parser.dart';

/// 【t148】页面侧**可重复调用**的抓取入口：`window.__yunongGrabHtml()`。
///
/// - 幂等：任意时刻可调，重复调用不产生副作用（只读 DOM）；
/// - 返回：合格 HTML 字符串；页面还没渲染出课表容器时返回 `null`；
/// - 供 bridge 在收到"空壳 html"时**重取一次**（不重新导航、不发网络请求）。
const String kGrabHtmlInstallScript = r'''
(function () {
  if (window.__yunongGrabHtml) { return; }
  window.__yunongGrabHtml = function () {
    try {
      var table = document.querySelector('table#timetable')
        || document.querySelector('#timetable')
        || document.querySelector('table.timetable');
      var html = table ? table.outerHTML
        : (document.documentElement ? document.documentElement.outerHTML : '');
      if (!html || typeof html !== 'string' || html.length < 200) { return null; }
      return html;
    } catch (e) {
      return null;
    }
  };
})();
''';

/// 调用上面的入口（供 `evaluateJavascript` 直接使用）。
const String kGrabHtmlScript = '(window.__yunongGrabHtml ? window.__yunongGrabHtml() : null)';
/// 【t151】课程行计数选择器 —— **必须与抓取/解析用的表一致**（`table#timetable`）。
///
/// 解析侧（Rust）读的是这张表的行，所以"就绪"必须要求表里**有课程行**：
/// 否则会出现"框架在、行还没渲染"的中间态 —— HTML 够长、含课表字样，但解析出 0 门课（PARSE_EMPTY）。
const String kCourseRowSelector = 'table#timetable tr';

/// 【t168 修复】**数据行**选择器：表头行（`<th>`）也是 `<tr>`，不能算成绩效行。
///
/// 证据：`assets/fixtures/timetable_sample.html` 里 `table#timetable` 的第一个 `<tr>`
/// 是 10 个 `<th>`（节次/星期一…），接着才是含 `<td>` 的课程行 ——
/// 所以旧的 `tr` 计数在"只有表头"时会得到 1，让就绪判定误判为"已经有课程行"。
/// 现在统计口径 = 含 `<td>` 的行（=Rust 解析器实际会去看的行）。
const String kCourseDataRowSelector = 'table#timetable tr:has(td)';

/// 安装轻量计数入口（只回数字、不回 DOM）：`window.__yunongCourseRowCount()`。
const String kCourseRowCountInstallScript = r'''
(function () {
  if (window.__yunongCourseRowCount) { return; }
  // 返回 "数据行:总行数"（数据行 = 含 <td> 的行；表头行只含 <th>）。
  window.__yunongCourseRowCount = function () {
    try {
      var table = document.querySelector('table#timetable') ||
                  document.querySelector('#timetable') ||
                  document.querySelector('table.timetable');
      if (!table) { return '0:0'; }
      var rows = table.querySelectorAll('tr');
      var data = 0;
      for (var i = 0; i < rows.length; i++) {
        if (rows[i].querySelector('td')) { data += 1; }
      }
      return data + ':' + rows.length;
    } catch (e) {
      return '0:0';
    }
  };
})();
''';

/// 调用计数入口（拿不到返回 -1）。
const String kCourseRowCountScript =
    '(window.__yunongCourseRowCount ? window.__yunongCourseRowCount() : -1)';

/// 接口路径（用于脚本匹配；改版时只改这里）。
const String kScheduleApiPath = '/api/uppcard/kbsz/queryAWeekSchedule';

/// 【t139】页内抓取用的**同款请求形状**：URL 构造 + 关键请求头。
///
/// 页内脚本（`kPortalScheduleScript`，见本文件末尾的 `API + '?years=' + ...` 段）用的是：
/// ```
/// GET {origin}/api/uppcard/kbsz/queryAWeekSchedule
///     ?years=<encodeURIComponent(学期)>&results=<周>&cardId=<32hex>&_t=<Date.now()>
/// credentials: 'include'
/// Accept: application/json, text/plain, */*
/// ```
/// 探针必须**照抄这份**，否则服务端会返回 500（参数不全/形状不对）。
const String kScheduleAcceptHeader = 'application/json, text/plain, */*';

/// 拼课表接口 URL（与页内脚本一致的参数顺序与编码）。
///
/// - `years` 形如 `2026-2027-1`（学年-学期）；
/// - `week` 从 1 开始；
/// - `cardId` 是每人不同的 32 位 hex（页内从 DOM/网络里抓到，探针里由用户填）；
/// - `timestampMs` 对应页内的 `Date.now()`（默认当前时间）。
Uri buildScheduleApiUrl({
  required String origin,
  required String years,
  required int week,
  required String cardId,
  int? timestampMs,
}) {
  final String base = origin.replaceAll(RegExp(r'/+$'), '');
  final int ts = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
  return Uri.parse('$base$kScheduleApiPath').replace(
    queryParameters: <String, String>{
      'years': years,
      'results': '$week',
      'cardId': cardId,
      '_t': '$ts',
    },
  );
}

/// 人工验证过的学期锚点（**仅作建议值，不是真值**），来源：云南农业大学
/// 2026—2027 学年校历。
///
/// 只放"校历上写明、且验算是周一"的学期；其它学期必须由用户确认。
/// **不要**把已知学期的值套用到别的学期：一学年有 **3** 个学期
/// （`2026-2027-1` 秋季 / `-2` 春季 / `-3` 暑期短学期），学期之间没有可推导的关系。
const Map<String, String> kSeededTermStarts = <String, String>{
  // 第一学期：在校生 9 月 7 日（周一）开始上课；16 周教学 + 2 周机动 + 1 周考试。
  '2026-2027-1': '2026-09-07',
  // 第二学期：3 月 1 日（周一）开始上课；16 周教学 + 1 周机动 + 1 周考试。
  '2026-2027-2': '2027-03-01',
  // 第三学期（暑期短学期）：7 月 5 日（周一）— 7 月 16 日，仅 2 周。
  '2026-2027-3': '2027-07-05',
};

/// 某学期的建议开始日。
///
/// 返回 `null` 表示"该学期没有人工验证过的锚点"，调用方必须要求用户确认，
/// 并且在确认前**不要显示任何具体日期**（只显示第几周）。
DateTime? suggestedTermStart(String term) =>
    parseTermStart(kSeededTermStarts[term] ?? '');

/// 展开周次字符串（支持 `1-16` / `1-8,10-16` / `1-8单,2-16双` / `1,3,5`）为周号集合。
/// 解析不出来就返回空集合（不做猜测）。
Set<int> expandWeeks(String spec) => parseWeeks(spec).toSet();

/// 这门课在第 `week` 周是否有课。
bool occursInWeek(String weeksSpec, int week) {
  if (week < 1) {
    return false;
  }
  return expandWeeks(weeksSpec).contains(week);
}
/// 取某天所在周的周一（本地时区，忽略时分秒）。
DateTime mondayOf(DateTime day) {
  final date = DateTime(day.year, day.month, day.day);
  return date.subtract(Duration(days: date.weekday - DateTime.monday));
}

/// 第 `week` 周的第一天（`week` 为 1 基）。
DateTime? weekStart({required DateTime termStart, required int week}) {
  if (week < 1) {
    return null;
  }
  final start = mondayOf(termStart);
  return start.add(Duration(days: (week - 1) * 7));
}

/// 第 `week` 周的最后一天。
DateTime? weekEnd({required DateTime termStart, required int week}) {
  final start = weekStart(termStart: termStart, week: week);
  return start?.add(const Duration(days: 6));
}

/// 今天落在第几周：`floor((today - startMonday) / 7) + 1`；开学前返回 `null`。
int? currentWeek({required DateTime termStart, required DateTime today}) {
  final start = mondayOf(termStart);
  final date = DateTime(today.year, today.month, today.day);
  final days = date.difference(start).inDays;
  if (days < 0) {
    return null;
  }
  return days ~/ 7 + 1;
}

/// `YYYY-MM-DD`（端侧 FFI 只接受这个形状）。
String formatIsoDate(DateTime date) {
  final month = date.month.toString().padLeft(2, '0');
  final day = date.day.toString().padLeft(2, '0');
  return '${date.year}-$month-$day';
}

/// `MM-DD` 短格式（只给 UI 显示周区间用）。
String formatShortDate(DateTime date) {
  final month = date.month.toString().padLeft(2, '0');
  final day = date.day.toString().padLeft(2, '0');
  return '$month-$day';
}

/// 第 `week` 周的区间标签，如 `09-07 ~ 09-13`。
String weekRangeLabel({required DateTime termStart, required int week}) {
  final start = weekStart(termStart: termStart, week: week);
  final end = weekEnd(termStart: termStart, week: week);
  if (start == null || end == null) {
    return '';
  }
  return '${formatShortDate(start)} ~ ${formatShortDate(end)}';
}

/// 解析用户确认过的开学日；坏值或非法日期（如 `2026-02-31`）返回 `null`。
DateTime? parseTermStart(String value) {
  final DateTime? parsed = parseIsoDate(value);
  return parsed == null ? null : mondayOf(parsed);
}

/// 已废弃：**不再存在"全局默认学期开始日"**。
///
/// 保留此注释是为了防止有人重新引入全局常量：学期锚点必须按学期存放，
/// 见 [kSeededTermStarts] 与 [suggestedTermStart]。
/// 当前是不是 SSO 登录页（**登录等待阶段**：不扫描、不探测、不计抓取超时）。
///
/// 判据与脚本一致：path 含 `/lyuapServer/login`，或 host 是 `ssoo.ynau.edu.cn` 且 path 含 login。
bool isSsoLoginPage(String host, String path) {
  final lowerPath = path.toLowerCase();
  if (lowerPath.contains('/lyuapserver/login')) {
    return true;
  }
  return host.contains('ssoo.ynau.edu.cn') && lowerPath.contains('login');
}
/// 抓取阶段"进展"的唯一时间权威（纯 Dart，时间由调用方传入，便于用假时钟单测）。
///
/// 之前 bug 的根源是时间戳散落在脚本与 Dart 多处、且各路径重置不一致，
/// 导致"刚进 capture 就判死"。现在所有阈值与时间戳都集中在这里：
/// - 进入阶段：重置阶段时间与进展时间；
/// - 每次重扫开始 / 检测到卡片 DOM / 任何探测返回：调用 [touch]；
/// - 判死：`stage == 'capture'` 且 `sinceLastProgress >= 15s` 且 `sinceStageEnter >= 3s`。
class CaptureProgress {
  CaptureProgress({required DateTime now, String stage = 'login'})
      : _stage = stage,
        _stageEnteredAt = now,
        _lastProgressAt = now,
        _lastProgress = 'init';

  /// 无进展阈值：15s 什么都没发生才判死。
  static const Duration noProgressThreshold = Duration(seconds: 15);

  /// 阶段进入下限：刚进 capture 的 3s 内**绝不**判死（防"入口即判死"复现）。
  static const Duration stageEnterFloor = Duration(seconds: 3);

  String _stage;
  DateTime _stageEnteredAt;
  DateTime _lastProgressAt;
  String _lastProgress;

  String get stage => _stage;

  /// 最后进展是什么（给人看，用于诊断）。
  String get lastProgress => _lastProgress;

  Duration sinceStageEnter(DateTime now) => now.difference(_stageEnteredAt);

  Duration sinceLastProgress(DateTime now) => now.difference(_lastProgressAt);

  /// 进入（或切换）阶段：时间戳全部重置。
  void enterStage(String stage, DateTime now) {
    _stage = stage;
    _stageEnteredAt = now;
    _lastProgressAt = now;
    _lastProgress = '进入阶段 $stage';
  }

  /// 记一次进展（重扫开始 / 卡片 DOM 出现 / 探测返回 / 周数据返回 …）。
  void touch(String what, DateTime now) {
    _lastProgressAt = now;
    _lastProgress = what;
  }

  /// 是否该判死（诊断里同时看 [sinceStageEnter] 与 [sinceLastProgress]）。
  bool shouldTimeout(DateTime now) {
    if (_stage != 'capture') {
      return false;
    }
    if (sinceStageEnter(now) < stageEnterFloor) {
      return false;
    }
    return sinceLastProgress(now) >= noProgressThreshold;
  }
}
/// 探测尝试的结果（诊断用）。
class ProbeAttempt {
  const ProbeAttempt({required this.cardId, this.status, required this.verdict});

  final String cardId;
  final int? status;

  /// `rows7`（命中）/ `empty` / `missing` / `html` / `http` / `auth` / `badjson` / `err:xxx`
  final String verdict;

  String get display => '${cardId.substring(0, 8)}:${status ?? '-'}:$verdict';

  bool get hit => verdict.startsWith('rows');
}

/// 探测调度器（**纯 Dart、可离线单测**；注入脚本里的 `probeUnprobed()` 与此语义一致）。
///
/// 不变量（owner 实测 bug 的教训）：
/// - 只要 `candidates` 非空且阶段是 `capture`，**必须**进入探测循环，
///   不得被 `cardDomDetected` 之类标志位短路；
/// - 每个候选在发请求**之前**先记一条 `→ prefix` 步骤；
/// - 任何异常都写进 `attempts`（`err:类型:消息`），**不允许静默吞掉**；
/// - `probed` 只在请求**发出之后**才标记，避免"标记了但没发"。
class ScheduleProbeRunner {
  ScheduleProbeRunner({
    required this.steps,
    required this.attempts,
    required this.probed,
  });

  /// 人可读的步骤日志（进诊断字符串）
  final List<String> steps;

  /// 每个候选的结果
  final List<ProbeAttempt> attempts;

  /// 已发出过请求的候选（去重，避免每 500ms 重复打）
  final Set<String> probed;

  /// 执行探测；返回命中的候选（未命中返回 null）。
  Future<CardIdCandidate?> run({
    required List<CardIdCandidate> candidates,
    required String stage,
    required String years,
    required Future<ProbeAttempt> Function(CardIdCandidate candidate, String years) probe,
    bool cardDomDetected = false,
  }) async {
    if (stage != 'capture') {
      steps.add('跳过探测：阶段=$stage');
      return null;
    }
    if (candidates.isEmpty) {
      steps.add('跳过探测：候选为空');
      return null;
    }
    if (years.isEmpty) {
      steps.add('跳过探测：学期为空');
      return null;
    }
    // 注意：`cardDomDetected` 只用于诊断，**不参与是否探测的判定**
    steps.add('进入探测（候选 ${candidates.length}，卡片DOM=${cardDomDetected ? '已出' : '未出'}）');
    for (final candidate in candidates) {
      if (probed.contains(candidate.value)) {
        continue;
      }
      steps.add('→ ${candidate.value.substring(0, 8)}');
      try {
        final attempt = await probe(candidate, years);
        probed.add(candidate.value);
        attempts.add(attempt);
        if (attempt.hit) {
          steps.add('命中 ${attempt.display}');
          return candidate;
        }
        steps.add(attempt.display);
      } on Object catch (err) {
        // **不许静默吞**：把类型与消息写进诊断
        final message = err.toString().replaceAll('\n', ' ');
        attempts.add(ProbeAttempt(
          cardId: candidate.value,
          verdict: 'err:${err.runtimeType}:${message.length > 60 ? message.substring(0, 60) : message}',
        ));
        probed.add(candidate.value);
        steps.add('err ${candidate.value.substring(0, 8)}：$message');
      }
    }
    return null;
  }
}
/// 是否该报 `CAPTURE_TIMEOUT`（保留的纯函数入口，语义等同 [CaptureProgress.shouldTimeout]）。
///
/// 只有**同时**满足才判死：
/// - 阶段是 `capture`；
/// - 进入阶段已 ≥15s（**刚进阶段绝不立刻判死**）；
/// - 距最后进展 ≥15s；
/// - 本次没有"扫描到新候选"、也没有探测回包。
bool shouldReportCaptureTimeout({
  required String stage,
  required Duration sinceStageEnter,
  required Duration sinceLastProgress,
  int newCandidates = 0,
  bool probeReturned = false,
}) {
  if (stage != 'capture') {
    return false;
  }
  if (sinceStageEnter < CaptureProgress.stageEnterFloor) {
    return false;
  }
  if (sinceLastProgress < CaptureProgress.noProgressThreshold) {
    return false;
  }
  if (newCandidates > 0 || probeReturned) {
    return false;
  }
  return true;
}
/// 一个候选 cardId（32 位 hex）+ 它在 HTML 里的上下文（用于排序与诊断，不含凭据）。
class CardIdCandidate {
  const CardIdCandidate({required this.value, required this.context, required this.order});

  final String value;

  /// 命中处前后各 40 字符（排序/诊断用；不打印整页 HTML）
  final String context;

  /// 在 HTML 里出现的顺序（越小越靠前）
  final int order;

  /// 上下文里是否带课表相关线索（排序优先）
  bool get looksLikeTimetable {
    final text = context.toLowerCase();
    return context.contains('课表') ||
        text.contains('kbsz') ||
        text.contains('timetable') ||
        text.contains('schedule');
  }
}

/// 从整页 HTML 里抽 32 位 hex 候选：**按出现顺序去重**，课表相关线索排前。
///
/// 位置不可靠（owner 实测 18 个命中里有 6 个是重复的，真实 cardId 排第 14），
/// 所以这里只负责"候选 + 优先级"，命中与否必须靠 [`selectCardIdByProbing`] 探测。
List<CardIdCandidate> extractCardIdCandidates(String html, {int max = 12}) {
  if (html.isEmpty || max <= 0) {
    return const <CardIdCandidate>[];
  }
  final pattern = RegExp(r'[0-9a-f]{32}');
  final seen = <String>{};
  final ordered = <CardIdCandidate>[];
  for (final match in pattern.allMatches(html)) {
    final value = match.group(0)!;
    if (!seen.add(value)) {
      continue;
    }
    final start = match.start - 40 < 0 ? 0 : match.start - 40;
    final end = match.end + 40 > html.length ? html.length : match.end + 40;
    ordered.add(CardIdCandidate(
      value: value,
      context: html.substring(start, end),
      order: ordered.length,
    ));
  }
  final sorted = <CardIdCandidate>[
    ...ordered.where((CardIdCandidate item) => item.looksLikeTimetable),
    ...ordered.where((CardIdCandidate item) => !item.looksLikeTimetable),
  ];
  return sorted.take(max).toList(growable: false);
}

/// 探测命中判据：`data.resultsJsonArr` 是一个**行数组**（门户固定 7 天）。
bool isScheduleProbeHit(Object? decoded) {
  if (decoded is! Map) {
    return false;
  }
  final data = decoded['data'];
  if (data is! Map) {
    return false;
  }
  final rows = data['resultsJsonArr'];
  if (rows is! List || rows.isEmpty) {
    return false;
  }
  return true;
}

/// 依次探测候选，命中即停（最多 [maxAttempts] 次）。
///
/// `probe` 返回 true 表示命中；异常/非 200 都按"不命中"处理（不中断整体流程）。
Future<CardIdCandidate?> selectCardIdByProbing(
  List<CardIdCandidate> candidates,
  Future<bool> Function(CardIdCandidate candidate) probe, {
  int maxAttempts = 12,
}) async {
  var attempts = 0;
  for (final candidate in candidates) {
    if (attempts >= maxAttempts) {
      break;
    }
    attempts += 1;
    try {
      if (await probe(candidate)) {
        return candidate;
      }
    } on Object {
      // 单个候选失败不影响后续候选（真实页面里大量 hash 是无关业务 id）
      continue;
    }
  }
  return null;
}
/// 最多拉 20 周（接口 `weekcount` 上限的约定），并发 4，总超时 20s。
const int kMaxWeeks = 20;
const int kFetchConcurrency = 4;
const int kFetchTimeoutMs = 20000;

/// 捕获到的请求模板（cardId / years / weekcount 都是运行时拿的）。
class ScheduleTemplate {
  const ScheduleTemplate({
    required this.cardId,
    required this.years,
    this.weekcount,
    this.cardIdSource,
  });

  final String cardId;
  final String years;
  final int? weekcount;

  /// cardId 从哪来的（xhr / data-cardid / dom-id / initial-state / inline-script）
  final String? cardIdSource;

  factory ScheduleTemplate.fromMessage(Map<String, dynamic> message) => ScheduleTemplate(
        cardId: (message['card_id'] as String?) ?? '',
        years: (message['years'] as String?) ?? '',
        weekcount: _asInt(message['weekcount']),
        cardIdSource: message['card_id_source'] as String?,
      );

  // t142：只要拿到 cardId 就算有效 —— 学期可由 Dart 侧（用户所选学期/校历）补上。
  // 旧实现要求"cardId 与 years 同时有"，SPA 还没渲染学期下拉时整条模板会被丢弃，
  // 诊断因此一直显示「cardId 无」。
  bool get isValid => cardId.isNotEmpty;
}

/// 批量取数的结果（原样交给 Rust 合并）。
class ScheduleApiResult {
  const ScheduleApiResult({
    required this.weeks,
    required this.missingWeeks,
    this.weekcount,
    this.weekcountFallback = false,
    this.cardId,
    this.years,
  });

  /// `[{"week":1,"data":{...portal data...}}, ...]`
  final List<Map<String, dynamic>> weeks;

  /// 拉取失败的周号
  final List<int> missingWeeks;

  final int? weekcount;

  /// `weekcount` 是否为兜底值（接口没给，按 20 处理）
  final bool weekcountFallback;

  final String? cardId;
  final String? years;

  bool get isPartial => missingWeeks.isNotEmpty;

  int get weekCountLoaded => weeks.length;

  /// 交给 `yunong_import_schedule_json` 的 JSON。
  String toImportJson({required String term}) => jsonEncode(<String, dynamic>{
        'term': term,
        'weeks': weeks,
        'missing_weeks': missingWeeks,
        'weekcount': weekcount,
        'weekcount_fallback': weekcountFallback,
        'card_id': cardId,
        'years': years,
      });

  factory ScheduleApiResult.fromMessage(Map<String, dynamic> message) {
    final weeks = <Map<String, dynamic>>[];
    final rawWeeks = message['weeks'];
    if (rawWeeks is List) {
      for (final item in rawWeeks) {
        if (item is! Map) {
          continue;
        }
        final week = _asInt(item['week']);
        final data = item['data'];
        if (week == null || data is! Map<String, dynamic>) {
          continue;
        }
        weeks.add(<String, dynamic>{'week': week, 'data': data});
      }
    }
    final missing = <int>[];
    final rawMissing = message['missing_weeks'];
    if (rawMissing is List) {
      for (final item in rawMissing) {
        final week = _asInt(item);
        if (week != null) {
          missing.add(week);
        }
      }
    }
    return ScheduleApiResult(
      weeks: weeks,
      missingWeeks: missing.toList()..sort(),
      weekcount: _asInt(message['weekcount']),
      weekcountFallback: message['weekcount_fallback'] == true,
      cardId: message['card_id'] as String?,
      years: message['years'] as String?,
    );
  }
}
int? _asInt(Object? value) {
  if (value is int) {
    return value;
  }
  if (value is String) {
    return int.tryParse(value.trim());
  }
  if (value is num) {
    return value.toInt();
  }
  return null;
}

/// 注入到门户页面的脚本：hook 请求拿到模板 → 批量拉周 → 回传。
///
/// 隐私：只回传课表数据（课程名/教室/教师/节次），**不读 Cookie、不回传任何请求头**。
const String kPortalScheduleScript = r'''
(function () {
  if (window.__yunongPortal) { return; }
  window.__yunongPortal = true;

  var API = '/api/uppcard/kbsz/queryAWeekSchedule';
  var TEMPLATE = null;
  var running = false;
  // 诊断用：owner/我们据此判断卡在哪一步（不含任何凭据）
  var DIAG = {
    xhrSeen: 0, cardIdSource: '', cardIdPrefix: '', autoTried: 0,
    hookInstalled: true, candidates: 0, years: '', probeFailed: false, probeResults: [], probeParams: null, steps: [], probeAttempts: 0,
    silentErrors: [], diagLogs: [], probeBadJson: 0
  };
  // **没有任何"从页面打开算起"的绝对超时**：只有"无进展兜底"（见 watchdog）
  var LAST_PROGRESS = { at: Date.now(), what: 'start' };
  var NO_PROGRESS_MS = 15000;
  var timeoutPosted = false;
  var PROBING = false;
  var RESCAN_TIMER = null;
  var WATCH_TIMER = null;
  var PROGRESS_TIMER = null;
  var FLUSH_TIMER = null;
  var CARD_OBSERVER = null;

  function progress(what) {
    LAST_PROGRESS = { at: Date.now(), what: what };
    timeoutPosted = false;
  }

  function sanitizeDiagText(text) {
    return String(text == null ? '' : text)
      .replace(/(JSESSIONID|CASTGC|MOD_AUTH_CAS|route|ticket|token|access_token|password)\s*[:=]\s*[^\s;&,"'<>]+/gi, '$1=<redacted>')
      .replace(/\b[0-9a-fA-F]{32}\b/g, '<cardId>')
      .replace(/\s+/g, ' ')
      .slice(0, 120);
  }

  function stopDiscoveryTimers() {
    if (RESCAN_TIMER) { clearInterval(RESCAN_TIMER); RESCAN_TIMER = null; }
    if (WATCH_TIMER) { clearInterval(WATCH_TIMER); WATCH_TIMER = null; }
    if (PROGRESS_TIMER) { clearInterval(PROGRESS_TIMER); PROGRESS_TIMER = null; }
    if (CARD_OBSERVER) {
      try { CARD_OBSERVER.disconnect(); } catch (e) { noteDiagnostic('observer.disconnect', e); }
      CARD_OBSERVER = null;
    }
  }

  // 非致命分支的结构化脱敏诊断记录（不再使用空 catch {} 静默吞异常）。
  function noteDiagnostic(where, e) {
    try {
      var name = (e && e.name) ? String(e.name) : 'Error';
      var msg = sanitizeDiagText((e && e.message) ? e.message : e);
      DIAG.diagLogs = DIAG.diagLogs || [];
      if (DIAG.diagLogs.length < 30) {
        DIAG.diagLogs.push(where + ':' + name + ':' + msg);
      }
    } catch (e2) {
      if (DIAG.diagLogs && DIAG.diagLogs.length < 30) {
        DIAG.diagLogs.push(where + ':diag-format-failed');
      }
    }
  }

  // 【#54】关键路径的异常**不再 `catch (e) {}` 静默吞**：统一记进 `DIAG.silentErrors`，
  // 由 `__yunongDiagnostics()` 上报，Dart 侧写进失败详情（用户可「复制诊断信息」发给我们）。
  function noteError(where, e) {
    try {
      var name = (e && e.name) ? String(e.name) : 'Error';
      var msg = sanitizeDiagText((e && e.message) ? e.message : e);
      DIAG.silentErrors = DIAG.silentErrors || [];
      if (DIAG.silentErrors.length < 20) {
        DIAG.silentErrors.push(where + ':' + name + ':' + msg);
      }
      DIAG.steps.push('err ' + where + '：' + name + ' ' + msg);
    } catch (e2) {
      noteDiagnostic('noteError', e2);
    }
  }

  // t94：注入脚本可能早于 flutter_inappwebview 的 polyfill（AT_DOCUMENT_START），
  // 此时 `window.flutter_inappwebview` 还不存在——**旧实现在这里静默 return false，消息直接丢了**，
  // 于是诊断出现“脚本探测 1 次 / Dart 收到 0 条”。现在改为排队 + 定时/加载后补发。
  // t98：**主路径改为 Dart 主动拉取**。本脚本只把要上报的东西挂到
  // `window.__yunongState.events`，由 Dart 用 `evaluateJavascript('JSON.stringify(window.__yunongState)')`
  // 轮询取走（Dart→JS 已被证明可用；JS→Dart 的 bridge 在某些环境里始终不注入）。
  window.__yunongState = window.__yunongState || {
    events: [], updatedAt: 0, diag: DIAG,
    // t100：文档级会话 id —— 导航后新文档会生成新 id，Dart 据此重置消费游标
    sessionId: Math.random().toString(36).slice(2) + '-' + Date.now().toString(36)
  };
  var PENDING = [];
  var BRIDGE = { queued: 0, flushed: 0, dropped: 0 };
  DIAG.bridgeQueued = 0;
  function post(payload) {
    // 主路径：写进可被 Dart 拉取的状态（不依赖桥）
    try {
      var st = window.__yunongState;
      if (st) {
        st.events.push(payload);
        if (st.events.length > 60) { st.events.shift(); }
        st.updatedAt = Date.now();
        st.diag = DIAG;
      }
    } catch (e) { noteError('post.state', e); }
    // 兜底：桥可用时仍照旧推送（失败入队，不再静默丢弃）
    try {
      if (!window.flutter_inappwebview) {
        PENDING.push(payload); DIAG.bridgeQueued += 1; BRIDGE.queued += 1;
        return false;
      }
      window.flutter_inappwebview.callHandler('yunongBridge', JSON.stringify(payload));
      return true;
    } catch (e) {
      PENDING.push(payload); DIAG.bridgeQueued += 1; BRIDGE.queued += 1;
      return false;
    }
  }

  function flushPending() {
    if (!PENDING.length) { return; }
    if (!window.flutter_inappwebview) { return; }
    var items = PENDING; PENDING = [];
    for (var i = 0; i < items.length; i++) {
      try {
        window.flutter_inappwebview.callHandler('yunongBridge', JSON.stringify(items[i]));
        BRIDGE.flushed += 1;
      } catch (e) {
        PENDING.push(items[i]); BRIDGE.dropped += 1;
      }
    }
  }
  try {
    FLUSH_TIMER = setInterval(flushPending, 200);
    window.addEventListener('load', flushPending);
    document.addEventListener('DOMContentLoaded', flushPending);
  } catch (e) { noteDiagnostic('flush.init', e); }

  function parseUrl(raw) {
    try { return new URL(raw, location.href); } catch (e) { return null; }
  }

  function capture(rawUrl) {
    DIAG.xhrSeen += 1;
    // t142：把见过的请求 URL 记到有限长度的环形日志里，
    // 供「自动探测 cardId」在**不发新请求**的前提下从历史请求里找 32 位 hex。
    try {
      window.__yunongXhrLog = window.__yunongXhrLog || [];
      window.__yunongXhrLog.push({ url: String(rawUrl || ''), body: '' });
      if (window.__yunongXhrLog.length > 20) { window.__yunongXhrLog.shift(); }
    } catch (e0) { noteDiagnostic('capture.xhrLog', e0); }
    var url = parseUrl(rawUrl);
    if (!url || url.pathname.indexOf(API) < 0) { return; }
    var cardId = url.searchParams.get('cardId') || '';
    var years = url.searchParams.get('years') || '';
    if (!cardId || !years) { return; }
    if (TEMPLATE && TEMPLATE.cardId === cardId && TEMPLATE.years === years) { return; }
    TEMPLATE = { cardId: cardId, years: years, weekcount: 20, weekcountFromApi: false };
    stopDiscoveryTimers();
    DIAG.cardIdPrefix = cardId.slice(0, 8);
    DIAG.cardIdSource = 'xhr';
    progress('hook 捕获到课表请求');
    post({ type: 'schedule_template', card_id: cardId, years: years, weekcount: TEMPLATE.weekcount });
    // 捕获到模板就自动批量拉，用户不需要再点任何按钮
    setTimeout(function () { window.__yunongFetchSchedule(); }, 300);
  }

  // ① hook fetch
  var rawFetch = window.fetch;
  if (rawFetch) {
    window.fetch = function (input) {
      try { capture(typeof input === 'string' ? input : (input && input.url)); } catch (e) { noteError('hook.fetch', e); }
      return rawFetch.apply(this, arguments);
    };
  }
  // ② hook XHR（Ant Design 的旧组件仍可能用 XHR）
  if (window.XMLHttpRequest) {
    var rawOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (method, url) {
      try { capture(url); } catch (e) { noteError('hook.xhr', e); }
      return rawOpen.apply(this, arguments);
    };
  }

  function getJson(url) {
    return rawFetch.call(window, url, {
      credentials: 'include',
      headers: { 'Accept': 'application/json, text/plain, */*' }
    }).then(function (res) {
      if (res.status === 401 || res.status === 403) {
        var err = new Error('AUTH');
        err.code = 'AUTH_REQUIRED';
        throw err;
      }
      return res.text().then(function (text) {
        var trimmed = (text || '').trim();
        // 被踢回登录页时返回的是 HTML：这不是"这学期没课"，是登录态失效
        if (!trimmed || trimmed.charAt(0) !== '{') {
          var err = new Error('NON_JSON');
          err.code = 'AUTH_REQUIRED';
          throw err;
        }
        return JSON.parse(trimmed);
      });
    });
  }

  function weekUrl(week) {
    return API + '?years=' + encodeURIComponent(TEMPLATE.years)
      + '&results=' + week
      + '&cardId=' + encodeURIComponent(TEMPLATE.cardId)
      + '&_t=' + Date.now();
  }

  function safePath() {
    try { return location.pathname || ''; } catch (e) { return ''; }
  }

  window.__yunongDiagnostics = function () {
    var title = '';
    try { title = document.title || ''; } catch (e) { noteDiagnostic('diag.title', e); }
    return JSON.stringify({
      stage: STAGE,
      cardDom: !!timetableCardNode(),
      scans: SCANS,
      candidates: CANDIDATE_ORDER.length,
      sinceStageEnter: Math.round((Date.now() - STAGE_ENTERED_AT) / 1000),
      lastProgress: LAST_PROGRESS.what + '（距今 ' + Math.round((Date.now() - LAST_PROGRESS.at) / 1000) + 's）',
      path: safePath(),
      host: (location.hostname || ''),
      title: title,
      captured: !!TEMPLATE,
      xhrSeen: DIAG.xhrSeen,
      cardIdPrefix: DIAG.cardIdPrefix,
      cardIdSource: DIAG.cardIdSource,
      autoTried: DIAG.autoTried,
      hookInstalled: DIAG.hookInstalled,
      candidates: DIAG.candidates,
      years: DIAG.years || '',
      probeFailed: DIAG.probeFailed,
      probeResults: DIAG.probeResults,
      probeParams: DIAG.probeParams,
      steps: DIAG.steps,
      probeAttempts: DIAG.probeAttempts,
      probeBadJson: DIAG.probeBadJson || 0,
      silentErrors: DIAG.silentErrors || [],
      diagLogs: DIAG.diagLogs || []
    });
  };

  function postCaptureTimeout(reason) {
    if (timeoutPosted) { return; }
    timeoutPosted = true;
    post({
      type: 'capture_timeout',
      reason: reason || 'no_template',
      diagnostics: JSON.parse(window.__yunongDiagnostics())
    });
  }

  // 无进展兜底：只在"已离开登录页"且 15s 没有任何进展时才报，登录页永远不报
  // ---- cardId 兜底：捕获不到真实请求时，从页面里读 ----
  //
  // 已知样例：卡片 DOM id 形如 `timeTableWeekCard_d907dd70`（hash 可能就是 cardId），
  // 门户是 React 单页，初始状态可能挂在 `__INITIAL_STATE__` / `__NUXT__` 或内联 script 里。
  function deepFindCardId(value, depth) {
    if (!value || depth > 6) { return ''; }
    if (Array.isArray(value)) {
      for (var i = 0; i < value.length && i < 80; i++) {
        var found = deepFindCardId(value[i], depth + 1);
        if (found) { return found; }
      }
      return '';
    }
    if (typeof value !== 'object') { return ''; }
    for (var key in value) {
      if (!Object.prototype.hasOwnProperty.call(value, key)) { continue; }
      if (key.toLowerCase() === 'cardid'
          && typeof value[key] === 'string' && value[key].length >= 8) {
        return value[key];
      }
      var nested = deepFindCardId(value[key], depth + 1);
      if (nested) { return nested; }
    }
    return '';
  }

  function termFromDom() {
    try {
      var html = document.documentElement.innerHTML || '';
      var match = html.match(/(20\d{2}-20\d{2}-[12])/);
      if (match) { return match[1]; }
    } catch (e) { noteDiagnostic('termFromDom.html', e); }
    try {
      var nodes = document.querySelectorAll('.ant-select-selection-item, .ant-select span');
      for (var i = 0; i < nodes.length; i++) {
        var text = (nodes[i].textContent || '').trim();
        if (/^20\d{2}-20\d{2}-[12]$/.test(text)) { return text; }
      }
    } catch (e) { noteDiagnostic('termFromDom.select', e); }
    return '';
  }

  function cardIdFromPage() {
    // t142：先用**通用扫描**（window 自有属性 / XHR 历史 / HTML / storage），
    // 这一步覆盖了"React SPA 把 cardId 放在闭包或 storage 里"的情况 —— 旧实现只看
    // `[data-cardid]` 和 `__INITIAL_STATE__`，所以 owner 那边一直显示「cardId 无」。
    var hints = [];
    try { hints = JSON.parse(window.__yunongProbeCardIdsRaw ? window.__yunongProbeCardIdsRaw() : '[]'); }
    catch (e0) { noteDiagnostic('cardId.rawHints', e0); }
    if (hints && hints.length) {
      for (var h = 0; h < hints.length; h++) {
        if (hints[h] && hints[h].v) {
          return { cardId: hints[h].v, source: String(hints[h].s || 'scan') };
        }
      }
    }
    try {
      var el = document.querySelector('[data-cardid]');
      if (el) {
        var attrValue = el.getAttribute('data-cardid') || '';
        if (attrValue.length >= 8) { return { cardId: attrValue, source: 'data-cardid' }; }
      }
    } catch (e) { noteDiagnostic('cardId.dataAttr', e); }
    try {
      var node = document.querySelector('[id*="timeTable"], [id*="kbsz"], [id*="Card"]');
      if (node) {
        var attr = node.getAttribute('data-id') || node.getAttribute('data-card-id') || '';
        if (attr.length >= 8) { return { cardId: attr, source: 'dom-attr' }; }
        var id = node.id || '';
        var hash = id.indexOf('_') >= 0 ? id.split('_').pop() : id;
        if (hash && hash.length >= 8) { return { cardId: hash, source: 'dom-id' }; }
      }
    } catch (e) { noteDiagnostic('cardId.domNode', e); }
    var states = [];
    try { states.push(window.__INITIAL_STATE__); } catch (e) { noteDiagnostic('cardId.initialState', e); }
    try { states.push(window.__NUXT__); } catch (e) { noteDiagnostic('cardId.nuxt', e); }
    try { states.push(window.__DATA__); } catch (e) { noteDiagnostic('cardId.data', e); }
    for (var i = 0; i < states.length; i++) {
      var found = deepFindCardId(states[i], 0);
      if (found) { return { cardId: found, source: 'initial-state' }; }
    }
    try {
      var html = document.documentElement.innerHTML || '';
      var re = /"cardId"\s*:\s*"([0-9a-zA-Z_-]{8,})"/g;
      var match = re.exec(html);
      while (match) {
        var around = html.slice(Math.max(0, match.index - 200), match.index + 200);
        if (around.indexOf('课表') >= 0 || around.indexOf('kbsz') >= 0
            || around.indexOf('timeTable') >= 0 || around.indexOf('schedule') >= 0) {
          return { cardId: match[1], source: 'inline-script' };
        }
        match = re.exec(html);
      }
    } catch (e) { noteDiagnostic('cardId.inlineScript', e); }
    return null;
  }

  function tryFallbackTemplate() {
    if (TEMPLATE) { return true; }
    var found = cardIdFromPage();
    if (!found) { return false; }
    // t142：学期可能还没渲染出来（SPA 先出卡片再出学期下拉）。
    // 不再因为 years 为空就放弃整条模板 —— 先把 cardId 交给 Dart，学期由用户所选学期补。
    var years = termFromDom();
    TEMPLATE = { cardId: found.cardId, years: years || '', weekcount: 20, weekcountFromApi: false };
    stopDiscoveryTimers();
    DIAG.cardIdPrefix = found.cardId.slice(0, 8);
    DIAG.cardIdSource = found.source;
    post({
      type: 'schedule_template',
      card_id: found.cardId,
      years: years || '',
      weekcount: 20,
      card_id_source: found.source
    });
    if (years) {
      setTimeout(function () { window.__yunongFetchSchedule(); }, 300);
    }
    return true;
  }

  // ---- 阶段状态机：登录前**绝不做**候选扫描/探测/抓取 ----
  //
  // owner 实测的 bug：还在 SSO 登录页输入账号时，20s 抓取超时就到了。
  // 现在登录页阶段只上报 stage=login，抓取计时/扫描/探测全部等到离开登录页才开始。
  var STAGE = 'login';
  var STAGE_WATCHER = null;

  function isLoginPage() {
    try {
      var host = location.hostname || '';
      var path = location.pathname || '';
      if (path.indexOf('/lyuapServer/login') >= 0) { return true; }
      if (host.indexOf('ssoo.ynau.edu.cn') >= 0 && path.indexOf('login') >= 0) { return true; }
      return false;
    } catch (e) {
      return false;
    }
  }

  function diagnosticsJson() {
    try { return JSON.parse(window.__yunongDiagnostics()); } catch (e) { return {}; }
  }

  function setStage(next) {
    if (STAGE === next) { return; }
    STAGE = next;
    post({ type: 'stage', stage: next, diagnostics: diagnosticsJson() });
  }

  // 每 1.5s 看一次：还在登录页就只保持 login 阶段；离开后切到 capture 并开始自动发现
  // 课表卡片的选择器（门户 React 页面；多个都试，命中任一即可）
  var CARD_SELECTORS = ['.timeTableWeekCard', '#courseWrapper', '.Courses-content', '[id*="timeTable"]'];

  function timetableCardNode() {
    for (var i = 0; i < CARD_SELECTORS.length; i++) {
      try {
        if (document.querySelector(CARD_SELECTORS[i])) { return CARD_SELECTORS[i]; }
      } catch (e) { noteDiagnostic('cardNode.query', e); }
    }
    return '';
  }

  // 修复 ReferenceError：watchStage 调用的 autoStart() 在此处显式定义并防重入。
  function autoStart() {
    if (TEMPLATE || STAGE !== 'capture') { return; }
    if (!AUTO_STARTED) {
      AUTO_STARTED = true;
      STAGE_ENTERED_AT = Date.now();
    }
    rescan();
  }

  // 阶段机（**事件驱动**，不是计时驱动）：
  //   login（登录页，什么都不做）→ waiting_card（等卡片 DOM 或 XHR）→ capture（扫候选→探测→拉周）
  function watchStage() {
    if (TEMPLATE) {
      stopDiscoveryTimers();
      setStage('capture');
      return;
    }
    if (isLoginPage()) {
      setStage('login');
      return;
    }
    var card = timetableCardNode();
    if (card) {
      progress('检测到课表卡片 ' + card);
      setStage('capture');
      if (!TEMPLATE) { autoStart(); }
      return;
    }
    // 已离开登录页但卡片还没渲染：等 MutationObserver / XHR，不算失败
    setStage('waiting_card');
  }

  function installCardObserver() {
    try {
      if (!window.MutationObserver || !document.body) { return; }
      CARD_OBSERVER = new MutationObserver(function () { watchStage(); });
      CARD_OBSERVER.observe(document.body, { childList: true, subtree: true });
    } catch (e) { noteError('observer', e); }
  }

  // 无进展兜底：登录页阶段永不报；其它阶段 15s 没进展才报（诊断里写最后进展）
  PROGRESS_TIMER = setInterval(function () {
    if (TEMPLATE) { stopDiscoveryTimers(); return; }
    if (STAGE === 'login') { return; }
    if (Date.now() - LAST_PROGRESS.at > NO_PROGRESS_MS) {
      postCaptureTimeout('no_progress');
    }
  }, 1000);

  installCardObserver();
  setTimeout(watchStage, 600);
  WATCH_TIMER = setInterval(watchStage, 1500);
  // capture 阶段每 500ms 重扫：带 single-flight 锁，捕获成功后自动停止定时器
  RESCAN_TIMER = setInterval(rescan, 500);
  // ---- 自动优先（owner 实测：hook 根本没挂上，不能等它）----
  //
  // 顺序：① 从页面读 cardId（DOM 属性 / 初始状态 / 内联 script）→ ② 32 位 hex 候选逐个点接口自验证
  // → ③ 不带 cardId 的自探测（服务端若忽略该参数直接返回本人课表，这条路最省事）。
  // 全自动，不需要用户点任何东西；都失败才交给 20s 超时给具体诊断。
  var AUTO_STARTED = false;

  // ---- 扫描范围：整页 outerHTML + 同源 iframe；持续重扫，候选集合累积 ----
  var CANDIDATE_ORDER = [];   // [{ value, context, prefers }]，按出现顺序
  var CANDIDATE_SEEN = {};    // value → true
  var PROBED = {};            // 已探测过的候选
  var SCANS = 0;
  var STAGE_ENTERED_AT = Date.now();

  function scanSources() {
    var sources = [];
    try { sources.push(document.documentElement.outerHTML || ''); }
    catch (e) { noteDiagnostic('scanSources.root', e); }
    try {
      var frames = document.querySelectorAll('iframe');
      for (var i = 0; i < frames.length; i++) {
        try {
          var doc = frames[i].contentDocument;   // 跨域会抛异常，记录脱敏诊断后跳过
          if (doc && doc.documentElement) {
            sources.push(doc.documentElement.outerHTML || '');
          }
        } catch (e) { noteDiagnostic('scanSources.iframe', e); }
      }
    } catch (e) { noteDiagnostic('scanSources.query', e); }
    return sources;
  }

  // 返回本次**新增**候选数（并并入 CANDIDATE_ORDER，保序去重）
  function scanCandidates() {
    SCANS += 1;
    var added = 0;
    var sources = scanSources();
    for (var s = 0; s < sources.length; s++) {
      var html = sources[s];
      if (!html) { continue; }
      var re = /[0-9a-f]{32}/g;
      var match = re.exec(html);
      while (match) {
        var value = match[0];
        if (!CANDIDATE_SEEN[value]) {
          CANDIDATE_SEEN[value] = true;
          var begin = match.index - 40 < 0 ? 0 : match.index - 40;
          var finish = match.index + 32 + 40 > html.length ? html.length : match.index + 32 + 40;
          var context = html.slice(begin, finish);
          var lower = context.toLowerCase();
          CANDIDATE_ORDER.push({
            value: value,
            context: context,
            prefers: context.indexOf('课表') >= 0 || lower.indexOf('kbsz') >= 0
              || lower.indexOf('timetable') >= 0 || lower.indexOf('schedule') >= 0
          });
          added += 1;
        }
        match = re.exec(html);
      }
    }
    return added;
  }

  function sortedCandidates() {
    var sorted = [];
    for (var i = 0; i < CANDIDATE_ORDER.length; i++) {
      if (CANDIDATE_ORDER[i].prefers) { sorted.push(CANDIDATE_ORDER[i]); }
    }
    for (var j = 0; j < CANDIDATE_ORDER.length; j++) {
      if (!CANDIDATE_ORDER[j].prefers) { sorted.push(CANDIDATE_ORDER[j]); }
    }
    return sorted;
  }
  function termGuess() {
    if (window.__yunongTerm) { return String(window.__yunongTerm); }
    return termFromDom();
  }

  function probeCandidate(cardId, years) {
    if (!cardId) { return Promise.resolve(false); }
    var week = window.__yunongCurrentWeek || 1;
    var url = API + '?years=' + encodeURIComponent(years) + '&results=' + week
      + (cardId ? '&cardId=' + encodeURIComponent(cardId) : '')
      + '&_t=' + Date.now();
    return rawFetch.call(window, url, {
      credentials: 'include',
      headers: { 'Accept': 'application/json, text/plain, */*' }
    }).then(function (res) {
      var prefix = cardId ? cardId.slice(0, 8) : '(none)';
      DIAG.probeResults.push(prefix + ':' + res.status);
      progress('探测 ' + prefix + ' → ' + res.status);
      if (res.status === 401 || res.status === 403) {
        var authErr = new Error('AUTH');
        authErr.code = 'AUTH_REQUIRED';
        throw authErr;
      }
      if (res.status < 200 || res.status >= 300) { return false; }
      return res.text().then(function (text) {
        var trimmed = (text || '').trim();
        if (!trimmed || trimmed.charAt(0) !== '{') { return false; }
        try {
          var body = JSON.parse(trimmed);
          var data = body && body.data ? body.data : null;
          return !!(data && data.resultsJsonArr && data.resultsJsonArr.length);
        } catch (e) {
          // t12 F9：探测返回非课表 JSON（或坏 JSON）只是"这个候选不命中"，
          // 不是静默错误；单独计数/归类，不写进用户可见的 silentErrors。
          DIAG.probeBadJson = (DIAG.probeBadJson || 0) + 1;
          DIAG.probeResults.push(prefix + ':0:badjson');
          return false;
        }
      });
    }).catch(function (err) {
      DIAG.probeResults.push((cardId ? cardId.slice(0, 8) : '(none)') + ':ERR');
      if (err && err.code === 'AUTH_REQUIRED') { throw err; }
      return false;
    });
  }
  function adoptTemplate(cardId, source, years) {
    if (TEMPLATE) { return; }
    TEMPLATE = { cardId: cardId, years: years, weekcount: 20, weekcountFromApi: false };
    stopDiscoveryTimers();
    DIAG.cardIdPrefix = cardId ? cardId.slice(0, 8) : '';
    DIAG.cardIdSource = source;
    post({
      type: 'schedule_template',
      card_id: cardId,
      years: years,
      weekcount: 20,
      card_id_source: source
    });
    setTimeout(function () { window.__yunongFetchSchedule(); }, 200);
  }

  // 进入抓取阶段：**必须重置进展时间戳**（owner 实测 bug：阶段一进就报超时）
  function enterCapture() {
    if (STAGE === 'capture') { return; }
    STAGE = 'capture';
    STAGE_ENTERED_AT = Date.now();
    progress('进入抓取阶段');
    post({ type: 'stage', stage: 'capture', diagnostics: diagnosticsJson() });
    rescan();
  }

  // 持续重扫：只在 capture 阶段；每轮把新候选并入集合并逐个探测
  function rescan() {
    if (TEMPLATE) { stopDiscoveryTimers(); return; }
    if (STAGE !== 'capture') { return; }
    if (isLoginPage()) { setStage('login'); return; }
    var added = scanCandidates();
    DIAG.candidates = CANDIDATE_ORDER.length;
    if (added > 0) {
      progress('扫描到新增候选 ' + added + '（共 ' + CANDIDATE_ORDER.length + '）');
      probeUnprobed();
      return;
    }
    // 没有新候选也要把未探测过的候选试掉（首次进入时 scan 已经加过）
    probeUnprobed();
  }

  // 探测调度（与 Dart `ScheduleProbeRunner.run` 同一语义 + single-flight 并发锁）：
  // - PROBING 锁确保 500ms rescan 绝不会叠发并发探测风暴；
  // - 只要阶段是 capture 且候选非空，**必须**进入循环（不被 cardDom 等标志短路）；
  // - 每个候选发请求前记一条 `→ prefix`；结果记 `prefix:status:verdict`；
  // - 任何异常记 `err:类型:消息`，不静默吞；`PROBED` 只在请求发出后标记。
  function probeUnprobed() {
    if (TEMPLATE || PROBING) { return; }
    if (STAGE !== 'capture') { DIAG.steps.push('跳过探测：阶段=' + STAGE); return; }
    if (!CANDIDATE_ORDER.length) { DIAG.steps.push('跳过探测：候选为空'); return; }
    var years = termGuess();
    if (!years) { DIAG.steps.push('跳过探测：学期为空'); DIAG.probeFailed = true; return; }
    DIAG.years = years;
    var queue = sortedCandidates().filter(function (c) { return !PROBED[c.value]; });
    if (!queue.length) { return; }
    DIAG.steps.push('进入探测（候选 ' + CANDIDATE_ORDER.length + '，待探 ' + queue.length +
      '，卡片DOM=' + (timetableCardNode() ? '已出' : '未出') + '）');
    PROBING = true;
    (function next(index) {
      if (TEMPLATE || index >= queue.length) {
        PROBING = false;
        return;
      }
      var cand = queue[index];
      DIAG.probeAttempts = (DIAG.probeAttempts || 0) + 1;
      DIAG.steps.push('→ ' + cand.value.slice(0, 8));
      var pending;
      try {
        pending = probeCandidate(cand.value, years);
      } catch (e) {
        var name = (e && e.name) ? e.name : 'Error';
        var msg = sanitizeDiagText((e && e.message) ? e.message : '');
        DIAG.probeResults.push(cand.value.slice(0, 8) + ':0:err:' + name + ':' + msg);
        DIAG.steps.push('err ' + cand.value.slice(0, 8) + '：' + name + ' ' + msg);
        PROBED[cand.value] = true;
        next(index + 1);
        return;
      }
      if (!pending || typeof pending.then !== 'function') {
        DIAG.probeResults.push(cand.value.slice(0, 8) + ':0:err:no-promise');
        DIAG.steps.push('err ' + cand.value.slice(0, 8) + '：返回值不是 Promise');
        PROBED[cand.value] = true;
        next(index + 1);
        return;
      }
      pending.then(function (ok) {
        PROBED[cand.value] = true;
        progress('探测 ' + cand.value.slice(0, 8) + (ok ? ' 命中' : ' 未命中'));
        if (ok) {
          PROBING = false;
          adoptTemplate(cand.value, cand.source || 'scan', years);
        } else {
          next(index + 1);
        }
      }).catch(function (e) {
        PROBED[cand.value] = true;
        var name = (e && e.name) ? e.name : 'Error';
        var msg = sanitizeDiagText((e && e.message) ? e.message : '');
        DIAG.probeResults.push(cand.value.slice(0, 8) + ':0:err:' + name + ':' + msg);
        DIAG.steps.push('err ' + cand.value.slice(0, 8) + '：' + name + ' ' + msg);
        if (e && e.code === 'AUTH_REQUIRED') {
          PROBING = false;
          stopDiscoveryTimers();
          post({ type: 'auth_required', message: '登录态已失效，请重新登录' });
          return;
        }
        next(index + 1);
      });
    })(0);
  }
  window.__yunongAutoStart = function () { STAGE_ENTERED_AT = Date.now(); progress('手动触发抓取'); autoStart(); };

  // 阶段 watcher：登录页期间只报 login；离开登录页才切 capture 并开始自动发现
  // ---- 最后手段：滚动/点击含"课表"的卡片，切换周选择器 ----
  function autoTrigger() {
    DIAG.autoTried += 1;
    try {
      var nodes = document.querySelectorAll('div, section, li, a, button, span');
      for (var i = 0; i < nodes.length && i < 4000; i++) {
        var text = (nodes[i].textContent || '').trim();
        if (text.length > 0 && text.length <= 40 && text.indexOf('课表') >= 0) {
          try { nodes[i].scrollIntoView({ block: 'center' }); } catch (e) { noteDiagnostic('autoTrigger.scroll', e); }
          try { nodes[i].click(); } catch (e) { noteDiagnostic('autoTrigger.click', e); }
          break;
        }
      }
    } catch (e) { noteDiagnostic('autoTrigger.nodes', e); }
    try {
      var selects = document.querySelectorAll('.ant-select-selection, .ant-select, select');
      if (selects.length) { selects[0].click(); }
    } catch (e) { noteDiagnostic('autoTrigger.select', e); }
    tryFallbackTemplate();
    try { window.__yunongFetchSchedule(); } catch (e) { noteDiagnostic('autoTrigger.fetch', e); }
  }

  setTimeout(function () { if (!TEMPLATE && STAGE === 'capture') { autoTrigger(); } }, 3000);
  setTimeout(function () { if (!TEMPLATE && STAGE === 'capture') { autoTrigger(); } }, 8000);
  window.__yunongFetchSchedule = function () {
    if (isLoginPage()) {
      post({ type: 'portal_hint', code: 'LOGIN_PENDING', message: '请先在页面里完成登录', diagnostics: diagnosticsJson() });
      return;
    }
    if (!TEMPLATE) {
      post({
        type: 'capture_timeout',
        reason: 'manual_grab_without_template',
        diagnostics: JSON.parse(window.__yunongDiagnostics())
      });
      return;
    }
    if (running) { return; }
    running = true;

    var total = Math.min(parseInt(TEMPLATE.weekcount, 10) || 20, 20);
    var pending = [];
    for (var w = 1; w <= total; w++) { pending.push(w); }
    var weeks = [];
    var missing = [];
    var active = 0;
    var auth = false;
    var finished = false;
    var deadline = Date.now() + 20000;

    function finish() {
      if (finished) { return; }
      finished = true;
      running = false;
      stopDiscoveryTimers();
      if (auth) {
        post({ type: 'auth_required', message: '登录态已失效，请重新登录' });
        return;
      }
      post({
        type: 'schedule_api',
        weeks: weeks,
        missing_weeks: missing.sort(function (a, b) { return a - b; }),
        weekcount: total,
        weekcount_fallback: !TEMPLATE.weekcountFromApi,
        years: TEMPLATE.years,
        card_id: TEMPLATE.cardId
      });
    }

    function pump() {
      if (finished) { return; }
      if (auth) { finish(); return; }
      if (!pending.length && active === 0) { finish(); return; }
      if (Date.now() > deadline) {
        missing = missing.concat(pending);
        pending = [];
        finish();
        return;
      }
      while (pending.length && active < 4) {
        (function (week) {
          active += 1;
          getJson(weekUrl(week)).then(function (body) {
            var data = body && body.data ? body.data : null;
            if (data && data.resultsJsonArr) {
              weeks.push({ week: week, data: data });
              progress('第 ' + week + ' 周数据返回');
              var wc = parseInt(data.weekcount, 10);
              if (wc && !isNaN(wc)) { TEMPLATE.weekcount = wc; TEMPLATE.weekcountFromApi = true; }
            } else {
              missing.push(week);
            }
          }).catch(function (err) {
            if (err && err.code === 'AUTH_REQUIRED') { auth = true; }
            else { missing.push(week); noteError('week.' + week, err); }
          }).then(function () {
            active -= 1;
            pump();
          });
        })(pending.shift());
      }
    }

    pump();
  };

  // 手动重试入口（UI 上的"抓取当前页"会调用它）
  window.__yunongGrab = function () { window.__yunongFetchSchedule(); };
})();
''';
