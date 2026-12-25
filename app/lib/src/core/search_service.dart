// 联网搜索状态服务（v2 纯 Dart，ADR-19 决策 5：**诚实**是第一位的）。
//
// 四通道优先级由 [DartSearchBackend] 统一判定：
// `内置` / `我方代理` / `自带 Key` / **`未配置`**。
// 未配置时 UI 必须常驻提示"未配置联网搜索，模型无法获取实时信息"——禁止静默降级。

import 'app_paths.dart';
import 'search/dart_search_backend.dart';

/// 搜索来源。
enum SearchSource {
  builtIn('built_in', '内置'),
  proxy('proxy', '我方代理'),
  byok('byok', '自带 Key'),
  none('none', '未配置');

  const SearchSource(this.wire, this.label);

  final String wire;
  final String label;

  bool get available => this != SearchSource.none;

  static SearchSource fromWire(String? wire) => SearchSource.values.firstWhere(
        (SearchSource value) => value.wire == wire,
        orElse: () => SearchSource.none,
      );
}

/// 搜索状态（UI 直接渲染；`available:false` 时**必须**显示 `hint`）。
class SearchStatus {
  const SearchStatus({
    required this.source,
    required this.label,
    required this.available,
    this.hint = '',
  });

  /// 诚实兜底：未配置或后端不可用时一律显示"未配置"，绝不假装可用。
  const SearchStatus.unknown()
      : source = SearchSource.none,
        label = '未配置',
        available = false,
        hint = '未配置联网搜索，模型无法获取实时信息';

  factory SearchStatus.fromJson(Map<String, dynamic> data) {
    final SearchSource source = SearchSource.fromWire(data['source'] as String?);
    return SearchStatus(
      source: source,
      label: (data['label'] as String?) ?? source.label,
      available: data['available'] == true,
      hint: (data['hint'] as String?) ?? '',
    );
  }

  final SearchSource source;
  final String label;
  final bool available;
  final String hint;

  String get display => label;
}

/// 搜索状态后端（生产默认 [DartSearchBackend]，测试可注入 fake）。
abstract class SearchBackend {
  Map<String, dynamic> status({
    required String channel,
    required String protocol,
    required String dbPath,
  });
}

/// 搜索状态服务：UI 只依赖它。
class SearchService {
  SearchService({SearchBackend? backend, String? dbPath})
      : _backend = backend ?? DartSearchBackend.fixed(const SearchConfig()),
        _dbPath = (dbPath == null || dbPath.trim().isEmpty)
            ? AppPaths.databasePath
            : dbPath;

  final SearchBackend _backend;
  final String _dbPath;

  /// 查询当前通道/协议下的搜索来源。后端异常时返回 [SearchStatus.unknown]
  /// （显示"未配置"，而不是假装"内置/代理"可用）。
  Future<SearchStatus> status({
    required String channel,
    required String protocol,
  }) async {
    try {
      final Map<String, dynamic> json =
          _backend.status(channel: channel, protocol: protocol, dbPath: _dbPath);
      if (json['ok'] == false) {
        return const SearchStatus.unknown();
      }
      final Object? data = json['data'];
      if (data is! Map<String, dynamic>) {
        return const SearchStatus.unknown();
      }
      return SearchStatus.fromJson(data);
    } on Object {
      return const SearchStatus.unknown();
    }
  }
}
