// 可插拔高校校务适配器接口（v2 架构解耦）。
//
// 把学校特定的域名白名单、入口 URL、课表 HTML/JSON 解析规则与核心日历/UI 彻底分离，
// 后续接入其它高校只需实现一个新的 [CampusAdapter] 而不必改动 core 或 WebView 安全底座。

import '../../campus/campus_entries.dart';
import '../../campus/campus_guard.dart';
import '../../core/calendar/timetable_parser.dart';

/// 高校校务适配器抽象契约。
abstract class CampusAdapter {
  const CampusAdapter();

  /// 学校唯一短标识（如 `'ynau'`）。
  String get id;

  /// 学校展示名称（如 `'云南农业大学'`）。
  String get schoolName;

  /// 允许访问的校方域名白名单（含子域后缀）。
  Set<String> get allowedHostSuffixes;

  /// 校务入口清单（教务门户、成绩、课表等）。
  List<CampusEntry> get entries;

  /// 供 `UserScript.allowedOriginRules` 使用的受限源集合（不含 `*`）。
  Set<String> get allowedOriginRules =>
      campusAllowedOriginRules(baseDomains: allowedHostSuffixes);

  /// 校验主机名是否属于本校允许域名。
  bool isAllowedHost(String host) =>
      matchesAllowedHost(host, allowedHostSuffixes);

  /// 校验 URI 是否属于本校允许的 `http`/`https` 导航目标。
  bool isAllowedUri(Uri uri) =>
      isAllowedCampusUri(uri, allowedHosts: allowedHostSuffixes);

  /// 解析本校课表页 HTML。
  TimetableParseResult parseHtml(String html, {String term = ''});

  /// 解析本校课表 JSON 接口载荷。
  ScheduleMergeResult parseJson(String jsonStr, {String term = ''});
}
