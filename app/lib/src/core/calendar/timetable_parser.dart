// 纯 Dart 课表解析器（HTML DOM + JSON 门户/正方接口，v2 纯 Dart 迁移）。
//
// 核心改进：
// 1. 使用 `package:html/parser.dart` 真正 DOM 解析，不再用正则切标签；
// 2. 维护 2D 占位矩阵（精确追踪 `rowspan` 与 `colspan`），彻底修复 rowspan 导致下方行星期右移 +1 天的审计缺陷；
// 3. 100% 兼容现有 YNAU 金智/强智/正方 HTML 结构、内置 fixtures 与门户周数据 JSON 合并；
// 4. 告警文案不含课程名/教师/教室明文（隐私红线），仅记录行列/块位置与周次节次原文。

import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../timetable_service.dart';
import 'week_parser.dart';

const int _kWeekdayColumns = 7;
const int _kMaxPeriod = 13;
const int _kMaxWarnings = 64;
const int _kPortalMaxDays = 7;
const int _kPortalMaxPeriods = 10;

final RegExp _blockSepRe = RegExp(
  r'(?:<br\s*/?>\s*)?-{5,}(?:\s*<br\s*/?>)*',
  caseSensitive: false,
);
final RegExp _bracketRe = RegExp(r'\[([^\[\]]*)\]');
final RegExp _periodSuffixRe = RegExp(r'(?:第\s*)?\d{1,2}(?:\s*[-~—至]\s*\d{1,2})?\s*节');
final RegExp _rowLabelRe = RegExp(r'第\s*\d{1,2}\s*(?:[-~—至]\s*\d{1,2}\s*)?节');
final RegExp _weekdayAltRe = RegExp(r'周[一二三四五六日天]');
final RegExp _zhengfangTimeRe = RegExp(
  r'(?:周[一二三四五六日天])?第?(\d{1,2})(?:[,，\-~—至](\d{1,2}))*节\{第?([^}]+)\}',
);

/// 解析失败细分原因。
enum TimetableParseFailureKind {
  badInput,
  noTable,
  noHeader,
  columnMismatch,
  empty,
}

/// 课表解析异常（与 [TimetableException] 错误码对齐，方便服务层直接透传）。
class TimetableParseException implements Exception {
  const TimetableParseException({
    required this.kind,
    required this.code,
    required this.message,
  });

  final TimetableParseFailureKind kind;

  /// 对齐 `TimetableService`：`BAD_INPUT` / `PARSE_FAILED` / `PARSE_EMPTY`。
  final String code;
  final String message;

  TimetableException toTimetableException() => describeFailure(code, message);

  @override
  String toString() => 'TimetableParseException($code/$kind): $message';
}

/// HTML 课表解析结果。
class TimetableParseResult {
  const TimetableParseResult({
    required this.courses,
    required this.warnings,
    required this.dataRowCount,
    required this.headerRowCount,
  });

  final List<StoredCourse> courses;
  final List<String> warnings;
  final int dataRowCount;
  final int headerRowCount;
}

/// JSON 课表解析/合并结果（对齐 Rust `schedule::MergedSchedule`）。
class ScheduleMergeResult {
  const ScheduleMergeResult({
    required this.courses,
    required this.warnings,
    required this.weeksSeen,
    required this.missingWeeks,
    this.weekcount,
  });

  final List<StoredCourse> courses;
  final List<String> warnings;
  final List<int> weeksSeen;
  final List<int> missingWeeks;
  final int? weekcount;

  bool get partial => missingWeeks.isNotEmpty;
}

/// 解析课表页 HTML（DOM + 2D rowspan/colspan 占位矩阵）。
TimetableParseResult parseTimetableHtml(String html, {String term = ''}) {
  if (html.trim().isEmpty) {
    throw const TimetableParseException(
      kind: TimetableParseFailureKind.badInput,
      code: 'BAD_INPUT',
      message: '课表 HTML 为空',
    );
  }

  final _Warnings warnings = _Warnings();
  final dom.Document doc = html_parser.parse(html);

  // ① 定位表格：优先精确匹配 id="timetable"（不区分大小写），其次 class 整词含 timetable。
  final dom.Element? table = _locateTable(doc);
  if (table == null) {
    throw const TimetableParseException(
      kind: TimetableParseFailureKind.noTable,
      code: 'PARSE_FAILED',
      message: '找不到课表表格（table#timetable）',
    );
  }

  // ② 收集当前表格的直接行（跳过嵌套 <table> 里的 <tr>）。
  final List<dom.Element> rows = _directTableRows(table);
  final _HeaderInfo? header = _findHeader(rows);
  if (header == null) {
    throw const TimetableParseException(
      kind: TimetableParseFailureKind.noHeader,
      code: 'PARSE_FAILED',
      message: '找不到含 7 个星期列的课表表头行',
    );
  }

  // 2D 占位矩阵：occupancy[rowIndex][colIndex] = 占用该格的来源信息（来自上方 rowspan）。
  final Map<int, Map<int, _OccupiedSlot>> occupancy = <int, Map<int, _OccupiedSlot>>{};
  final List<StoredCourse> courses = <StoredCourse>[];
  int dataRowCount = 0;
  int headerRowCount = 1;

  for (int rowIndex = header.rowIndex + 1; rowIndex < rows.length; rowIndex++) {
    final int rowNo = rowIndex + 1;
    final dom.Element row = rows[rowIndex];
    final List<dom.Element> cells = _directRowCells(row);
    if (cells.isEmpty) {
      continue;
    }

    // 个别页面会在表格中部重复输出表头行。
    if (_countWeekdayHeaders(cells) == _kWeekdayColumns) {
      headerRowCount += 1;
      continue;
    }

    // 统计本行是否含数据格。
    if (cells.any((dom.Element c) => c.localName?.toLowerCase() == 'td')) {
      dataRowCount += 1;
    }

    final Map<int, _OccupiedSlot> rowOcc =
        occupancy[rowIndex] ?? const <int, _OccupiedSlot>{};

    // 先处理整行纯空（但仍推进 rowspan 占位，防止上方 rowspan 错乱）。
    final bool allEmpty = cells.every((dom.Element c) => _cleanElementText(c).isEmpty);

    // R6 唯一允许的跨列大格例外（如"国庆放假"，可能带行首节次格）。
    final int lastColspan = _spanAttr(cells.last, 'colspan');
    if (cells.length <= 2 && lastColspan >= _kWeekdayColumns) {
      _markRowCellsOnlyForOccupancy(
        rowIndex: rowIndex,
        cells: cells,
        occupancy: occupancy,
      );
      warnings.push('第 $rowNo 行是整行跨列单元格：按「无课」处理（R6 例外）');
      continue;
    }

    // 检测"无角标列"的 7 格行（header 有角标列但本行没有任何 rowspan 占角标列，且恰好 7 个单元格）。
    final bool noRowLabelShortcut = header.firstWeekdayCol > 0 &&
        rowOcc.isEmpty &&
        cells.length == _kWeekdayColumns &&
        cells.every((dom.Element c) => _spanAttr(c, 'colspan') == 1);

    int cursorCol = noRowLabelShortcut ? header.firstWeekdayCol : 0;
    final List<_PlacedCell> placed = <_PlacedCell>[];
    for (final dom.Element cell in cells) {
      while (rowOcc.containsKey(cursorCol)) {
        cursorCol += 1;
      }
      final int colspan = _spanAttr(cell, 'colspan');
      final int rowspan = _spanAttr(cell, 'rowspan');
      placed.add(_PlacedCell(
        element: cell,
        startCol: cursorCol,
        colspan: colspan,
        rowspan: rowspan,
      ));
      // 把 rowspan > 1 的单元格登记到后续行对应的列，彻底消除 rowspan 导致的列偏移！
      if (rowspan > 1) {
        final String labelText = _cleanElementText(cell);
        for (int dr = 1; dr < rowspan; dr++) {
          final Map<int, _OccupiedSlot> futureRow =
              occupancy.putIfAbsent(rowIndex + dr, () => <int, _OccupiedSlot>{});
          for (int dc = 0; dc < colspan; dc++) {
            futureRow[cursorCol + dc] = _OccupiedSlot(labelText: labelText);
          }
        }
      }
      cursorCol += colspan;
    }

    // 计算本行覆盖到的最大逻辑列数（把尾部被上方 rowspan 占用的列也算进来）。
    int logicalCols = cursorCol;
    for (final int occupiedCol in rowOcc.keys) {
      if (occupiedCol + 1 > logicalCols) {
        logicalCols = occupiedCol + 1;
      }
    }

    // R6 列数校验：非纯空行必须与表头总列数（或无角标时的 7 列）匹配，绝不静默错位。
    final bool matchesTotal = logicalCols == header.totalColumns;
    final bool matchesNoCorner = noRowLabelShortcut && logicalCols == header.totalColumns;
    if (!allEmpty && !matchesTotal && !matchesNoCorner) {
      throw TimetableParseException(
        kind: TimetableParseFailureKind.columnMismatch,
        code: 'PARSE_FAILED',
        message: '第 $rowNo 行列数不匹配：期望 ${header.totalColumns} 列，实际 $logicalCols 列',
      );
    }

    if (allEmpty) {
      continue;
    }

    // 推断行首节次兜底（从所有在首个星期列之前的标签列中找「第N节」）。
    (int, int)? rowPeriod;
    String? nonPeriodLabel;
    for (final _PlacedCell cell in placed) {
      if (cell.startCol >= header.firstWeekdayCol) {
        continue;
      }
      final String label = _cleanElementText(cell.element);
      final (int, int)? parsed = _rowPeriod(label);
      if (parsed != null) {
        rowPeriod = parsed;
      } else if (label.isNotEmpty) {
        nonPeriodLabel ??= label;
      }
    }
    if (rowPeriod == null) {
      for (int c = 0; c < header.firstWeekdayCol; c++) {
        final _OccupiedSlot? occ = rowOcc[c];
        if (occ != null) {
          final (int, int)? parsed = _rowPeriod(occ.labelText);
          if (parsed != null) {
            rowPeriod = parsed;
            break;
          }
        }
      }
    }
    if (rowPeriod == null && nonPeriodLabel != null) {
      warnings.push(
        '第 $rowNo 行首格不是「第N节」（「${_clip(nonPeriodLabel, 16)}」）：'
        '已按 $_kWeekdayColumns 列对齐继续解析',
      );
    }

    // 把每个落在星期列上的单元格映射到表头记录的精确 weekday（1..7）。
    for (final _PlacedCell cell in placed) {
      final int? weekday = header.weekdayAtColumn(cell.startCol);
      if (weekday == null) {
        continue;
      }
      _parseCell(
        cell: cell.element,
        term: term,
        rowNo: rowNo,
        weekday: weekday,
        rowPeriod: rowPeriod,
        courses: courses,
        warnings: warnings,
      );
    }
  }

  final List<StoredCourse> deduped = _dedupeCourses(courses);
  if (deduped.isEmpty) {
    throw const TimetableParseException(
      kind: TimetableParseFailureKind.empty,
      code: 'PARSE_EMPTY',
      message: '未解析到课程：请确认本学期是否已排课',
    );
  }

  return TimetableParseResult(
    courses: deduped,
    warnings: warnings.toList(),
    dataRowCount: dataRowCount,
    headerRowCount: headerRowCount,
  );
}

/// 解析 JSON 课表响应（支持门户周数据 `SchedulePayload`、单周 `resultsJsonArr`、
/// 正方 `kbList` 以及通用 `rows`/`data`/`courses` 列表）。
ScheduleMergeResult parseTimetableJson(String jsonStr, {String term = ''}) {
  if (jsonStr.trim().isEmpty) {
    throw const TimetableParseException(
      kind: TimetableParseFailureKind.badInput,
      code: 'BAD_INPUT',
      message: '课表 JSON 为空',
    );
  }

  final Object? decoded;
  try {
    decoded = jsonDecode(jsonStr);
  } on FormatException catch (err) {
    throw TimetableParseException(
      kind: TimetableParseFailureKind.badInput,
      code: 'BAD_INPUT',
      message: '课表 JSON 格式无效：${err.message}',
    );
  }

  if (decoded is List<dynamic>) {
    return _parseCourseListJson(decoded, term: term);
  }
  if (decoded is! Map<String, dynamic>) {
    throw const TimetableParseException(
      kind: TimetableParseFailureKind.badInput,
      code: 'BAD_INPUT',
      message: '课表 JSON 顶层必须是对象或数组',
    );
  }

  final String effectiveTerm = term.isNotEmpty
      ? term
      : (decoded['term'] as String? ?? decoded['years'] as String? ?? '');

  // 1) YNAU 门户周数据合并形态：`{ "weeks": [ { "week": 1, "data": { "resultsJsonArr": ... } } ], ... }`
  if (decoded['weeks'] is List<dynamic>) {
    return _mergePortalSchedulePayload(decoded, term: effectiveTerm);
  }

  // 2) 单周门户接口原始响应：`{ "data": { "resultsJsonArr": [...] } }` 或 `{ "resultsJsonArr": [...] }`
  if (decoded['resultsJsonArr'] is List<dynamic>) {
    final int weekNo = _asInt(decoded['zs']) ?? 1;
    return _mergePortalSchedulePayload(
      <String, dynamic>{
        'weeks': <Map<String, dynamic>>[
          <String, dynamic>{'week': weekNo, 'data': decoded},
        ],
        'weekcount': _asInt(decoded['weekcount']),
      },
      term: effectiveTerm,
    );
  }
  if (decoded['data'] is Map<String, dynamic> &&
      (decoded['data'] as Map<String, dynamic>)['resultsJsonArr'] is List<dynamic>) {
    final Map<String, dynamic> data = decoded['data'] as Map<String, dynamic>;
    final int weekNo = _asInt(data['zs']) ?? 1;
    return _mergePortalSchedulePayload(
      <String, dynamic>{
        'weeks': <Map<String, dynamic>>[
          <String, dynamic>{'week': weekNo, 'data': data},
        ],
        'weekcount': _asInt(data['weekcount']),
      },
      term: effectiveTerm,
    );
  }

  // 3) 正方 / 通用列表接口：`kbList` / `rows` / `courses` / `data` (List)
  for (final String key in const <String>['kbList', 'rows', 'courses', 'data']) {
    final Object? value = decoded[key];
    if (value is List<dynamic>) {
      return _parseCourseListJson(value, term: effectiveTerm);
    }
    if (value is Map<String, dynamic>) {
      for (final String nestedKey in const <String>['kbList', 'rows', 'courses', 'list']) {
        final Object? nested = value[nestedKey];
        if (nested is List<dynamic>) {
          return _parseCourseListJson(nested, term: effectiveTerm);
        }
      }
    }
  }

  throw const TimetableParseException(
    kind: TimetableParseFailureKind.empty,
    code: 'PARSE_FAILED',
    message: '无法识别的课表 JSON 结构',
  );
}

// ---------------------------------------------------------------------------
// HTML DOM 定位与结构辅助
// ---------------------------------------------------------------------------

dom.Element? _locateTable(dom.Document doc) {
  dom.Element? byClass;
  for (final dom.Element table in doc.querySelectorAll('table')) {
    final String id = (table.attributes['id'] ?? '').trim();
    if (id.toLowerCase() == 'timetable') {
      return table;
    }
    if (byClass == null && _hasClassToken(table, 'timetable')) {
      byClass = table;
    }
  }
  return byClass;
}

/// 仅取当前 `<table>` 的直接 `<tr>`（支持 `thead`/`tbody`/`tfoot` 包裹），
/// 不进入嵌套子 `<table>`。
List<dom.Element> _directTableRows(dom.Element table) {
  final List<dom.Element> rows = <dom.Element>[];
  for (final dom.Element child in table.children) {
    final String tag = (child.localName ?? '').toLowerCase();
    if (tag == 'tr') {
      rows.add(child);
    } else if (tag == 'thead' || tag == 'tbody' || tag == 'tfoot') {
      for (final dom.Element sub in child.children) {
        if ((sub.localName ?? '').toLowerCase() == 'tr') {
          rows.add(sub);
        }
      }
    }
  }
  return rows;
}

List<dom.Element> _directRowCells(dom.Element row) {
  return row.children
      .where((dom.Element e) {
        final String tag = (e.localName ?? '').toLowerCase();
        return tag == 'td' || tag == 'th';
      })
      .toList(growable: false);
}

class _HeaderInfo {
  const _HeaderInfo({
    required this.rowIndex,
    required this.totalColumns,
    required this.weekdayCols,
  });

  final int rowIndex;
  final int totalColumns;

  /// 表头列下标 → 星期几（1..7）。
  final Map<int, int> weekdayCols;

  int get firstWeekdayCol =>
      weekdayCols.keys.reduce((int a, int b) => a < b ? a : b);

  int? weekdayAtColumn(int col) => weekdayCols[col];
}

_HeaderInfo? _findHeader(List<dom.Element> rows) {
  for (int i = 0; i < rows.length; i++) {
    final List<dom.Element> cells = _directRowCells(rows[i]);
    int col = 0;
    int weekdayIdx = 0;
    final Map<int, int> weekdayCols = <int, int>{};
    for (final dom.Element cell in cells) {
      final int colspan = _spanAttr(cell, 'colspan');
      final String text = _cleanElementText(cell);
      if (_isWeekdayHeader(text)) {
        weekdayIdx += 1;
        weekdayCols[col] = weekdayIdx;
      }
      col += colspan;
    }
    if (weekdayCols.length == _kWeekdayColumns) {
      return _HeaderInfo(
        rowIndex: i,
        totalColumns: col,
        weekdayCols: weekdayCols,
      );
    }
  }
  return null;
}

int _countWeekdayHeaders(List<dom.Element> cells) {
  int count = 0;
  for (final dom.Element cell in cells) {
    if (_isWeekdayHeader(_cleanElementText(cell))) {
      count += 1;
    }
  }
  return count;
}

bool _isWeekdayHeader(String text) =>
    text.contains('星期') || _weekdayAltRe.hasMatch(text);

int _spanAttr(dom.Element element, String attrName) {
  final String? raw = element.attributes[attrName];
  if (raw == null) {
    return 1;
  }
  final int? parsed = int.tryParse(raw.trim());
  if (parsed == null || parsed < 1) {
    return 1;
  }
  return parsed;
}

void _markRowCellsOnlyForOccupancy({
  required int rowIndex,
  required List<dom.Element> cells,
  required Map<int, Map<int, _OccupiedSlot>> occupancy,
}) {
  final Map<int, _OccupiedSlot> rowOcc =
      occupancy[rowIndex] ?? const <int, _OccupiedSlot>{};
  int col = 0;
  for (final dom.Element cell in cells) {
    while (rowOcc.containsKey(col)) {
      col += 1;
    }
    final int colspan = _spanAttr(cell, 'colspan');
    final int rowspan = _spanAttr(cell, 'rowspan');
    if (rowspan > 1) {
      final String label = _cleanElementText(cell);
      for (int dr = 1; dr < rowspan; dr++) {
        final Map<int, _OccupiedSlot> future =
            occupancy.putIfAbsent(rowIndex + dr, () => <int, _OccupiedSlot>{});
        for (int dc = 0; dc < colspan; dc++) {
          future[col + dc] = _OccupiedSlot(labelText: label);
        }
      }
    }
    col += colspan;
  }
}

class _OccupiedSlot {
  const _OccupiedSlot({required this.labelText});

  final String labelText;
}

class _PlacedCell {
  const _PlacedCell({
    required this.element,
    required this.startCol,
    required this.colspan,
    required this.rowspan,
  });

  final dom.Element element;
  final int startCol;
  final int colspan;
  final int rowspan;
}

// ---------------------------------------------------------------------------
// 单元格 → 课程块 → 字段（对齐 Rust R1-R5）
// ---------------------------------------------------------------------------

void _parseCell({
  required dom.Element cell,
  required String term,
  required int rowNo,
  required int weekday,
  required (int, int)? rowPeriod,
  required List<StoredCourse> courses,
  required _Warnings warnings,
}) {
  final List<String> sources = _cellSources(cell, rowNo, weekday, warnings);
  int blockNo = 0;
  for (final String source in sources) {
    for (final String blockHtml in _splitBlocks(source)) {
      blockNo += 1;
      final _Loc loc = _Loc(row: rowNo, weekday: weekday, block: blockNo);
      final StoredCourse? course = _parseBlock(
        blockHtml: blockHtml,
        term: term,
        weekday: weekday,
        rowPeriod: rowPeriod,
        loc: loc,
        warnings: warnings,
      );
      if (course != null) {
        courses.add(course);
      }
    }
  }
}

/// R1：只取 `div.kbcontent`（显式排除 `div.kbcontent1`）。
List<String> _cellSources(
  dom.Element cell,
  int rowNo,
  int weekday,
  _Warnings warnings,
) {
  final List<String> sources = <String>[];
  for (final dom.Element div in cell.querySelectorAll('div')) {
    if (_hasClassToken(div, 'kbcontent')) {
      sources.add(div.innerHtml);
    }
  }
  if (sources.isNotEmpty) {
    return sources;
  }
  if (_cleanElementText(cell).isEmpty) {
    return const <String>[];
  }

  warnings.push(
    '第 $rowNo 行·星期$weekday 的单元格没有 div.kbcontent：已退回整格解析（R1：疑似页面改版）',
  );
  // 克隆单元格并移除 div.kbcontent1，防止把简版重新吃进来。
  final dom.Element clone = cell.clone(true);
  for (final dom.Element div in clone.querySelectorAll('div')) {
    if (_hasClassToken(div, 'kbcontent1')) {
      div.remove();
    }
  }
  final String html = clone.innerHtml;
  if (_cleanHtmlText(html).isEmpty) {
    return const <String>[];
  }
  return <String>[html];
}

List<String> _splitBlocks(String html) {
  return html
      .split(_blockSepRe)
      .where((String part) => _cleanHtmlText(part).isNotEmpty)
      .toList(growable: false);
}

StoredCourse? _parseBlock({
  required String blockHtml,
  required String term,
  required int weekday,
  required (int, int)? rowPeriod,
  required _Loc loc,
  required _Warnings warnings,
}) {
  final dom.DocumentFragment fragment = html_parser.parseFragment(blockHtml);
  final List<dom.Element> fonts = fragment.querySelectorAll('font');

  if (fonts.isEmpty) {
    // 兼容正方教务纯 <br> 文本块（含 `{第1-16周}` 结构化时间标记）。
    final StoredCourse? zhengfang = _tryParseZhengfangBlock(
      blockHtml: blockHtml,
      term: term,
      weekday: weekday,
      rowPeriod: rowPeriod,
    );
    if (zhengfang != null) {
      return zhengfang;
    }
    warnings.push('$loc：课程块里没有任何 <font>，已跳过（R2/R5：旧实现会静默丢弃）');
    return null;
  }

  final _Fields fields = _Fields();
  for (final dom.Element font in fonts) {
    _collectFont(font, fields, loc, warnings);
  }

  final String? name = fields.name;
  if (name == null || name.isEmpty) {
    warnings.push('$loc：拿不到课程名（没有无 title 的 <font>），已丢弃该块（R5）');
    return null;
  }

  final String weeks = fields.weeks ?? '';
  if (weeks.isEmpty) {
    warnings.push('$loc：缺少周次（title=周次(节次)），已按空周次保留（R5）');
  } else if (parseWeeks(weeks).isEmpty) {
    warnings.push(
      '$loc：周次原文「${_clip(weeks, 24)}」无法展开（R8/R9），该课程可能永远显示为非本周',
    );
  }

  final (int, int)? range = fields.period ?? rowPeriod;
  if (range == null) {
    warnings.push('$loc：拿不到节次（[节次] 与行首「第N节」都失败），已丢弃该块（R5）');
    return null;
  }
  final (int startPeriod, int endPeriod) = range;
  if (startPeriod < 1 ||
      endPeriod < 1 ||
      startPeriod > endPeriod ||
      endPeriod > _kMaxPeriod) {
    warnings.push('$loc：节次区间 $startPeriod-$endPeriod 越界，已丢弃该块（R10a）');
    return null;
  }

  return StoredCourse(
    id: 0,
    term: term,
    name: name,
    weekday: weekday,
    startPeriod: startPeriod,
    endPeriod: endPeriod,
    weeks: weeks,
    room: fields.room,
    teacher: fields.teacher,
  );
}

/// 兼容正方教务 `<br>` 分隔单元格：`课程名<br>周二第1,2节{第1-16周}<br>教师<br>教室`。
StoredCourse? _tryParseZhengfangBlock({
  required String blockHtml,
  required String term,
  required int weekday,
  required (int, int)? rowPeriod,
}) {
  final List<String> lines = blockHtml
      .split(RegExp(r'<br\s*/?>', caseSensitive: false))
      .map(_cleanHtmlText)
      .where((String line) => line.isNotEmpty)
      .toList(growable: false);
  if (lines.length < 2) {
    return null;
  }
  int timeIdx = -1;
  RegExpMatch? timeMatch;
  for (int i = 1; i < lines.length; i++) {
    final RegExpMatch? m = _zhengfangTimeRe.firstMatch(lines[i]);
    if (m != null) {
      timeIdx = i;
      timeMatch = m;
      break;
    }
  }
  if (timeMatch == null || timeIdx < 1) {
    return null;
  }

  final String name = lines[0];
  final String weeksRaw = timeMatch.group(3)?.trim() ?? '';
  final String periodPart = lines[timeIdx].substring(0, lines[timeIdx].indexOf('{'));
  final (int, int)? period = _parsePeriods(periodPart) ?? rowPeriod;
  if (name.isEmpty || period == null) {
    return null;
  }
  final String? teacher = timeIdx + 1 < lines.length ? lines[timeIdx + 1] : null;
  final String? room = timeIdx + 2 < lines.length ? lines[timeIdx + 2] : null;

  return StoredCourse(
    id: 0,
    term: term,
    name: name,
    weekday: weekday,
    startPeriod: period.$1,
    endPeriod: period.$2,
    weeks: weeksRaw,
    room: (room == null || room.isEmpty) ? null : room,
    teacher: (teacher == null || teacher.isEmpty) ? null : teacher,
  );
}

void _collectFont(
  dom.Element font,
  _Fields fields,
  _Loc loc,
  _Warnings warnings,
) {
  final String text = _cleanElementText(font);
  final String title = font.attributes['title'] ?? '';
  final List<String> names = title
      .split(RegExp(r'[|｜]'))
      .map((String s) => s.trim())
      .where((String s) => s.isNotEmpty)
      .toList(growable: false);

  if (names.isEmpty) {
    if (text.isEmpty) {
      return;
    }
    if (fields.name == null) {
      fields.name = text;
    } else if (fields.name != text) {
      warnings.push('$loc：出现第二个无 title 的 <font>，已忽略（R3：疑似页面结构变化）');
    }
    return;
  }

  if (names.length == 1) {
    _applyField(fields, loc, warnings, names[0], text);
    return;
  }

  final List<String> values =
      text.split(RegExp(r'[|｜]')).map((String s) => s.trim()).toList(growable: false);
  if (values.length != names.length) {
    warnings.push(
      '$loc：title「${_clip(title, 24)}」有 ${names.length} 段、值有 ${values.length} 段，按位置取（R3 容错）',
    );
  }
  for (int i = 0; i < names.length; i++) {
    if (i >= values.length) {
      break;
    }
    final String value = values[i];
    if (value.isNotEmpty) {
      _applyField(fields, loc, warnings, names[i], value);
    }
  }
}

void _applyField(
  _Fields fields,
  _Loc loc,
  _Warnings warnings,
  String label,
  String value,
) {
  switch (_classifyLabel(label)) {
    case _FieldKind.name:
      fields.setName(value, loc, warnings);
    case _FieldKind.teacher:
      fields.setTeacher(value, loc, warnings);
    case _FieldKind.room:
      fields.setRoom(value, loc, warnings);
    case _FieldKind.weeks:
      final (String weeks, String? periodText) = _splitWeeksAndPeriod(value);
      fields.setWeeks(weeks, loc, warnings);
      if (periodText != null) {
        _applyPeriod(fields, periodText, loc, warnings);
      }
    case _FieldKind.period:
      _applyPeriod(fields, value, loc, warnings);
    case _FieldKind.unknown:
      warnings.push('$loc：未知的 title「${_clip(label, 16)}」，已忽略（R3）');
  }
}

void _applyPeriod(
  _Fields fields,
  String text,
  _Loc loc,
  _Warnings warnings,
) {
  final (int, int)? range = _parsePeriods(text);
  if (range == null) {
    warnings.push('$loc：节次原文「${_clip(text, 16)}」无法解析（R10a），将回退到行首「第N节」');
    return;
  }
  if (fields.period == null) {
    fields.period = range;
  } else if (fields.period != range) {
    warnings.push('$loc：节次重复出现且不一致（保留首次，R3）');
  }
}

enum _FieldKind { name, teacher, room, weeks, period, unknown }

_FieldKind _classifyLabel(String segment) {
  if (segment.contains('教师')) {
    return _FieldKind.teacher;
  }
  if (segment.contains('周次')) {
    return _FieldKind.weeks;
  }
  if (segment.contains('教室')) {
    return _FieldKind.room;
  }
  if (segment.contains('节次')) {
    return _FieldKind.period;
  }
  if (segment.contains('课程')) {
    return _FieldKind.name;
  }
  return _FieldKind.unknown;
}

(String, String?) _splitWeeksAndPeriod(String text) {
  final String normalized = text
      .replaceAll('［', '[')
      .replaceAll('【', '[')
      .replaceAll('］', ']')
      .replaceAll('】', ']');
  final RegExpMatch? bracket = _bracketRe.firstMatch(normalized);
  final String? bracketPeriod =
      bracket != null && bracket.group(1)!.trim().isNotEmpty
          ? bracket.group(1)!.trim()
          : null;
  final String withoutBrackets = normalized.replaceAll(_bracketRe, ' ');

  if (bracketPeriod != null) {
    return (_collapseWhitespace(withoutBrackets), bracketPeriod);
  }
  final RegExpMatch? suffix = _periodSuffixRe.firstMatch(withoutBrackets);
  if (suffix != null) {
    final String rest = withoutBrackets.substring(0, suffix.start) +
        withoutBrackets.substring(suffix.end);
    return (_collapseWhitespace(rest), suffix.group(0));
  }
  return (_collapseWhitespace(withoutBrackets), null);
}

(int, int)? _parsePeriods(String text) {
  final List<int> numbers = _numberRuns(text)
      .where((int v) => v >= 1 && v <= _kMaxPeriod)
      .toList(growable: false);
  if (numbers.isEmpty) {
    return null;
  }
  if (numbers.length == 1) {
    return (numbers[0], numbers[0]);
  }
  final int first = numbers.first;
  final int last = numbers.last;
  return first <= last ? (first, last) : (last, first);
}

(int, int)? _rowPeriod(String text) {
  final RegExpMatch? found = _rowLabelRe.firstMatch(text);
  if (found != null) {
    final (int, int)? range = _parsePeriods(found.group(0)!);
    if (range != null) {
      return range;
    }
  }
  final List<int> runs = _numberRuns(text);
  final int nonSpaceLen = text.replaceAll(RegExp(r'\s+'), '').length;
  if (runs.length == 1 && nonSpaceLen <= 4 && runs[0] >= 1 && runs[0] <= _kMaxPeriod) {
    return (runs[0], runs[0]);
  }
  return null;
}

List<StoredCourse> _dedupeCourses(List<StoredCourse> courses) {
  final Set<String> seen = <String>{};
  final List<StoredCourse> out = <StoredCourse>[];
  for (final StoredCourse course in courses) {
    final List<int> expanded = parseWeeks(course.weeks);
    final String weeksKey =
        expanded.isEmpty ? 'raw:${course.weeks}' : expanded.join(',');
    final String key = <String>[
      course.name,
      '${course.weekday}',
      '${course.startPeriod}',
      '${course.endPeriod}',
      weeksKey,
      course.room ?? '',
      course.teacher ?? '',
    ].join('\u0000');
    if (seen.add(key)) {
      out.add(course);
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// JSON 合并实现（对齐 Rust `crates/core/src/schedule.rs` + 正方/通用 JSON）
// ---------------------------------------------------------------------------

ScheduleMergeResult _mergePortalSchedulePayload(
  Map<String, dynamic> payload, {
  required String term,
}) {
  final _Warnings warnings = _Warnings();
  final List<Map<String, dynamic>> weekPayloads = <Map<String, dynamic>>[];
  final Object? rawWeeks = payload['weeks'];
  if (rawWeeks is List<dynamic>) {
    for (final Object? item in rawWeeks) {
      if (item is Map<String, dynamic>) {
        weekPayloads.add(item);
      }
    }
  }
  weekPayloads.sort((Map<String, dynamic> a, Map<String, dynamic> b) {
    return (_asInt(a['week']) ?? 0).compareTo(_asInt(b['week']) ?? 0);
  });

  // key -> weekday (0..6) -> period (0..9) -> Set<int> weeks
  final Map<_PortalCourseKey, Map<int, Map<int, Set<int>>>> slots =
      <_PortalCourseKey, Map<int, Map<int, Set<int>>>>{};
  final Set<int> weeksSeen = <int>{};

  for (final Map<String, dynamic> weekEntry in weekPayloads) {
    final int? weekNo = _asInt(weekEntry['week']);
    if (weekNo == null || weekNo <= 0) {
      continue;
    }
    weeksSeen.add(weekNo);
    final Object? data = weekEntry['data'];
    final Object? rawCells = data is Map<String, dynamic> ? data['resultsJsonArr'] : null;
    if (rawCells is! List<dynamic>) {
      warnings.push('第 $weekNo 周缺少 resultsJsonArr，已跳过');
      continue;
    }
    if (rawCells.length < _kPortalMaxDays) {
      warnings.push(
        '第 $weekNo 周只有 ${rawCells.length} 天（应为 $_kPortalMaxDays 天），按现有数据处理',
      );
    }
    final int dayLimit =
        rawCells.length < _kPortalMaxDays ? rawCells.length : _kPortalMaxDays;
    for (int dayIndex = 0; dayIndex < dayLimit; dayIndex++) {
      final Object? rawDay = rawCells[dayIndex];
      if (rawDay is! List<dynamic>) {
        warnings.push('第 $weekNo 周·周${_cnWeekday(dayIndex)} 的数据不是数组，已跳过');
        continue;
      }
      if (rawDay.length < _kPortalMaxPeriods) {
        warnings.push(
          '第 $weekNo 周·周${_cnWeekday(dayIndex)} 只有 ${rawDay.length} 节'
          '（应为 $_kPortalMaxPeriods 节），按现有数据处理',
        );
      }
      final int periodLimit =
          rawDay.length < _kPortalMaxPeriods ? rawDay.length : _kPortalMaxPeriods;
      for (int periodIndex = 0; periodIndex < periodLimit; periodIndex++) {
        final Object? cell = rawDay[periodIndex];
        if (cell is! String) {
          continue;
        }
        final _PortalCourseKey? parsed = _parsePortalCell(cell);
        if (parsed == null) {
          continue;
        }
        slots
            .putIfAbsent(parsed, () => <int, Map<int, Set<int>>>{})
            .putIfAbsent(dayIndex, () => <int, Set<int>>{})
            .putIfAbsent(periodIndex, () => <int>{})
            .add(weekNo);
      }
    }
  }

  final List<StoredCourse> courses = <StoredCourse>[];
  for (final MapEntry<_PortalCourseKey, Map<int, Map<int, Set<int>>>> entry
      in slots.entries) {
    final _PortalCourseKey key = entry.key;
    final List<int> sortedDays = entry.value.keys.toList()..sort();
    for (final int day in sortedDays) {
      final Map<int, Set<int>> periodMap = entry.value[day]!;
      final List<int> sortedPeriods = periodMap.keys.toList()..sort();
      int rangeStart = 0;
      int rangeEnd = 0;
      Set<int> rangeWeeks = <int>{};
      bool open = false;
      for (final int period in sortedPeriods) {
        final Set<int> weeks = periodMap[period]!;
        if (open && period == rangeEnd + 1 && _intSetEquals(weeks, rangeWeeks)) {
          rangeEnd = period;
          continue;
        }
        if (open) {
          courses.add(_buildPortalCourse(
            term: term,
            key: key,
            day: day,
            start: rangeStart,
            end: rangeEnd,
            weeks: rangeWeeks,
          ));
        }
        rangeStart = period;
        rangeEnd = period;
        rangeWeeks = weeks;
        open = true;
      }
      if (open) {
        courses.add(_buildPortalCourse(
          term: term,
          key: key,
          day: day,
          start: rangeStart,
          end: rangeEnd,
          weeks: rangeWeeks,
        ));
      }
    }
  }

  courses.sort((StoredCourse a, StoredCourse b) {
    final int c1 = a.weekday.compareTo(b.weekday);
    if (c1 != 0) {
      return c1;
    }
    final int c2 = a.startPeriod.compareTo(b.startPeriod);
    if (c2 != 0) {
      return c2;
    }
    final int c3 = a.endPeriod.compareTo(b.endPeriod);
    if (c3 != 0) {
      return c3;
    }
    return a.name.compareTo(b.name);
  });

  final Set<int> missing = <int>{};
  final Object? rawMissing = payload['missing_weeks'];
  if (rawMissing is List<dynamic>) {
    for (final Object? item in rawMissing) {
      final int? w = _asInt(item);
      if (w != null && w > 0) {
        missing.add(w);
      }
    }
  }

  final List<int> sortedSeen = weeksSeen.toList()..sort();
  final List<int> sortedMissing = missing.toList()..sort();
  return ScheduleMergeResult(
    courses: courses,
    warnings: warnings.toList(),
    weeksSeen: sortedSeen,
    missingWeeks: sortedMissing,
    weekcount: _asInt(payload['weekcount']),
  );
}

StoredCourse _buildPortalCourse({
  required String term,
  required _PortalCourseKey key,
  required int day,
  required int start,
  required int end,
  required Set<int> weeks,
}) {
  return StoredCourse(
    id: 0,
    term: term,
    name: key.name,
    weekday: day + 1,
    startPeriod: start + 1,
    endPeriod: end + 1,
    weeks: compressWeeks(weeks),
    room: key.room,
    teacher: key.teacher,
  );
}

_PortalCourseKey? _parsePortalCell(String raw) {
  final String trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == '-' || trimmed == '--') {
    return null;
  }
  final List<String> parts =
      trimmed.split(',').map((String s) => s.trim()).toList(growable: false);
  final String name = parts.isEmpty ? '' : parts[0];
  if (name.isEmpty) {
    return null;
  }
  final String? room =
      parts.length >= 2 && parts[1].isNotEmpty ? parts[1] : null;
  String? teacher;
  if (parts.length >= 3) {
    final String last = parts.last;
    if (last.isNotEmpty && !last.endsWith(';')) {
      teacher = last;
    }
  }
  return _PortalCourseKey(name: name, room: room, teacher: teacher);
}

ScheduleMergeResult _parseCourseListJson(
  List<dynamic> list, {
  required String term,
}) {
  final _Warnings warnings = _Warnings();
  final List<StoredCourse> courses = <StoredCourse>[];
  final Set<int> weeksSeen = <int>{};

  for (int i = 0; i < list.length; i++) {
    final Object? raw = list[i];
    if (raw is! Map<String, dynamic>) {
      continue;
    }
    final String name = _firstNonEmptyString(
      raw,
      const <String>['name', 'kcmc', 'courseName', 'course_name'],
    );
    if (name.isEmpty) {
      warnings.push('JSON 第 ${i + 1} 条记录缺少课程名，已跳过');
      continue;
    }
    final int? weekday = _parseWeekdayValue(
      raw['weekday'] ?? raw['xqj'] ?? raw['dayOfWeek'] ?? raw['day'],
    );
    if (weekday == null || weekday < 1 || weekday > 7) {
      warnings.push('JSON 第 ${i + 1} 条记录星期值无效，已跳过');
      continue;
    }

    int? startPeriod = _asInt(raw['start_period'] ?? raw['startPeriod'] ?? raw['ksjc']);
    int? endPeriod = _asInt(raw['end_period'] ?? raw['endPeriod'] ?? raw['jsjc']);
    if (startPeriod == null || endPeriod == null) {
      final String jcs = _firstNonEmptyString(
        raw,
        const <String>['jcs', 'jcor', 'period', 'periods', 'section'],
      );
      final (int, int)? parsed = _parsePeriods(jcs);
      if (parsed != null) {
        startPeriod = parsed.$1;
        endPeriod = parsed.$2;
      }
    }
    if (startPeriod == null ||
        endPeriod == null ||
        startPeriod < 1 ||
        endPeriod > _kMaxPeriod ||
        startPeriod > endPeriod) {
      warnings.push('JSON 第 ${i + 1} 条记录节次无效，已跳过');
      continue;
    }

    final String weeks = _firstNonEmptyString(
      raw,
      const <String>['weeks', 'zcd', 'week', 'zc'],
    );
    final List<int> expanded = parseWeeks(weeks);
    weeksSeen.addAll(expanded);

    final String roomStr = _firstNonEmptyString(
      raw,
      const <String>['room', 'cdmc', 'classroom', 'location'],
    );
    final String teacherStr = _firstNonEmptyString(
      raw,
      const <String>['teacher', 'xm', 'teacherName', 'teacher_name'],
    );

    courses.add(StoredCourse(
      id: 0,
      term: term,
      name: name,
      weekday: weekday,
      startPeriod: startPeriod,
      endPeriod: endPeriod,
      weeks: weeks,
      room: roomStr.isEmpty ? null : roomStr,
      teacher: teacherStr.isEmpty ? null : teacherStr,
    ));
  }

  final List<StoredCourse> deduped = _dedupeCourses(courses);
  final List<int> sortedWeeks = weeksSeen.toList()..sort();
  return ScheduleMergeResult(
    courses: deduped,
    warnings: warnings.toList(),
    weeksSeen: sortedWeeks,
    missingWeeks: const <int>[],
    weekcount: sortedWeeks.isEmpty ? null : sortedWeeks.last,
  );
}

// ---------------------------------------------------------------------------
// 通用文本与数据结构辅助
// ---------------------------------------------------------------------------

class _PortalCourseKey {
  const _PortalCourseKey({required this.name, this.room, this.teacher});

  final String name;
  final String? room;
  final String? teacher;

  @override
  bool operator ==(Object other) =>
      other is _PortalCourseKey &&
      other.name == name &&
      other.room == room &&
      other.teacher == teacher;

  @override
  int get hashCode => Object.hash(name, room, teacher);
}

class _Fields {
  String? name;
  String? teacher;
  String? room;
  String? weeks;
  (int, int)? period;

  void setName(String value, _Loc loc, _Warnings warnings) {
    if (value.isEmpty) {
      return;
    }
    if (name == null) {
      name = value;
    } else if (name != value) {
      warnings.push('$loc：字段「课程名」重复出现且值不同，保留首次值（R3：疑似页面结构变化）');
    }
  }

  void setTeacher(String value, _Loc loc, _Warnings warnings) {
    if (value.isEmpty) {
      return;
    }
    if (teacher == null) {
      teacher = value;
    } else if (teacher != value) {
      warnings.push('$loc：字段「教师」重复出现且值不同，保留首次值（R3：疑似页面结构变化）');
    }
  }

  void setRoom(String value, _Loc loc, _Warnings warnings) {
    if (value.isEmpty) {
      return;
    }
    if (room == null) {
      room = value;
    } else if (room != value) {
      warnings.push('$loc：字段「教室」重复出现且值不同，保留首次值（R3：疑似页面结构变化）');
    }
  }

  void setWeeks(String value, _Loc loc, _Warnings warnings) {
    if (value.isEmpty) {
      return;
    }
    if (weeks == null) {
      weeks = value;
    } else if (weeks != value) {
      warnings.push('$loc：字段「周次」重复出现且值不同，保留首次值（R3：疑似页面结构变化）');
    }
  }
}

class _Loc {
  const _Loc({required this.row, required this.weekday, required this.block});

  final int row;
  final int weekday;
  final int block;

  @override
  String toString() => '第 $row 行·星期$weekday·第 $block 块';
}

class _Warnings {
  final List<String> _items = <String>[];
  int _suppressed = 0;

  void push(String message) {
    if (_items.length < _kMaxWarnings) {
      _items.add(message);
    } else {
      _suppressed += 1;
    }
  }

  List<String> toList() {
    if (_suppressed > 0) {
      return <String>[
        ..._items,
        '另有 $_suppressed 条告警因超过 $_kMaxWarnings 条上限被省略',
      ];
    }
    return List<String>.unmodifiable(_items);
  }
}

bool _hasClassToken(dom.Element element, String token) {
  final String raw = element.attributes['class'] ?? '';
  final String lower = token.toLowerCase();
  return raw
      .split(RegExp(r'\s+'))
      .any((String part) => part.toLowerCase() == lower);
}

/// R3 `get_text("")` 语义：不插空格拼接文本节点，清掉 `\u00A0`（`&nbsp;`），折叠连续空白。
String _cleanElementText(dom.Element element) => _collapseWhitespace(element.text);

String _cleanHtmlText(String html) =>
    _collapseWhitespace(html_parser.parseFragment(html).text ?? '');

String _collapseWhitespace(String raw) {
  final String cleaned = raw.replaceAll('\u00A0', '');
  final StringBuffer out = StringBuffer();
  bool lastSpace = false;
  for (final int codeUnit in cleaned.codeUnits) {
    final bool isWs = codeUnit == 0x20 ||
        codeUnit == 0x09 ||
        codeUnit == 0x0A ||
        codeUnit == 0x0D ||
        codeUnit == 0x0C;
    if (isWs) {
      if (out.isNotEmpty && !lastSpace) {
        out.write(' ');
        lastSpace = true;
      }
    } else {
      out.writeCharCode(codeUnit);
      lastSpace = false;
    }
  }
  return out.toString().trim();
}

List<int> _numberRuns(String text) {
  final List<int> out = <int>[];
  int? current;
  for (final int unit in text.codeUnits) {
    int? digit;
    if (unit >= 0x30 && unit <= 0x39) {
      digit = unit - 0x30;
    } else if (unit >= 0xFF10 && unit <= 0xFF19) {
      digit = unit - 0xFF10;
    }
    if (digit != null) {
      current = (current ?? 0) * 10 + digit;
    } else if (current != null) {
      out.add(current);
      current = null;
    }
  }
  if (current != null) {
    out.add(current);
  }
  return out;
}

String _clip(String text, int maxChars) {
  final List<int> runes = text.runes.toList(growable: false);
  if (runes.length <= maxChars) {
    return text;
  }
  return '${String.fromCharCodes(runes.take(maxChars))}…';
}

String _cnWeekday(int dayIndex) {
  const List<String> names = <String>['一', '二', '三', '四', '五', '六', '日'];
  return dayIndex >= 0 && dayIndex < names.length ? names[dayIndex] : '?';
}

bool _intSetEquals(Set<int> a, Set<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (final int v in a) {
    if (!b.contains(v)) {
      return false;
    }
  }
  return true;
}

int? _asInt(Object? value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value.trim());
  }
  return null;
}

int? _parseWeekdayValue(Object? value) {
  final int? direct = _asInt(value);
  if (direct != null) {
    return direct;
  }
  if (value is String) {
    final String text = value.trim();
    const Map<String, int> cn = <String, int>{
      '一': 1,
      '二': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '日': 7,
      '天': 7,
    };
    for (final MapEntry<String, int> entry in cn.entries) {
      if (text.endsWith(entry.key)) {
        return entry.value;
      }
    }
  }
  return null;
}

String _firstNonEmptyString(Map<String, dynamic> map, List<String> keys) {
  for (final String key in keys) {
    final Object? v = map[key];
    if (v is String && v.trim().isNotEmpty) {
      return v.trim();
    }
  }
  return '';
}
