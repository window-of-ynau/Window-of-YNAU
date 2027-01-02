// 云南农业大学（YNAU）校务适配器实现。
//
// 隔离所有 YNAU 特定域名、入口 URL 与课表解析策略。

import '../../campus/campus_entries.dart';
import '../../campus/campus_guard.dart';
import '../../core/calendar/timetable_parser.dart';
import '../campus/campus_adapter.dart';

/// 云南农业大学校务适配器。
class YnauCampusAdapter extends CampusAdapter {
  const YnauCampusAdapter();

  static const Set<String> _ynauBaseDomains = <String>{
    'ynau.edu.cn',
    'ynu.edu.cn',
  };

  @override
  String get id => 'ynau';

  @override
  String get schoolName => '云南农业大学';

  @override
  Set<String> get allowedHostSuffixes => kCampusHosts;

  @override
  List<CampusEntry> get entries => CampusEntry.values;

  @override
  Set<String> get allowedOriginRules =>
      campusAllowedOriginRules(baseDomains: _ynauBaseDomains);

  @override
  TimetableParseResult parseHtml(String html, {String term = ''}) =>
      parseTimetableHtml(html, term: term);

  @override
  ScheduleMergeResult parseJson(String jsonStr, {String term = ''}) =>
      parseTimetableJson(jsonStr, term: term);
}
