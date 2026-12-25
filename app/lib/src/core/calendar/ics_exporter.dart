// 纯 Dart RFC 5545 ICS 日历导出器（v2 纯 Dart 迁移）。
//
// 契约：
// - 输出标准 RFC 5545 VCALENDAR + VTIMEZONE (Asia/Shanghai) + 逐周展开的 VEVENT；
// - 行尾严格 CRLF（\r\n），UTF-8 编码（无 BOM），内容行按 75 字节（UTF-8 octets）折行且不劈裂多字节字符；
// - 文本转义遵守 RFC 5545 §3.3.11（\\、\;、\,、\n）；
// - UID 基于内容 SHA-256（term + name + weekday + start/end period + room + week），
//   独立于自增 id / 插入顺序 / 开学日 / DTSTAMP，重抓或修改开学日不会制造重复事件；
// - 学期开始日缺失或非法时抛 TERM_START_UNKNOWN（readableExportFailure），绝不猜日期、绝不建空文件。

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../timetable_service.dart';
import 'week_parser.dart';

/// 展开后的单个全天上课事件。
class IcsExportedEvent {
  const IcsExportedEvent({
    required this.uid,
    required this.date,
    required this.summary,
    this.location,
    required this.description,
  });

  final String uid;
  final DateTime date;
  final String summary;
  final String? location;
  final String description;
}

/// 纯内存构造结果（便于离线测试与落盘解耦）。
class IcsBuildResult {
  const IcsBuildResult({
    required this.content,
    required this.events,
  });

  final String content;
  final List<IcsExportedEvent> events;

  int get eventCount => events.length;
}

/// 计算确定性稳定 UID（16 位十六进制 SHA-256 + `@yunong`）。
String computeEventUid({
  required String term,
  required StoredCourse course,
  required int week,
}) {
  final String seed = <String>[
    term.trim(),
    course.name.trim(),
    '${course.weekday}',
    '${course.startPeriod}',
    '${course.endPeriod}',
    (course.room ?? '').trim(),
    'w$week',
  ].join('|');
  final String hex = sha256.convert(utf8.encode(seed)).toString();
  return '${hex.substring(0, 16)}@yunong';
}

/// 把一门课按 [termStart]（第 1 周周一）展开成每周一个全天事件。
///
/// 星期越界或周次无法展开的课程安全跳过，不中断整学期导出。
List<IcsExportedEvent> expandCourseToEvents({
  required String term,
  required DateTime termStart,
  required StoredCourse course,
}) {
  if (course.weekday < 1 || course.weekday > 7) {
    return const <IcsExportedEvent>[];
  }
  final List<int> weeks = parseWeeks(course.weeks);
  if (weeks.isEmpty) {
    return const <IcsExportedEvent>[];
  }
  final String summary = _summaryFor(course);
  final String description = _descriptionFor(course);
  final String? room =
      course.room?.trim().isNotEmpty == true ? course.room!.trim() : null;

  final List<IcsExportedEvent> out = <IcsExportedEvent>[];
  for (final int week in weeks) {
    final DateTime? date = dateForWeekAndWeekday(
      termStart: termStart,
      week: week,
      weekday: course.weekday,
    );
    if (date == null) {
      continue;
    }
    out.add(IcsExportedEvent(
      uid: computeEventUid(term: term, course: course, week: week),
      date: date,
      summary: summary,
      location: room,
      description: description,
    ));
  }
  return out;
}

/// 按 RFC 5545 构造完整 `.ics` 字符串。
///
/// - [term] 为空抛 `BAD_INPUT`；
/// - [termStartIso] 为空或非法日期（如 `2026-02-31`）抛 `TERM_START_UNKNOWN`。
IcsBuildResult buildIcsCalendar({
  required String term,
  required String termStartIso,
  required List<StoredCourse> courses,
  DateTime? nowUtc,
}) {
  final String trimmedTerm = term.trim();
  if (trimmedTerm.isEmpty) {
    throw readableExportFailure(describeFailure('BAD_INPUT', '学期不能为空'));
  }

  final String trimmedStart = termStartIso.trim();
  if (trimmedStart.isEmpty) {
    throw readableExportFailure(describeFailure(
      'TERM_START_UNKNOWN',
      '「$trimmedTerm」的开学日期还没确认（第 1 周周一）',
    ));
  }
  final DateTime? termStart = parseIsoDate(trimmedStart);
  if (termStart == null) {
    throw readableExportFailure(describeFailure(
      'TERM_START_UNKNOWN',
      '「$trimmedTerm」的开学日期「$trimmedStart」无效，请重新确认',
    ));
  }

  final List<IcsExportedEvent> events = <IcsExportedEvent>[];
  for (final StoredCourse course in courses) {
    events.addAll(expandCourseToEvents(
      term: trimmedTerm,
      termStart: termStart,
      course: course,
    ));
  }
  // 稳定排序（日期 → UID），保证同一课表导出两次字节级一致。
  events.sort((IcsExportedEvent a, IcsExportedEvent b) {
    final int d = a.date.compareTo(b.date);
    if (d != 0) {
      return d;
    }
    return a.uid.compareTo(b.uid);
  });

  final String dtstamp = formatUtcStamp(nowUtc ?? DateTime.now().toUtc());
  final String content = renderIcsCalendar(
    term: trimmedTerm,
    events: events,
    dtstamp: dtstamp,
  );
  return IcsBuildResult(content: content, events: events);
}

/// 纯渲染函数：给定事件列表与 `DTSTAMP`（`YYYYMMDDTHHMMSSZ`），输出 RFC 5545 文本。
String renderIcsCalendar({
  required String term,
  required List<IcsExportedEvent> events,
  required String dtstamp,
}) {
  final StringBuffer out = StringBuffer();
  void push(String line) {
    out.write(foldIcsLine(line));
    out.write('\r\n');
  }

  push('BEGIN:VCALENDAR');
  push('VERSION:2.0');
  push('PRODID:-//yunong//timetable//ZH');
  push('CALSCALE:GREGORIAN');
  push('METHOD:PUBLISH');
  if (term.trim().isNotEmpty) {
    push('X-WR-CALNAME:${escapeIcsText(term.trim())}');
  }
  push('X-WR-TIMEZONE:Asia/Shanghai');

  // RFC 5545 标准 VTIMEZONE（Asia/Shanghai，UTC+0800 无夏令时）。
  push('BEGIN:VTIMEZONE');
  push('TZID:Asia/Shanghai');
  push('BEGIN:STANDARD');
  push('DTSTART:19700101T000000');
  push('TZOFFSETFROM:+0800');
  push('TZOFFSETTO:+0800');
  push('TZNAME:CST');
  push('END:STANDARD');
  push('END:VTIMEZONE');

  for (final IcsExportedEvent event in events) {
    final DateTime nextDay = DateTime.utc(
      event.date.year,
      event.date.month,
      event.date.day,
    ).add(const Duration(days: 1));
    push('BEGIN:VEVENT');
    push('UID:${event.uid}');
    push('DTSTAMP:$dtstamp');
    push('DTSTART;VALUE=DATE:${_ymdCompact(event.date)}');
    push('DTEND;VALUE=DATE:${_ymdCompact(nextDay)}');
    push('SUMMARY:${escapeIcsText(event.summary)}');
    if (event.location != null && event.location!.trim().isNotEmpty) {
      push('LOCATION:${escapeIcsText(event.location!.trim())}');
    }
    if (event.description.trim().isNotEmpty) {
      push('DESCRIPTION:${escapeIcsText(event.description)}');
    }
    push('END:VEVENT');
  }

  push('END:VCALENDAR');
  return out.toString();
}

/// 导出某学期课表到 `.ics` 文件（UTF-8 无 BOM、CRLF 行尾、同名自动加 `(2)`）。
Future<IcsExportResult> exportIcsToFile({
  required String term,
  required String termStartIso,
  required List<StoredCourse> courses,
  required String directory,
  bool Function(String path)? pathExists,
  DateTime? nowUtc,
}) async {
  // 先完整构建内容：开学日未确认/无效时绝不在磁盘留下空目录或半份文件。
  final IcsBuildResult built = buildIcsCalendar(
    term: term,
    termStartIso: termStartIso,
    courses: courses,
    nowUtc: nowUtc,
  );

  final String outPath = uniqueIcsPath(
    directory: directory,
    fileName: icsFileName(term.trim()),
    exists: pathExists ?? (String p) => File(p).existsSync(),
  );

  try {
    final File file = File(outPath);
    if (!file.parent.existsSync()) {
      await file.parent.create(recursive: true);
    }
    await file.writeAsBytes(utf8.encode(built.content), flush: true);
  } on Object catch (err) {
    throw readableExportFailure(describeFailure('STORAGE', '写日历文件失败：$err'));
  }

  return IcsExportResult(path: outPath, events: built.eventCount);
}

/// RFC 5545 §3.3.11 TEXT 转义：先转 `\`，再转 `;`、`,`、换行（`\r\n`/`\r`/`\n` → `\n`）。
String escapeIcsText(String text) {
  final StringBuffer out = StringBuffer();
  for (int i = 0; i < text.length; i++) {
    final int code = text.codeUnitAt(i);
    if (code == 0x5C) {
      out.write(r'\\');
    } else if (code == 0x3B) {
      out.write(r'\;');
    } else if (code == 0x2C) {
      out.write(r'\,');
    } else if (code == 0x0D) {
      if (i + 1 < text.length && text.codeUnitAt(i + 1) == 0x0A) {
        i += 1;
      }
      out.write(r'\n');
    } else if (code == 0x0A) {
      out.write(r'\n');
    } else {
      out.writeCharCode(code);
    }
  }
  return out.toString();
}

/// RFC 5545 §3.1 折行：每行 ≤75 UTF-8 字节，续行以单个空格开头，不劈裂多字节字符。
String foldIcsLine(String line) {
  const int limit = 75;
  final StringBuffer out = StringBuffer();
  int usedOctets = 0;
  bool firstLine = true;
  for (final int rune in line.runes) {
    final String ch = String.fromCharCode(rune);
    final int octets = utf8.encode(ch).length;
    final int maxForCurrent = firstLine ? limit : limit - 1;
    if (usedOctets > 0 && usedOctets + octets > maxForCurrent) {
      out.write('\r\n ');
      usedOctets = 0;
      firstLine = false;
    }
    out.write(ch);
    usedOctets += octets;
  }
  return out.toString();
}

/// 格式化 UTC `DTSTAMP`（`YYYYMMDDTHHMMSSZ`）。
String formatUtcStamp(DateTime utc) {
  final DateTime t = utc.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final String y = t.year.toString().padLeft(4, '0');
  return '$y${two(t.month)}${two(t.day)}T${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
}

String _ymdCompact(DateTime date) {
  final String y = date.year.toString().padLeft(4, '0');
  final String m = date.month.toString().padLeft(2, '0');
  final String d = date.day.toString().padLeft(2, '0');
  return '$y$m$d';
}

String _summaryFor(StoredCourse course) {
  final String periodLabel = course.endPeriod > course.startPeriod
      ? '${course.startPeriod}-${course.endPeriod}节'
      : '${course.startPeriod}节';
  final String name = course.name.trim();
  final String? room =
      course.room?.trim().isNotEmpty == true ? course.room!.trim() : null;
  return room == null ? '$name（$periodLabel）' : '$name（$periodLabel）@$room';
}

String _descriptionFor(StoredCourse course) {
  final List<String> parts = <String>[];
  final String? teacher =
      course.teacher?.trim().isNotEmpty == true ? course.teacher!.trim() : null;
  if (teacher != null) {
    parts.add('教师：$teacher');
  }
  final String weeks = course.weeks.trim();
  if (weeks.isNotEmpty) {
    parts.add('周次：$weeks');
  }
  return parts.join('；');
}
