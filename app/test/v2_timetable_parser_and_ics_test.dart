// v2 纯 Dart 课表解析器、周次解析、ICS 导出与 CampusAdapter 回归测试（完全离线，无 Rust DLL 依赖）。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/adapters/campus/campus_adapter.dart';
import 'package:yunong/src/adapters/campus_ynau/ynau_campus_adapter.dart';
import 'package:yunong/src/core/calendar/ics_exporter.dart';
import 'package:yunong/src/core/calendar/timetable_parser.dart';
import 'package:yunong/src/core/calendar/week_parser.dart';
import 'package:yunong/src/core/timetable_service.dart';

String _unfoldIcs(String ics) => ics.replaceAll('\r\n ', '');

List<String> _extractUids(String ics) {
  final String unfolded = _unfoldIcs(ics);
  return unfolded
      .split('\r\n')
      .where((String line) => line.startsWith('UID:'))
      .map((String line) => line.substring(4))
      .toList(growable: false);
}

void main() {
  group('week_parser：逐 token 奇偶周次与日期校验', () {
    test('核心审计修复："1-8单,2-16双" 按分段独立判奇偶，绝不返回空', () {
      expect(
        parseWeeks('1-8单,2-16双'),
        <int>[1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16],
      );
      expect(
        parseWeeks('1-8(单); 2-16(双)'),
        <int>[1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16],
      );
    });

    test('支持常见教务写法与全角标点/数字', () {
      expect(parseWeeks('1-16周'), List<int>.generate(16, (int i) => i + 1));
      expect(parseWeeks('1-8(单)'), <int>[1, 3, 5, 7]);
      expect(parseWeeks('2-10双周'), <int>[2, 4, 6, 8, 10]);
      expect(parseWeeks('3,5,7-9'), <int>[3, 5, 7, 8, 9]);
      expect(parseWeeks('第1-12周'), List<int>.generate(12, (int i) => i + 1));
      expect(parseWeeks('1～4周，6、8—10(双)'), <int>[1, 2, 3, 4, 6, 8, 10]);
      expect(parseWeeks('１－４周'), <int>[1, 2, 3, 4]);
      expect(parseWeeks('8-5'), <int>[5, 6, 7, 8]);
    });

    test('脏输入安全跳过不崩溃', () {
      expect(parseWeeks(''), isEmpty);
      expect(parseWeeks('待定'), isEmpty);
      expect(parseWeeks('1-8单双'), isEmpty);
      expect(parseWeeks('0, -1, 1-999999999').length, lessThanOrEqualTo(kMaxReasonableWeek));
    });

    test('compressWeeks 压缩与 parseWeeks 往返一致', () {
      expect(compressWeeks(<int>[1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12]), '1-8,10-12');
      expect(compressWeeks(<int>[3]), '3');
      expect(compressWeeks(<int>[]), '');
      expect(parseWeeks(compressWeeks(<int>[1, 2, 3, 5, 7, 8, 9])), <int>[1, 2, 3, 5, 7, 8, 9]);
    });

    test('parseIsoDate 严格拒绝不存在的日历日期（如 2026-02-31）', () {
      expect(parseIsoDate('2026-02-31'), isNull);
      expect(parseIsoDate('2026-02-29'), isNull, reason: '2026 不是闰年');
      expect(parseIsoDate('2026-04-31'), isNull);
      expect(parseIsoDate('2026-13-01'), isNull);
      expect(parseIsoDate('2026-00-10'), isNull);
      expect(parseIsoDate(''), isNull);
      expect(parseIsoDate('not-a-date'), isNull);
      expect(parseIsoDate('2024-02-29'), DateTime(2024, 2, 29));
      expect(parseIsoDate('2026-09-07'), DateTime(2026, 9, 7));
    });

    test('dateForWeekAndWeekday 与 weekNumberForDate 周一锚定换算', () {
      final DateTime start = parseIsoDate('2026-09-07')!;
      // 非周一输入自动锚定到同周周一
      expect(
        dateForWeekAndWeekday(termStart: DateTime(2026, 9, 9), week: 1, weekday: 1),
        DateTime(2026, 9, 7),
      );
      expect(
        dateForWeekAndWeekday(termStart: start, week: 16, weekday: 7),
        DateTime(2026, 12, 27),
      );
      expect(dateForWeekAndWeekday(termStart: start, week: 0, weekday: 1), isNull);
      expect(dateForWeekAndWeekday(termStart: start, week: 1, weekday: 8), isNull);

      expect(weekNumberForDate(termStart: start, date: DateTime(2026, 9, 6)), isNull);
      expect(weekNumberForDate(termStart: start, date: DateTime(2026, 9, 7)), 1);
      expect(weekNumberForDate(termStart: start, date: DateTime(2026, 11, 1)), 8);
      expect(weekNumberForDate(termStart: start, date: DateTime(2026, 11, 2)), 9);
    });
  });

  group('timetable_parser：DOM 解析 + rowspan 占位矩阵 + JSON 合并', () {
    test('解析内置 fixture timetable_sample.html', () {
      final String html = File('assets/fixtures/timetable_sample.html').readAsStringSync();
      final TimetableParseResult result = parseTimetableHtml(html, term: '2026-2027-1');

      expect(result.courses, hasLength(3));
      expect(result.warnings, isEmpty);
      expect(result.dataRowCount, 2);

      final StoredCourse math = result.courses.firstWhere((StoredCourse c) => c.name == '高等数学A');
      expect(math.weekday, 1);
      expect(math.startPeriod, 1);
      expect(math.endPeriod, 2);
      expect(math.weeks, '1-16');
      expect(math.room, '东校区1教305');
      expect(math.teacher, '张老师');

      final StoredCourse english = result.courses.firstWhere((StoredCourse c) => c.name == '大学英语');
      expect(english.weekday, 3);
      expect(english.startPeriod, 1);
      expect(english.endPeriod, 2);

      final StoredCourse ds = result.courses.firstWhere((StoredCourse c) => c.name == '数据结构');
      expect(ds.weekday, 2);
      expect(ds.startPeriod, 3);
      expect(ds.endPeriod, 4);
      expect(ds.weeks, '1-8');
    });

    test('改版页面 fixture timetable_revamp.html 必须显式报 PARSE_FAILED（绝不返回空表）', () {
      final String html = File('assets/fixtures/timetable_revamp.html').readAsStringSync();
      expect(
        () => parseTimetableHtml(html, term: '2026-2027-1'),
        throwsA(isA<TimetableParseException>()
            .having((TimetableParseException e) => e.code, 'code', 'PARSE_FAILED')
            .having((TimetableParseException e) => e.kind, 'kind', TimetableParseFailureKind.noTable)),
      );
    });

    test('核心审计修复：rowspan 单元格下方行的课程星期严格对齐，不右移 +1 天', () {
      const String html = '''
<html><body>
<table id="timetable">
  <tr>
    <th>节次</th>
    <th>星期一</th><th>星期二</th><th>星期三</th><th>星期四</th>
    <th>星期五</th><th>星期六</th><th>星期日</th>
  </tr>
  <tr>
    <th>第1节</th>
    <td rowspan="2">
      <div class="kbcontent">
        <font>跨行物理实验</font>
        <font title="教师">陈老师</font>
        <font title="周次(节次)">1-8单,2-16双[01-04节]</font>
        <font title="教室">实验楼201</font>
      </div>
    </td>
    <td></td><td></td><td></td><td></td><td></td><td></td>
  </tr>
  <tr>
    <th>第3节</th>
    <!-- 星期一被上方 rowspan="2" 占用，此处首个 td 是星期二！ -->
    <td>
      <div class="kbcontent">
        <font>线性代数</font>
        <font title="教师">刘老师</font>
        <font title="周次(节次)">1-16[03-04节]</font>
        <font title="教室">一教102</font>
      </div>
    </td>
    <td></td>
    <td>
      <div class="kbcontent">
        <font>概率论</font>
        <font title="教师">赵老师</font>
        <font title="周次(节次)">1-12[03-04节]</font>
        <font title="教室">二教303</font>
      </div>
    </td>
    <td></td><td></td><td></td>
  </tr>
</table>
</body></html>
''';
      final TimetableParseResult result = parseTimetableHtml(html, term: '2026-2027-1');
      expect(result.courses, hasLength(3));

      final StoredCourse lab = result.courses.firstWhere((StoredCourse c) => c.name == '跨行物理实验');
      expect(lab.weekday, 1);
      expect(lab.startPeriod, 1);
      expect(lab.endPeriod, 4);
      expect(parseWeeks(lab.weeks), <int>[1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16]);

      final StoredCourse linear = result.courses.firstWhere((StoredCourse c) => c.name == '线性代数');
      expect(linear.weekday, 2, reason: '受上方星期一 rowspan 占用，应准确落在星期二而非星期一');

      final StoredCourse prob = result.courses.firstWhere((StoredCourse c) => c.name == '概率论');
      expect(prob.weekday, 4, reason: '应准确落在星期四');
    });

    test('双列表头（时段 rowspan + 节次）+ 课程 rowspan 全部精确对齐', () {
      const String html = '''
<html><body>
<table class="Nsb_r_list timetable">
  <tr>
    <th>时段</th><th>节次</th>
    <th>周一</th><th>周二</th><th>周三</th><th>周四</th><th>周五</th><th>周六</th><th>周日</th>
  </tr>
  <tr>
    <th rowspan="2">上午</th>
    <th>第1节</th>
    <td></td>
    <td rowspan="2">
      <div class="kbcontent">
        <font>计算机组成</font>
        <font title="周次(节次)">1-16[01-04节]</font>
      </div>
    </td>
    <td></td><td></td><td></td><td></td><td></td>
  </tr>
  <tr>
    <th>第3节</th>
    <td>
      <div class="kbcontent">
        <font>操作系统</font>
        <font title="周次(节次)">1-16[03-04节]</font>
      </div>
    </td>
    <!-- 周二被上方 rowspan 占用，接下来是周三 -->
    <td>
      <div class="kbcontent">
        <font>编译原理</font>
        <font title="周次(节次)">1-16[03-04节]</font>
      </div>
    </td>
    <td></td><td></td><td></td><td></td>
  </tr>
</table>
</body></html>
''';
      final TimetableParseResult result = parseTimetableHtml(html, term: '2026-2027-1');
      final Map<String, int> byName = <String, int>{
        for (final StoredCourse c in result.courses) c.name: c.weekday,
      };
      expect(byName, <String, int>{
        '计算机组成': 2,
        '操作系统': 1,
        '编译原理': 3,
      });
    });

    test('R1/R2/R4：排除 kbcontent1、按 ------ 拆多门课、跨行规范化去重', () {
      const String html = '''
<html><body>
<table id="timetable">
  <tr><th>节次</th><th>星期一</th><th>星期二</th><th>星期三</th><th>星期四</th><th>星期五</th><th>星期六</th><th>星期日</th></tr>
  <tr>
    <th>第1节</th>
    <td>
      <div class="kbcontent1"><font>简版重复课</font><font title="周次(节次)">1-16[01-02节]</font></div>
      <div class="kbcontent">
        <font>高等数学<b>A</b></font>
        <font title="教师|周次(节次)|教室">张老师|1-16[01-02节]|一教101</font>
        <br/>------<br/>
        <font>大学物理</font>
        <font title="周次(节次)">1-8单[01-02节]</font>
      </div>
    </td>
    <td></td><td></td><td></td><td></td><td></td><td></td>
  </tr>
  <tr>
    <th>第2节</th>
    <td>
      <div class="kbcontent">
        <font>高等数学A</font>
        <font title="教师">张老师</font>
        <font title="周次(节次)">1-16周[01-02节]</font>
        <font title="教室">一教101</font>
      </div>
    </td>
    <td></td><td></td><td></td><td></td><td></td><td></td>
  </tr>
</table>
</body></html>
''';
      final TimetableParseResult result = parseTimetableHtml(html, term: '2026-2027-1');
      expect(result.courses, hasLength(2), reason: '排除 kbcontent1 且 1-16 与 1-16周 应去重');
      expect(result.courses.map((StoredCourse c) => c.name), containsAll(<String>['高等数学A', '大学物理']));
    });

    test('R6 列数不匹配报错 & 整行 colspan 例外告警', () {
      const String badHtml = '''
<html><body>
<table id="timetable">
  <tr><th>节次</th><th>星期一</th><th>星期二</th><th>星期三</th><th>星期四</th><th>星期五</th><th>星期六</th><th>星期日</th></tr>
  <tr><th>第1节</th><td><div class="kbcontent"><font>课A</font><font title="周次(节次)">1-8[01-02节]</font></div></td><td></td></tr>
</table>
</body></html>
''';
      expect(
        () => parseTimetableHtml(badHtml),
        throwsA(isA<TimetableParseException>()
            .having((TimetableParseException e) => e.kind, 'kind', TimetableParseFailureKind.columnMismatch)),
      );

      const String holidayHtml = '''
<html><body>
<table id="timetable">
  <tr><th>节次</th><th>星期一</th><th>星期二</th><th>星期三</th><th>星期四</th><th>星期五</th><th>星期六</th><th>星期日</th></tr>
  <tr><th>第1节</th><td colspan="7">国庆放假</td></tr>
  <tr><th>第3节</th><td><div class="kbcontent"><font>高等数学</font><font title="周次(节次)">1-16[03-04节]</font></div></td><td></td><td></td><td></td><td></td><td></td><td></td></tr>
</table>
</body></html>
''';
      final TimetableParseResult ok = parseTimetableHtml(holidayHtml);
      expect(ok.courses, hasLength(1));
      expect(ok.warnings.any((String w) => w.contains('跨列')), isTrue);
    });

    test('正方纯 <br> 格式单元格解析', () {
      const String html = '''
<html><body>
<table id="timetable">
  <tr><th>节次</th><th>星期一</th><th>星期二</th><th>星期三</th><th>星期四</th><th>星期五</th><th>星期六</th><th>星期日</th></tr>
  <tr>
    <th>第1节</th>
    <td>土壤学<br/>周一第1,2节{第1-16周}<br/>李教授<br/>农学楼204</td>
    <td></td><td></td><td></td><td></td><td></td><td></td>
  </tr>
</table>
</body></html>
''';
      final TimetableParseResult result = parseTimetableHtml(html, term: '2026-2027-1');
      expect(result.courses, hasLength(1));
      expect(result.courses.single.name, '土壤学');
      expect(result.courses.single.startPeriod, 1);
      expect(result.courses.single.endPeriod, 2);
      expect(result.courses.single.weeks, '1-16周');
      expect(result.courses.single.teacher, '李教授');
      expect(result.courses.single.room, '农学楼204');
    });

    test('门户 JSON 周数据合并：相邻同周集合并、断档压缩、缺周上报、告警不泄露隐私', () {
      List<List<String>> emptyGrid() =>
          List<List<String>>.generate(7, (_) => List<String>.filled(10, ''));

      final List<Map<String, dynamic>> weeks = <Map<String, dynamic>>[];
      for (final int w in <int>[1, 2, 3, 5, 6]) {
        final List<List<String>> grid = emptyGrid();
        grid[0][0] = '高等数学I,东校区1教305,计科2301;,张老师';
        grid[0][1] = '高等数学I,东校区1教305,计科2301;,张老师';
        if (w <= 3) {
          grid[0][2] = '高等数学I,东校区1教305,计科2301;,张老师';
        }
        weeks.add(<String, dynamic>{
          'week': w,
          'data': <String, dynamic>{'resultsJsonArr': grid},
        });
      }
      // 第 7 周缺少 resultsJsonArr 触发告警
      weeks.add(<String, dynamic>{'week': 7, 'data': <String, dynamic>{}});

      final String payload = jsonEncode(<String, dynamic>{
        'term': '2026-2027-1',
        'weeks': weeks,
        'missing_weeks': <int>[4],
        'weekcount': 16,
      });

      final ScheduleMergeResult merged = parseTimetableJson(payload, term: '2026-2027-1');
      expect(merged.partial, isTrue);
      expect(merged.missingWeeks, <int>[4]);
      expect(merged.weekcount, 16);
      expect(merged.courses, hasLength(2), reason: '1-2 节(1-3,5-6周) 与 第 3 节(1-3周) 周集合不同不得误合并');

      final StoredCourse p12 = merged.courses.firstWhere((StoredCourse c) => c.startPeriod == 1);
      expect(p12.endPeriod, 2);
      expect(p12.weeks, '1-3,5-6');
      expect(p12.room, '东校区1教305');
      expect(p12.teacher, '张老师');

      final StoredCourse p3 = merged.courses.firstWhere((StoredCourse c) => c.startPeriod == 3);
      expect(p3.endPeriod, 3);
      expect(p3.weeks, '1-3');

      expect(merged.warnings.any((String w) => w.contains('第 7 周')), isTrue);
      for (final String w in merged.warnings) {
        expect(w, isNot(contains('高等数学')));
        expect(w, isNot(contains('张老师')));
      }
    });

    test('正方 kbList JSON 响应解析', () {
      final String jsonStr = jsonEncode(<String, dynamic>{
        'kbList': <Map<String, dynamic>>[
          <String, dynamic>{
            'kcmc': '植物生理学',
            'xqj': '3',
            'jcs': '5-6',
            'zcd': '1-8单,2-16双',
            'cdmc': '植保楼108',
            'xm': '王教授',
          },
        ],
      });
      final ScheduleMergeResult res = parseTimetableJson(jsonStr, term: '2026-2027-1');
      expect(res.courses, hasLength(1));
      expect(res.courses.single.name, '植物生理学');
      expect(res.courses.single.weekday, 3);
      expect(res.courses.single.startPeriod, 5);
      expect(res.courses.single.endPeriod, 6);
      expect(parseWeeks(res.courses.single.weeks), <int>[1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16]);
    });
  });

  group('ics_exporter：RFC 5545 规范、VTIMEZONE、UID 稳定性与 75-octet 折行', () {
    const StoredCourse sampleCourse = StoredCourse(
      id: 99,
      term: '2026-2027-1',
      name: '高等数学A, 线代; 进阶\\实验',
      weekday: 1,
      startPeriod: 1,
      endPeriod: 2,
      weeks: '1-8单,2-16双',
      room: '云南农业大学尚农楼东区综合教学实验楼第一阶梯教室101-A',
      teacher: '张老师\n李老师',
    );

    test('输出 VCALENDAR + VTIMEZONE(Asia/Shanghai) + 逐周 VEVENT，严格 CRLF 与 75 字节折行', () {
      final IcsBuildResult built = buildIcsCalendar(
        term: '2026-2027-1',
        termStartIso: '2026-09-07',
        courses: const <StoredCourse>[sampleCourse],
        nowUtc: DateTime.utc(2026, 9, 1, 8, 30, 0),
      );

      // 1-8单(1,3,5,7) + 2-16双(2,4,6,8,10,12,14,16) = 12 周
      expect(built.eventCount, 12);
      expect(built.content, startsWith('BEGIN:VCALENDAR\r\n'));
      expect(built.content, endsWith('END:VCALENDAR\r\n'));
      expect(built.content, contains('BEGIN:VTIMEZONE\r\n'));
      expect(built.content, contains('TZID:Asia/Shanghai\r\n'));
      expect(built.content, contains('X-WR-TIMEZONE:Asia/Shanghai\r\n'));

      // 严格 CRLF：去掉 \r\n 后绝不能有裸 \n 或裸 \r
      final String stripped = built.content.replaceAll('\r\n', '');
      expect(stripped.contains('\n'), isFalse, reason: '禁止出现裸 LF');
      expect(stripped.contains('\r'), isFalse, reason: '禁止出现裸 CR');

      // 每条物理行 UTF-8 字节数 <= 75，且绝不劈裂多字节中文字符
      final List<String> physicalLines = built.content.split('\r\n');
      for (final String line in physicalLines) {
        final List<int> bytes = utf8.encode(line);
        expect(bytes.length, lessThanOrEqualTo(75), reason: '行超 75 字节：$line');
        // 能无损解码回字符串（没有半个 UTF-8 字符）
        expect(utf8.decode(bytes), line);
      }

      // 展开折行后校验转义内容
      final String unfolded = _unfoldIcs(built.content);
      expect(unfolded, contains(r'高等数学A\, 线代\; 进阶\\实验'));
      expect(unfolded, contains(r'教师：张老师\n李老师'));
      expect(unfolded, contains('DTSTART;VALUE=DATE:20260907'));
      expect(unfolded, contains('DTEND;VALUE=DATE:20260908'));
    });

    test('UID 确定性：不依赖自增 id、插入顺序、DTSTAMP 或开学日修正', () {
      const StoredCourse c1 = StoredCourse(
        id: 1,
        term: '2026-2027-1',
        name: '高等数学A',
        weekday: 1,
        startPeriod: 1,
        endPeriod: 2,
        weeks: '1-4',
        room: '一教101',
      );
      const StoredCourse c1Reimported = StoredCourse(
        id: 999,
        term: '2026-2027-1',
        name: '高等数学A',
        weekday: 1,
        startPeriod: 1,
        endPeriod: 2,
        weeks: '1-4',
        room: '一教101',
      );
      final IcsBuildResult a = buildIcsCalendar(
        term: '2026-2027-1',
        termStartIso: '2026-09-07',
        courses: const <StoredCourse>[c1],
        nowUtc: DateTime.utc(2026, 9, 1, 0, 0, 0),
      );
      final IcsBuildResult b = buildIcsCalendar(
        term: '2026-2027-1',
        termStartIso: '2026-09-14',
        courses: const <StoredCourse>[c1Reimported],
        nowUtc: DateTime.utc(2026, 10, 1, 12, 0, 0),
      );
      final List<String> uidsA = _extractUids(a.content);
      final List<String> uidsB = _extractUids(b.content);
      expect(uidsA, hasLength(4));
      expect(uidsA.toSet().length, 4, reason: '每周 UID 必须互不相同');
      expect(uidsA, uidsB, reason: '重抓 id 变化或修改开学日后 UID 必须保持一致');
    });

    test('开学日缺失或非法日期（如 2026-02-31）抛 TERM_START_UNKNOWN 且不写文件', () async {
      final Directory temp = Directory.systemTemp.createTempSync('yunong_ics_');
      addTearDown(() {
        if (temp.existsSync()) {
          temp.deleteSync(recursive: true);
        }
      });

      for (final String badStart in <String>['', '   ', '2026-02-31', 'invalid']) {
        await expectLater(
          exportIcsToFile(
            term: '2026-2027-1',
            termStartIso: badStart,
            courses: const <StoredCourse>[sampleCourse],
            directory: '${temp.path}${Platform.pathSeparator}exports',
          ),
          throwsA(isA<TimetableException>()
              .having((TimetableException e) => e.code, 'code', 'TERM_START_UNKNOWN')
              .having((TimetableException e) => e.showRaw, 'showRaw', isFalse)),
        );
      }
      expect(
        Directory('${temp.path}${Platform.pathSeparator}exports').existsSync(),
        isFalse,
        reason: '开学日无效时绝不能创建目录或空文件',
      );
    });

    test('exportIcsToFile 正确写入中文文件名且同名自动递增 (2)', () async {
      final Directory temp = Directory.systemTemp.createTempSync('yunong_ics_ok_');
      addTearDown(() {
        if (temp.existsSync()) {
          temp.deleteSync(recursive: true);
        }
      });
      final String outDir = '${temp.path}${Platform.pathSeparator}exports';

      final IcsExportResult first = await exportIcsToFile(
        term: '2026-2027-1',
        termStartIso: '2026-09-07',
        courses: const <StoredCourse>[sampleCourse],
        directory: outDir,
      );
      final IcsExportResult second = await exportIcsToFile(
        term: '2026-2027-1',
        termStartIso: '2026-09-07',
        courses: const <StoredCourse>[sampleCourse],
        directory: outDir,
      );

      expect(first.events, 12);
      expect(first.path, endsWith('云农之窗-课表-2026-2027-1.ics'));
      expect(second.path, endsWith('云农之窗-课表-2026-2027-1 (2).ics'));
      expect(File(first.path).existsSync(), isTrue);
      expect(File(second.path).existsSync(), isTrue);
      // UTF-8 无 BOM
      final List<int> bytes = File(first.path).readAsBytesSync();
      expect(bytes.take(3).toList(), isNot(<int>[0xEF, 0xBB, 0xBF]));
    });
  });

  group('CampusAdapter & YnauCampusAdapter', () {
    test('隔离 YNAU 域名白名单、入口与解析器，禁止通配符源规则', () {
      const CampusAdapter adapter = YnauCampusAdapter();
      expect(adapter.id, 'ynau');
      expect(adapter.schoolName, '云南农业大学');
      expect(adapter.entries, isNotEmpty);

      expect(adapter.isAllowedUri(Uri.parse('https://one.ynau.edu.cn/#/index5')), isTrue);
      expect(adapter.isAllowedUri(Uri.parse('https://ssoo.ynau.edu.cn/lyuapServer/login')), isTrue);
      expect(adapter.isAllowedUri(Uri.parse('https://evil.com/phish')), isFalse);
      expect(adapter.isAllowedUri(Uri.parse('https://ynau.edu.cn.evil.com/')), isFalse);
      expect(adapter.isAllowedUri(Uri.parse('javascript:alert(1)')), isFalse);

      expect(adapter.allowedOriginRules, isNot(contains('*')));
      expect(adapter.allowedOriginRules, contains('https://*.ynau.edu.cn'));

      final String html = File('assets/fixtures/timetable_sample.html').readAsStringSync();
      expect(adapter.parseHtml(html, term: '2026-2027-1').courses, hasLength(3));
    });
  });
}
