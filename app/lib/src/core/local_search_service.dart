// 本地搜索入口（v2 纯 Dart）：**本地资料**检索，与联网搜索是两回事（界面必须分清）。
//
// 引擎：纯 Dart `PersonalDatabase` + FTS5 + CJK 回退（[SqliteLocalSearchBackend]）。
// 数据局部性：本地搜索只读端侧统一 `personal.db`，结果**不来自网络**（ADR-19 原则 1）。

import 'app_paths.dart';
import 'memory/sqlite_memory_api.dart';

/// 一条本地检索结果。
class LocalSearchHit {
  const LocalSearchHit({
    required this.title,
    required this.snippet,
    this.score = 0,
    this.id = 0,
  });

  factory LocalSearchHit.fromJson(Map<String, dynamic> json) => LocalSearchHit(
        title: (json['title'] as String?) ?? '',
        snippet:
            (json['snippet'] as String?) ?? (json['content'] as String?) ?? '',
        score: (json['score'] as num?)?.toDouble() ?? 0,
        id: (json['id'] as num?)?.toInt() ?? 0,
      );

  final String title;
  final String snippet;
  final double score;
  final int id;

  String get displayTitle => title.trim().isEmpty ? '（无标题）' : title;

  /// 插入输入框的引用文本（带上来源标题，便于模型区分"这是资料"）。
  String get citation => '【本地资料·$displayTitle】$snippet';
}

/// 本地搜索后端（生产默认 [SqliteLocalSearchBackend]，测试可注入 fake）。
abstract class LocalSearchBackend {
  /// 返回命中列表；`query` 为空时返回空列表。
  List<Map<String, dynamic>> search({
    required String query,
    required int limit,
    required String dbPath,
  });
}

/// 查询过长（上限 512 字符）：显式报错，不静默返回空。
class SearchQueryTooLong implements Exception {
  const SearchQueryTooLong();

  String get userHint => '查询过长（最多 512 字符），请精简后再搜';
}

/// 本地搜索还没就绪（数据库不可用或配置缺失）。
class LocalSearchUnavailable implements Exception {
  const LocalSearchUnavailable(this.reason);

  final String reason;

  String get userHint => '本地搜索还没就绪：$reason';

  @override
  String toString() => 'LocalSearchUnavailable($reason)';
}

/// 本地搜索服务：UI 只依赖它。
class LocalSearchService {
  LocalSearchService({LocalSearchBackend? backend, String? dbPath})
      : _backend = backend ?? SqliteLocalSearchBackend(),
        _dbPath = (dbPath == null || dbPath.trim().isEmpty)
            ? AppPaths.databasePath
            : dbPath;

  final LocalSearchBackend _backend;
  final String _dbPath;

  /// 检索；未就绪时抛 [LocalSearchUnavailable]（UI 显示"还没就绪"，不谎称无命中）。
  Future<List<LocalSearchHit>> search(String query, {int limit = 8}) async {
    final String trimmed = query.trim();
    if (trimmed.isEmpty) {
      return const <LocalSearchHit>[];
    }
    if (trimmed.runes.length > 512) {
      throw const SearchQueryTooLong();
    }
    final List<Map<String, dynamic>> hits =
        _backend.search(query: trimmed, limit: limit, dbPath: _dbPath);
    return hits.map(LocalSearchHit.fromJson).toList();
  }
}
