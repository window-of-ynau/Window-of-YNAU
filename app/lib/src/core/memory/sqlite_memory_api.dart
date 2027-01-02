// 纯 Dart SQLite 本地记忆与本地全文检索后端（v2，基于 PersonalDatabase + FTS5）。
//
// 无缝替换 v0.9 的 `FfiMemoryApi` 与 `FfiLocalSearchBackend`：
// - [SqliteMemoryApi] 实现 [MemoryApi]，读写 `personal.db` 的 `memory_items` 并同步 `personal_fts`；
// - [SqliteLocalSearchBackend] 实现 [LocalSearchBackend]，检索记忆与课表，支持 CJK 子串/缩写回退，
//   并严格执行 512 字符上限（抛 [SearchQueryTooLong]）。

import 'package:sqlite3/sqlite3.dart';

import '../db/personal_database.dart';
import '../local_search_service.dart';
import '../memory_service.dart';

/// 基于 `personal.db` 的纯 Dart 记忆后端。
class SqliteMemoryApi implements MemoryApi {
  SqliteMemoryApi({PersonalDatabase? database}) : _injectedDb = database;

  static const Set<String> _validKinds = <String>{'note', 'summary', 'fact'};
  static const int maxTitleLength = 256;
  static const int maxContentLength = 16384;

  final PersonalDatabase? _injectedDb;

  PersonalDatabase _resolveDb(String dbPath) {
    final PersonalDatabase? injected = _injectedDb;
    if (injected != null) {
      return injected;
    }
    if (dbPath.trim().isEmpty) {
      throw const MemoryException(
        code: 'BAD_INPUT',
        message: 'dbPath must not be empty',
      );
    }
    try {
      return PersonalDatabasePool.open(dbPath);
    } on Object catch (err) {
      throw MemoryException(code: 'STORAGE', message: 'failed to open database: $err');
    }
  }

  @override
  List<Map<String, dynamic>> list({
    String kind = '',
    int limit = 200,
    required String dbPath,
  }) {
    final String normalizedKind = kind.trim();
    if (normalizedKind.isNotEmpty && !_validKinds.contains(normalizedKind)) {
      throw MemoryException(
        code: 'BAD_INPUT',
        message: 'invalid memory kind: $normalizedKind',
      );
    }
    if (limit <= 0) {
      return const <Map<String, dynamic>>[];
    }
    final int boundedLimit = limit.clamp(1, 1000);
    final PersonalDatabase db = _resolveDb(dbPath);
    try {
      final List<MemoryItemRecord> items = db.listMemoryItems(
        kind: normalizedKind.isEmpty ? null : normalizedKind,
        limit: boundedLimit,
      );
      return items
          .map((MemoryItemRecord item) => item.toMemoryEntryJson())
          .toList(growable: false);
    } on SqliteException catch (err) {
      throw MemoryException(code: 'STORAGE', message: err.message);
    }
  }

  @override
  Map<String, dynamic> upsert({
    required String kind,
    required String title,
    required String content,
    required String source,
    required String idOrEmpty,
    required String dbPath,
  }) {
    final String normalizedKind = kind.trim();
    if (!_validKinds.contains(normalizedKind)) {
      throw MemoryException(
        code: 'BAD_INPUT',
        message: 'invalid memory kind: $normalizedKind',
      );
    }
    final String trimmedContent = content.trim();
    if (trimmedContent.isEmpty) {
      throw const MemoryException(
        code: 'BAD_INPUT',
        message: 'content must not be empty',
      );
    }
    if (title.length > maxTitleLength) {
      throw const MemoryException(
        code: 'BAD_INPUT',
        message: 'title exceeds max length',
      );
    }
    if (content.length > maxContentLength) {
      throw const MemoryException(
        code: 'BAD_INPUT',
        message: 'content exceeds max length',
      );
    }

    final PersonalDatabase db = _resolveDb(dbPath);
    final String trimmedId = idOrEmpty.trim();

    try {
      if (trimmedId.isEmpty) {
        final int newId = db.insertMemoryItem(
          kind: normalizedKind,
          title: title.trim(),
          content: trimmedContent,
          source: source.trim().isEmpty ? 'user' : source.trim(),
        );
        return <String, dynamic>{'id': newId, 'evicted': 0};
      }

      final int? existingId = int.tryParse(trimmedId);
      if (existingId == null || existingId <= 0) {
        throw MemoryException(
          code: 'BAD_INPUT',
          message: 'invalid memory id: $trimmedId',
        );
      }
      final bool updated = db.updateMemoryItem(
        id: existingId,
        kind: normalizedKind,
        title: title.trim(),
        content: trimmedContent,
      );
      if (!updated) {
        throw MemoryException(
          code: 'BAD_INPUT',
          message: 'memory id not found: $existingId',
        );
      }
      return <String, dynamic>{'id': existingId, 'evicted': 0};
    } on SqliteException catch (err) {
      throw MemoryException(code: 'STORAGE', message: err.message);
    }
  }

  @override
  Map<String, dynamic> delete({
    required String id,
    required String dbPath,
  }) {
    final int? parsedId = int.tryParse(id.trim());
    if (parsedId == null || parsedId <= 0) {
      throw MemoryException(
        code: 'BAD_INPUT',
        message: 'invalid memory id: $id',
      );
    }
    final PersonalDatabase db = _resolveDb(dbPath);
    try {
      final bool deleted = db.deleteMemoryItem(parsedId);
      return <String, dynamic>{'deleted': deleted};
    } on SqliteException catch (err) {
      throw MemoryException(code: 'STORAGE', message: err.message);
    }
  }
}

/// 基于 `personal.db`（FTS5 + CJK 回退）的纯 Dart 本地搜索后端。
class SqliteLocalSearchBackend implements LocalSearchBackend {
  SqliteLocalSearchBackend({
    PersonalDatabase? database,
    this.sourceTypes = defaultSourceTypes,
  }) : _injectedDb = database;

  static const int maxQueryRunes = 512;
  static const Set<String> defaultSourceTypes = <String>{'memory', 'course'};

  final PersonalDatabase? _injectedDb;
  final Set<String> sourceTypes;

  PersonalDatabase _resolveDb(String dbPath) {
    final PersonalDatabase? injected = _injectedDb;
    if (injected != null) {
      return injected;
    }
    if (dbPath.trim().isEmpty) {
      throw const LocalSearchUnavailable('未配置本地数据库路径');
    }
    try {
      return PersonalDatabasePool.open(dbPath);
    } on Object catch (err) {
      throw LocalSearchUnavailable('打开本地数据库失败：$err');
    }
  }

  @override
  List<Map<String, dynamic>> search({
    required String query,
    required int limit,
    required String dbPath,
  }) {
    final String trimmed = query.trim();
    if (trimmed.isEmpty) {
      return const <Map<String, dynamic>>[];
    }
    if (trimmed.runes.length > maxQueryRunes) {
      throw const SearchQueryTooLong();
    }
    final int boundedLimit = limit <= 0 ? 8 : limit.clamp(1, 200);
    final PersonalDatabase db = _resolveDb(dbPath);
    try {
      final List<PersonalSearchHit> hits = db.searchPersonalFts(
        trimmed,
        limit: boundedLimit,
        sourceTypes: sourceTypes,
      );
      return hits
          .map((PersonalSearchHit hit) => hit.toLocalSearchJson())
          .toList(growable: false);
    } on SqliteException catch (err) {
      throw LocalSearchUnavailable('本地检索执行失败：${err.message}');
    }
  }
}
