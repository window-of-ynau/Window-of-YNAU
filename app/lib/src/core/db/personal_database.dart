// 统一端侧个人库 `personal.db`（SQLite + FTS5，WAL + busy_timeout=5000）。
//
// 将 v0.9 脑裂的 `yunong.db` 与 `timetable.db` 合并为单一 `personal.db`，
// 通过版本化幂等迁移在打开时一次性初始化 §3.1 全部表结构，并提供：
// - 会话 / Turn / TurnEvents（单调 seq）/ Messages CRUD
// - 三层记忆（L1 events / L2 items / L3 profiles / DCP memory_blobs）+ FTS5 同步
// - 课表（terms / courses：事务替换、严格 YYYY-MM-DD 校验、按 week/weekday 过滤）
// - 日程（calendar_events）与 Wave 2/3 文献/写作/知识包注册表
// - CJK 友好的 FTS5 + 分词/子序列回退检索
// - 进程级连接池 [PersonalDatabasePool]，消除多服务锁冲突与脑裂

import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../timetable_service.dart';

/// 严格校验 `YYYY-MM-DD` 日期字符串（校验真实日历，拒绝 2026-02-30 / 2025-02-29 等）。
bool isValidIsoDate(String value) {
  final RegExpMatch? match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(value);
  if (match == null) {
    return false;
  }
  final int year = int.parse(match.group(1)!);
  final int month = int.parse(match.group(2)!);
  final int day = int.parse(match.group(3)!);
  if (month < 1 || month > 12 || day < 1 || day > 31) {
    return false;
  }
  final DateTime parsed = DateTime.utc(year, month, day);
  return parsed.year == year && parsed.month == month && parsed.day == day;
}

String _isoNow(DateTime? now) => (now ?? DateTime.now()).toUtc().toIso8601String();

int _parseIsoToEpochSeconds(String iso) {
  final DateTime? parsed = DateTime.tryParse(iso);
  if (parsed != null) {
    return parsed.millisecondsSinceEpoch ~/ 1000;
  }
  return int.tryParse(iso) ?? 0;
}

/// 会话记录。
class SessionRecord {
  const SessionRecord({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final String createdAt;
  final String updatedAt;
}

/// Turn 状态记录。
class TurnRecord {
  const TurnRecord({
    required this.id,
    required this.sessionId,
    required this.userText,
    required this.status,
    required this.model,
    required this.protocol,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String sessionId;
  final String userText;
  final String status;
  final String model;
  final String protocol;
  final String createdAt;
  final String updatedAt;
}

/// Turn 单调事件记录。
class TurnEventRecord {
  const TurnEventRecord({
    required this.turnId,
    required this.seq,
    required this.kind,
    required this.payloadJson,
    required this.createdAt,
  });

  final String turnId;
  final int seq;
  final String kind;
  final String payloadJson;
  final String createdAt;

  Map<String, dynamic> get payload {
    final Object? decoded = jsonDecode(payloadJson);
    return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
  }
}

/// 聊天消息记录。
class MessageRecord {
  const MessageRecord({
    required this.id,
    required this.sessionId,
    required this.turnId,
    required this.role,
    required this.content,
    required this.createdAt,
  });

  final int id;
  final String sessionId;
  final String? turnId;
  final String role;
  final String content;
  final String createdAt;
}

/// L2 记忆条目记录。
class MemoryItemRecord {
  const MemoryItemRecord({
    required this.id,
    required this.kind,
    required this.title,
    required this.content,
    required this.tags,
    required this.source,
    required this.confidence,
    this.expiresAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final String kind;
  final String title;
  final String content;
  final String tags;
  final String source;
  final double confidence;
  final int? expiresAt;
  final String createdAt;
  final String updatedAt;

  int get updatedAtEpochSeconds => _parseIsoToEpochSeconds(updatedAt);

  Map<String, dynamic> toMemoryEntryJson() => <String, dynamic>{
        'id': id,
        'kind': kind,
        'title': title,
        'content': content,
        'source': source,
        'tags': tags,
        'confidence': confidence,
        'updated_at': updatedAtEpochSeconds,
        'expires_at': expiresAt,
      };
}

/// 学期记录（含课程数与开学日）。
class TermRecord {
  const TermRecord({
    required this.term,
    required this.startDate,
    required this.courseCount,
    required this.updatedAt,
  });

  final String term;
  final String startDate;
  final int courseCount;
  final String updatedAt;

  bool get hasStartDate => startDate.isNotEmpty;

  TermSummary toTermSummary() => TermSummary(term: term, startsOn: startDate);
}

/// 写入课程时的输入草稿。
class CourseDraft {
  const CourseDraft({
    required this.name,
    required this.weekday,
    required this.startSection,
    required this.endSection,
    required this.weeks,
    this.teacher = '',
    this.room = '',
    this.rawWeeks = '',
    this.note = '',
  });

  final String name;
  final int weekday;
  final int startSection;
  final int endSection;
  final List<int> weeks;
  final String teacher;
  final String room;
  final String rawWeeks;
  final String note;
}

/// 已入库课程记录。
class CourseRecord {
  const CourseRecord({
    required this.id,
    required this.term,
    required this.name,
    required this.teacher,
    required this.room,
    required this.weekday,
    required this.startSection,
    required this.endSection,
    required this.weeks,
    required this.rawWeeks,
    required this.note,
  });

  final int id;
  final String term;
  final String name;
  final String teacher;
  final String room;
  final int weekday;
  final int startSection;
  final int endSection;
  final List<int> weeks;
  final String rawWeeks;
  final String note;

  /// 与旧 UI [StoredCourse] 无缝桥接。
  StoredCourse toStoredCourse() => StoredCourse(
        id: id,
        term: term,
        name: name,
        weekday: weekday,
        startPeriod: startSection,
        endPeriod: endSection,
        weeks: rawWeeks.isNotEmpty ? rawWeeks : formatWeeksCompact(weeks),
        room: room.isEmpty ? null : room,
        teacher: teacher.isEmpty ? null : teacher,
      );

  static String formatWeeksCompact(List<int> weeks) {
    if (weeks.isEmpty) {
      return '';
    }
    final List<int> sorted = weeks.toSet().toList()..sort();
    final List<String> parts = <String>[];
    int start = sorted.first;
    int prev = sorted.first;
    for (int i = 1; i < sorted.length; i++) {
      final int current = sorted[i];
      if (current == prev + 1) {
        prev = current;
      } else {
        parts.add(start == prev ? '$start' : '$start-$prev');
        start = current;
        prev = current;
      }
    }
    parts.add(start == prev ? '$start' : '$start-$prev');
    return '${parts.join(',')}周';
  }
}

/// 日历事件记录。
class CalendarEventRecord {
  const CalendarEventRecord({
    required this.id,
    required this.title,
    required this.startAt,
    required this.endAt,
    this.location = '',
    this.note = '',
    required this.uid,
    this.updatedAt = '',
  });

  final String id;
  final String title;
  final String startAt;
  final String endAt;
  final String location;
  final String note;
  final String uid;
  final String updatedAt;
}

/// FTS5 + CJK 回退检索命中项。
class PersonalSearchHit {
  const PersonalSearchHit({
    required this.sourceType,
    required this.sourceId,
    required this.title,
    required this.snippet,
    required this.score,
  });

  final String sourceType;
  final String sourceId;
  final String title;
  final String snippet;
  final double score;

  int get numericId => int.tryParse(sourceId) ?? 0;

  Map<String, dynamic> toLocalSearchJson() => <String, dynamic>{
        'id': numericId,
        'source_type': sourceType,
        'source_id': sourceId,
        'title': title,
        'snippet': snippet,
        'score': score,
      };
}

class _Migration {
  const _Migration({
    required this.version,
    required this.name,
    required this.up,
  });

  final int version;
  final String name;
  final void Function(Database db) up;
}

/// 统一端侧数据库 `personal.db`。
class PersonalDatabase {
  PersonalDatabase._({
    required Database db,
    required this.path,
    required this.isInMemory,
    void Function()? onClose,
  })  : _db = db,
        _onClose = onClose {
    _configurePragmas();
    _runMigrations();
  }

  /// 打开文件型数据库（自动创建父目录、启用 WAL + busy_timeout=5000 + foreign_keys=ON 并执行迁移）。
  factory PersonalDatabase.open(
    String path, {
    void Function()? onClose,
  }) {
    final String trimmed = path.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(path, 'path', 'database path must not be empty');
    }
    if (trimmed == ':memory:') {
      return PersonalDatabase.openInMemory(onClose: onClose);
    }
    final Directory parent = File(trimmed).parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }
    final Database db = sqlite3.open(trimmed);
    return PersonalDatabase._(
      db: db,
      path: trimmed,
      isInMemory: false,
      onClose: onClose,
    );
  }

  /// 打开内存数据库（测试与临时工作区用）。
  factory PersonalDatabase.openInMemory({void Function()? onClose}) {
    final Database db = sqlite3.openInMemory();
    return PersonalDatabase._(
      db: db,
      path: ':memory:',
      isInMemory: true,
      onClose: onClose,
    );
  }

  static const int currentSchemaVersion = 1;

  static const List<_Migration> _migrations = <_Migration>[
    _Migration(
      version: 1,
      name: '0001_v2_personal_db_initial',
      up: _migrateV1,
    ),
  ];

  final Database _db;

  /// Exposes the underlying SQLite handle for domain repositories sharing `personal.db`.
  Database get rawDatabase {
    _ensureOpen();
    return _db;
  }
  final String path;
  final bool isInMemory;
  final void Function()? _onClose;
  bool _closed = false;

  bool get isClosed => _closed;

  /// 受控暴露底层 [Database]，供同层扩展仓库使用。
  Database get raw {
    _ensureOpen();
    return _db;
  }

  void _ensureOpen() {
    if (_closed) {
      throw StateError('PersonalDatabase($path) is already closed');
    }
  }

  void _configurePragmas() {
    if (!isInMemory) {
      _db.execute('PRAGMA journal_mode=WAL;');
    }
    _db.execute('PRAGMA synchronous=NORMAL;');
    _db.execute('PRAGMA busy_timeout=5000;');
    _db.execute('PRAGMA foreign_keys=ON;');
  }

  /// 查询当前连接生效的 PRAGMA 状态（便于诊断与单测校验）。
  Map<String, Object?> inspectPragmas() {
    _ensureOpen();
    Object? singlePragma(String name) {
      final ResultSet rs = _db.select('PRAGMA $name;');
      return rs.isEmpty ? null : rs.first.values.first;
    }

    return <String, Object?>{
      'journal_mode': singlePragma('journal_mode'),
      'synchronous': singlePragma('synchronous'),
      'busy_timeout': singlePragma('busy_timeout'),
      'foreign_keys': singlePragma('foreign_keys'),
    };
  }

  void _runMigrations() {
    _db.execute('''
CREATE TABLE IF NOT EXISTS schema_migrations (
  version INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  applied_at TEXT NOT NULL
);
''');

    final Set<int> applied = _db
        .select('SELECT version FROM schema_migrations;')
        .map((Row row) => row['version'] as int)
        .toSet();

    for (final _Migration migration in _migrations) {
      if (applied.contains(migration.version)) {
        continue;
      }
      transaction<void>(() {
        migration.up(_db);
        _db.execute(
          'INSERT INTO schema_migrations (version, name, applied_at) VALUES (?, ?, ?);',
          <Object?>[migration.version, migration.name, _isoNow(null)],
        );
      });
    }
  }

  static void _migrateV1(Database db) {
    // 会话与 Turn 状态机
    db.execute('''
CREATE TABLE IF NOT EXISTS sessions (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS turns (
  id TEXT PRIMARY KEY,
  session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  user_text TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'running',
  model TEXT NOT NULL DEFAULT '',
  protocol TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS turn_events (
  turn_id TEXT NOT NULL REFERENCES turns(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL,
  kind TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY (turn_id, seq)
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  turn_id TEXT REFERENCES turns(id) ON DELETE SET NULL,
  role TEXT NOT NULL,
  content TEXT NOT NULL,
  created_at TEXT NOT NULL
);
''');

    // 三层记忆 + DCP 剪枝原文 Blob
    db.execute('''
CREATE TABLE IF NOT EXISTS memory_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  kind TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  created_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS memory_items (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  kind TEXT NOT NULL,
  title TEXT NOT NULL DEFAULT '',
  content TEXT NOT NULL,
  tags TEXT NOT NULL DEFAULT '',
  source TEXT NOT NULL DEFAULT 'user',
  confidence REAL NOT NULL DEFAULT 1.0,
  expires_at INTEGER,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS memory_profiles (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS memory_blobs (
  id TEXT PRIMARY KEY,
  turn_id TEXT,
  content TEXT NOT NULL,
  created_at TEXT NOT NULL
);
''');

    // 本地 FTS5 统一全文索引
    db.execute('''
CREATE VIRTUAL TABLE IF NOT EXISTS personal_fts USING fts5(
  source_type UNINDEXED,
  source_id UNINDEXED,
  title,
  content,
  tokenize='unicode61'
);
''');

    // 校务与日程
    db.execute('''
CREATE TABLE IF NOT EXISTS terms (
  term TEXT PRIMARY KEY,
  start_date TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS courses (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  term TEXT NOT NULL,
  name TEXT NOT NULL,
  teacher TEXT NOT NULL DEFAULT '',
  room TEXT NOT NULL DEFAULT '',
  weekday INTEGER NOT NULL,
  start_section INTEGER NOT NULL,
  end_section INTEGER NOT NULL,
  weeks_json TEXT NOT NULL,
  raw_weeks TEXT NOT NULL DEFAULT '',
  note TEXT NOT NULL DEFAULT '',
  UNIQUE(term, name, weekday, start_section, end_section, weeks_json, room)
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS calendar_events (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  start_at TEXT NOT NULL,
  end_at TEXT NOT NULL,
  location TEXT NOT NULL DEFAULT '',
  note TEXT NOT NULL DEFAULT '',
  uid TEXT NOT NULL UNIQUE,
  updated_at TEXT NOT NULL
);
''');

    // Wave 2 / Wave 3 文献、写作与知识包注册表
    db.execute('''
CREATE TABLE IF NOT EXISTS papers (
  id TEXT PRIMARY KEY,
  doi TEXT NOT NULL DEFAULT '',
  arxiv_id TEXT NOT NULL DEFAULT '',
  title TEXT NOT NULL,
  authors_json TEXT NOT NULL DEFAULT '[]',
  year INTEGER,
  venue TEXT NOT NULL DEFAULT '',
  abstract TEXT NOT NULL DEFAULT '',
  url TEXT NOT NULL DEFAULT '',
  local_path TEXT NOT NULL DEFAULT '',
  tags TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS paper_notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
  section TEXT NOT NULL DEFAULT '',
  content TEXT NOT NULL,
  page_ref TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS writing_projects (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  citation_style TEXT NOT NULL DEFAULT 'gb-t-7714',
  outline_md TEXT NOT NULL DEFAULT '',
  draft_md TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS writing_citations (
  project_id TEXT NOT NULL REFERENCES writing_projects(id) ON DELETE CASCADE,
  paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
  cite_key TEXT NOT NULL,
  note TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  PRIMARY KEY (project_id, paper_id)
);
''');

    db.execute('''
CREATE TABLE IF NOT EXISTS installed_kb_packs (
  pack_id TEXT PRIMARY KEY,
  version TEXT NOT NULL,
  title TEXT NOT NULL DEFAULT '',
  file_path TEXT NOT NULL,
  signature TEXT NOT NULL DEFAULT '',
  last_synced_at TEXT NOT NULL
);
''');

    // 常用查询索引
    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_turns_session ON turns(session_id, created_at);',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_messages_session ON messages(session_id, id);',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_memory_items_kind_updated ON memory_items(kind, updated_at DESC);',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_courses_term_weekday ON courses(term, weekday, start_section);',
    );
    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_calendar_events_start ON calendar_events(start_at);',
    );
  }

  /// 当前已应用的最高迁移版本号。
  int get schemaVersion {
    _ensureOpen();
    final ResultSet rs =
        _db.select('SELECT COALESCE(MAX(version), 0) AS ver FROM schema_migrations;');
    return (rs.first['ver'] as int?) ?? 0;
  }

  /// 列出已存在的所有用户表与虚拟表名称。
  Set<String> listTableNames() {
    _ensureOpen();
    final ResultSet rs = _db.select(
      "SELECT name FROM sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%';",
    );
    return rs.map((Row row) => row['name'] as String).toSet();
  }

  int _txDepth = 0;

  /// 可嵌套事务辅助（最外层使用 `BEGIN IMMEDIATE`，内层使用 `SAVEPOINT`）。
  T transaction<T>(T Function() action) {
    _ensureOpen();
    final bool outer = _txDepth == 0;
    final String savepoint = 'sp_$_txDepth';
    _txDepth += 1;
    if (outer) {
      _db.execute('BEGIN IMMEDIATE;');
    } else {
      _db.execute('SAVEPOINT $savepoint;');
    }
    try {
      final T result = action();
      if (outer) {
        _db.execute('COMMIT;');
      } else {
        _db.execute('RELEASE SAVEPOINT $savepoint;');
      }
      return result;
    } catch (_) {
      if (outer) {
        _db.execute('ROLLBACK;');
      } else {
        _db.execute('ROLLBACK TO SAVEPOINT $savepoint;');
        _db.execute('RELEASE SAVEPOINT $savepoint;');
      }
      rethrow;
    } finally {
      _txDepth -= 1;
    }
  }

  // ---------------------------------------------------------------------------
  // Sessions / Turns / TurnEvents / Messages
  // ---------------------------------------------------------------------------

  SessionRecord upsertSession({
    required String id,
    String title = '',
    DateTime? now,
  }) {
    _ensureOpen();
    if (id.trim().isEmpty) {
      throw ArgumentError.value(id, 'id', 'session id must not be empty');
    }
    final String ts = _isoNow(now);
    _db.execute(
      '''
INSERT INTO sessions (id, title, created_at, updated_at)
VALUES (?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  title = excluded.title,
  updated_at = excluded.updated_at;
''',
      <Object?>[id, title, ts, ts],
    );
    return getSession(id)!;
  }

  SessionRecord? getSession(String id) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      'SELECT id, title, created_at, updated_at FROM sessions WHERE id = ?;',
      <Object?>[id],
    );
    if (rs.isEmpty) {
      return null;
    }
    return _rowToSession(rs.first);
  }

  List<SessionRecord> listSessions({int limit = 100}) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      'SELECT id, title, created_at, updated_at FROM sessions ORDER BY updated_at DESC, id DESC LIMIT ?;',
      <Object?>[limit],
    );
    return rs.map(_rowToSession).toList(growable: false);
  }

  bool deleteSession(String id) {
    _ensureOpen();
    _db.execute('DELETE FROM sessions WHERE id = ?;', <Object?>[id]);
    return _db.updatedRows > 0;
  }

  SessionRecord _rowToSession(Row row) => SessionRecord(
        id: row['id'] as String,
        title: (row['title'] as String?) ?? '',
        createdAt: row['created_at'] as String,
        updatedAt: row['updated_at'] as String,
      );

  TurnRecord createTurn({
    required String id,
    required String sessionId,
    required String userText,
    String status = 'running',
    String model = '',
    String protocol = '',
    DateTime? now,
  }) {
    _ensureOpen();
    final String ts = _isoNow(now);
    _db.execute(
      '''
INSERT INTO turns (id, session_id, user_text, status, model, protocol, created_at, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?);
''',
      <Object?>[id, sessionId, userText, status, model, protocol, ts, ts],
    );
    _db.execute(
      'UPDATE sessions SET updated_at = ? WHERE id = ?;',
      <Object?>[ts, sessionId],
    );
    return TurnRecord(
      id: id,
      sessionId: sessionId,
      userText: userText,
      status: status,
      model: model,
      protocol: protocol,
      createdAt: ts,
      updatedAt: ts,
    );
  }

  bool updateTurnStatus({
    required String turnId,
    required String status,
    DateTime? now,
  }) {
    _ensureOpen();
    final String ts = _isoNow(now);
    _db.execute(
      'UPDATE turns SET status = ?, updated_at = ? WHERE id = ?;',
      <Object?>[status, ts, turnId],
    );
    return _db.updatedRows > 0;
  }

  List<TurnRecord> listTurns(String sessionId) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      '''
SELECT id, session_id, user_text, status, model, protocol, created_at, updated_at
FROM turns
WHERE session_id = ?
ORDER BY created_at ASC, id ASC;
''',
      <Object?>[sessionId],
    );
    return rs
        .map(
          (Row row) => TurnRecord(
            id: row['id'] as String,
            sessionId: row['session_id'] as String,
            userText: row['user_text'] as String,
            status: row['status'] as String,
            model: (row['model'] as String?) ?? '',
            protocol: (row['protocol'] as String?) ?? '',
            createdAt: row['created_at'] as String,
            updatedAt: row['updated_at'] as String,
          ),
        )
        .toList(growable: false);
  }

  /// 追加一条单调递增 `seq` 的 Turn 事件（事务保护，保证同一 Turn 内严格单调）。
  TurnEventRecord appendTurnEvent({
    required String turnId,
    required String kind,
    required Map<String, dynamic> payload,
    DateTime? now,
  }) {
    _ensureOpen();
    final String ts = _isoNow(now);
    final String encoded = jsonEncode(payload);
    return transaction<TurnEventRecord>(() {
      final ResultSet seqRs = _db.select(
        'SELECT COALESCE(MAX(seq), 0) + 1 AS next_seq FROM turn_events WHERE turn_id = ?;',
        <Object?>[turnId],
      );
      final int seq = seqRs.first['next_seq'] as int;
      _db.execute(
        '''
INSERT INTO turn_events (turn_id, seq, kind, payload_json, created_at)
VALUES (?, ?, ?, ?, ?);
''',
        <Object?>[turnId, seq, kind, encoded, ts],
      );
      _db.execute(
        'UPDATE turns SET updated_at = ? WHERE id = ?;',
        <Object?>[ts, turnId],
      );
      return TurnEventRecord(
        turnId: turnId,
        seq: seq,
        kind: kind,
        payloadJson: encoded,
        createdAt: ts,
      );
    });
  }

  List<TurnEventRecord> listTurnEvents(String turnId, {int afterSeq = 0}) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      '''
SELECT turn_id, seq, kind, payload_json, created_at
FROM turn_events
WHERE turn_id = ? AND seq > ?
ORDER BY seq ASC;
''',
      <Object?>[turnId, afterSeq],
    );
    return rs
        .map(
          (Row row) => TurnEventRecord(
            turnId: row['turn_id'] as String,
            seq: row['seq'] as int,
            kind: row['kind'] as String,
            payloadJson: row['payload_json'] as String,
            createdAt: row['created_at'] as String,
          ),
        )
        .toList(growable: false);
  }

  int insertMessage({
    required String sessionId,
    String? turnId,
    required String role,
    required String content,
    DateTime? now,
  }) {
    _ensureOpen();
    final String ts = _isoNow(now);
    return transaction<int>(() {
      _db.execute(
        '''
INSERT INTO messages (session_id, turn_id, role, content, created_at)
VALUES (?, ?, ?, ?, ?);
''',
        <Object?>[sessionId, turnId, role, content, ts],
      );
      final int id = _db.lastInsertRowId;
      _db.execute(
        'UPDATE sessions SET updated_at = ? WHERE id = ?;',
        <Object?>[ts, sessionId],
      );
      return id;
    });
  }

  List<MessageRecord> listMessages(String sessionId, {int limit = 200}) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      '''
SELECT id, session_id, turn_id, role, content, created_at
FROM messages
WHERE session_id = ?
ORDER BY id ASC
LIMIT ?;
''',
      <Object?>[sessionId, limit],
    );
    return rs
        .map(
          (Row row) => MessageRecord(
            id: row['id'] as int,
            sessionId: row['session_id'] as String,
            turnId: row['turn_id'] as String?,
            role: row['role'] as String,
            content: row['content'] as String,
            createdAt: row['created_at'] as String,
          ),
        )
        .toList(growable: false);
  }

  // ---------------------------------------------------------------------------
  // 三层记忆（L1 / L2 / L3）+ DCP memory_blobs + personal_fts 同步
  // ---------------------------------------------------------------------------

  int appendMemoryEvent({
    required String kind,
    required Map<String, dynamic> payload,
    DateTime? now,
  }) {
    _ensureOpen();
    _db.execute(
      'INSERT INTO memory_events (kind, payload_json, created_at) VALUES (?, ?, ?);',
      <Object?>[kind, jsonEncode(payload), _isoNow(now)],
    );
    return _db.lastInsertRowId;
  }

  List<Map<String, dynamic>> listMemoryEvents({String? kind, int limit = 50}) {
    _ensureOpen();
    final bool filterKind = kind != null && kind.trim().isNotEmpty;
    final ResultSet rs = filterKind
        ? _db.select(
            '''
SELECT id, kind, payload_json, created_at
FROM memory_events
WHERE kind = ?
ORDER BY id DESC
LIMIT ?;
''',
            <Object?>[kind.trim(), limit],
          )
        : _db.select(
            '''
SELECT id, kind, payload_json, created_at
FROM memory_events
ORDER BY id DESC
LIMIT ?;
''',
            <Object?>[limit],
          );
    return rs.map((Row row) {
      final Object? decoded = jsonDecode(row['payload_json'] as String);
      return <String, dynamic>{
        'id': row['id'] as int,
        'kind': row['kind'] as String,
        'payload': decoded is Map<String, dynamic> ? decoded : <String, dynamic>{},
        'created_at': row['created_at'] as String,
      };
    }).toList(growable: false);
  }

  int insertMemoryItem({
    required String kind,
    String title = '',
    required String content,
    String tags = '',
    String source = 'user',
    double confidence = 1.0,
    int? expiresAt,
    DateTime? now,
  }) {
    _ensureOpen();
    final String ts = _isoNow(now);
    return transaction<int>(() {
      _db.execute(
        '''
INSERT INTO memory_items (kind, title, content, tags, source, confidence, expires_at, created_at, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
''',
        <Object?>[kind, title, content, tags, source, confidence, expiresAt, ts, ts],
      );
      final int id = _db.lastInsertRowId;
      _syncFtsEntry(
        sourceType: 'memory',
        sourceId: '$id',
        title: title,
        content: tags.trim().isEmpty ? content : '$content\n$tags',
      );
      return id;
    });
  }

  bool updateMemoryItem({
    required int id,
    required String kind,
    required String title,
    required String content,
    String? tags,
    double? confidence,
    int? expiresAt,
    bool clearExpiresAt = false,
    DateTime? now,
  }) {
    _ensureOpen();
    final MemoryItemRecord? existing = getMemoryItem(id);
    if (existing == null) {
      return false;
    }
    final String nextTags = tags ?? existing.tags;
    final double nextConfidence = confidence ?? existing.confidence;
    final int? nextExpiresAt = clearExpiresAt ? null : (expiresAt ?? existing.expiresAt);
    final String ts = _isoNow(now);
    return transaction<bool>(() {
      _db.execute(
        '''
UPDATE memory_items
SET kind = ?, title = ?, content = ?, tags = ?, confidence = ?, expires_at = ?, updated_at = ?
WHERE id = ?;
''',
        <Object?>[
          kind,
          title,
          content,
          nextTags,
          nextConfidence,
          nextExpiresAt,
          ts,
          id,
        ],
      );
      final bool updated = _db.updatedRows > 0;
      if (updated) {
        _syncFtsEntry(
          sourceType: 'memory',
          sourceId: '$id',
          title: title,
          content: nextTags.trim().isEmpty ? content : '$content\n$nextTags',
        );
      }
      return updated;
    });
  }

  bool deleteMemoryItem(int id) {
    _ensureOpen();
    return transaction<bool>(() {
      _db.execute('DELETE FROM memory_items WHERE id = ?;', <Object?>[id]);
      final bool deleted = _db.updatedRows > 0;
      _deleteFtsEntry(sourceType: 'memory', sourceId: '$id');
      return deleted;
    });
  }

  MemoryItemRecord? getMemoryItem(int id) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      '''
SELECT id, kind, title, content, tags, source, confidence, expires_at, created_at, updated_at
FROM memory_items
WHERE id = ?;
''',
      <Object?>[id],
    );
    if (rs.isEmpty) {
      return null;
    }
    return _rowToMemoryItem(rs.first);
  }

  List<MemoryItemRecord> listMemoryItems({String? kind, int limit = 200}) {
    _ensureOpen();
    final bool filterKind = kind != null && kind.trim().isNotEmpty;
    final ResultSet rs = filterKind
        ? _db.select(
            '''
SELECT id, kind, title, content, tags, source, confidence, expires_at, created_at, updated_at
FROM memory_items
WHERE kind = ?
ORDER BY updated_at DESC, id DESC
LIMIT ?;
''',
            <Object?>[kind.trim(), limit],
          )
        : _db.select(
            '''
SELECT id, kind, title, content, tags, source, confidence, expires_at, created_at, updated_at
FROM memory_items
ORDER BY updated_at DESC, id DESC
LIMIT ?;
''',
            <Object?>[limit],
          );
    return rs.map(_rowToMemoryItem).toList(growable: false);
  }

  MemoryItemRecord _rowToMemoryItem(Row row) => MemoryItemRecord(
        id: row['id'] as int,
        kind: row['kind'] as String,
        title: (row['title'] as String?) ?? '',
        content: row['content'] as String,
        tags: (row['tags'] as String?) ?? '',
        source: (row['source'] as String?) ?? 'user',
        confidence: (row['confidence'] as num?)?.toDouble() ?? 1.0,
        expiresAt: (row['expires_at'] as num?)?.toInt(),
        createdAt: row['created_at'] as String,
        updatedAt: row['updated_at'] as String,
      );

  void setMemoryProfile(String key, String value, {DateTime? now}) {
    _ensureOpen();
    final String ts = _isoNow(now);
    _db.execute(
      '''
INSERT INTO memory_profiles (key, value, updated_at)
VALUES (?, ?, ?)
ON CONFLICT(key) DO UPDATE SET
  value = excluded.value,
  updated_at = excluded.updated_at;
''',
      <Object?>[key, value, ts],
    );
  }

  String? getMemoryProfile(String key) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      'SELECT value FROM memory_profiles WHERE key = ?;',
      <Object?>[key],
    );
    return rs.isEmpty ? null : rs.first['value'] as String;
  }

  Map<String, String> listMemoryProfiles() {
    _ensureOpen();
    final ResultSet rs = _db.select(
      'SELECT key, value FROM memory_profiles ORDER BY key ASC;',
    );
    return <String, String>{
      for (final Row row in rs) row['key'] as String: row['value'] as String,
    };
  }

  void putMemoryBlob({
    required String id,
    String? turnId,
    required String content,
    DateTime? now,
  }) {
    _ensureOpen();
    _db.execute(
      '''
INSERT INTO memory_blobs (id, turn_id, content, created_at)
VALUES (?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  turn_id = excluded.turn_id,
  content = excluded.content,
  created_at = excluded.created_at;
''',
      <Object?>[id, turnId, content, _isoNow(now)],
    );
  }

  String? getMemoryBlob(String id) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      'SELECT content FROM memory_blobs WHERE id = ?;',
      <Object?>[id],
    );
    return rs.isEmpty ? null : rs.first['content'] as String;
  }

  bool deleteMemoryBlob(String id) {
    _ensureOpen();
    _db.execute('DELETE FROM memory_blobs WHERE id = ?;', <Object?>[id]);
    return _db.updatedRows > 0;
  }

  List<String> listMemoryBlobIds({String? turnId, int limit = 100}) {
    _ensureOpen();
    final bool filterTurn = turnId != null && turnId.trim().isNotEmpty;
    final ResultSet rs = filterTurn
        ? _db.select(
            'SELECT id FROM memory_blobs WHERE turn_id = ? ORDER BY created_at DESC LIMIT ?;',
            <Object?>[turnId.trim(), limit],
          )
        : _db.select(
            'SELECT id FROM memory_blobs ORDER BY created_at DESC LIMIT ?;',
            <Object?>[limit],
          );
    return rs.map((Row r) => r['id'] as String).toList(growable: false);
  }

  /// Syncs a domain document (e.g., paper note, reading note, tutor summary) into `personal_fts`.
  void upsertFtsDocument({
    required String sourceType,
    required String sourceId,
    required String title,
    required String content,
  }) {
    _ensureOpen();
    _syncFtsEntry(
      sourceType: sourceType,
      sourceId: sourceId,
      title: title,
      content: content,
    );
  }

  /// Removes a domain document from `personal_fts`.
  void deleteFtsDocument({
    required String sourceType,
    required String sourceId,
  }) {
    _ensureOpen();
    _deleteFtsEntry(sourceType: sourceType, sourceId: sourceId);
  }

  // ---------------------------------------------------------------------------
  // 课表（terms & courses）
  // ---------------------------------------------------------------------------

  /// 设置或清空学期开学日；非空字符串必须为合法的 `YYYY-MM-DD`。
  void setTermStart({
    required String term,
    required String startDate,
    DateTime? now,
  }) {
    _ensureOpen();
    final String normalizedTerm = term.trim();
    if (normalizedTerm.isEmpty) {
      throw ArgumentError.value(term, 'term', 'term must not be empty');
    }
    final String normalizedDate = startDate.trim();
    if (normalizedDate.isNotEmpty && !isValidIsoDate(normalizedDate)) {
      throw FormatException(
        'Invalid term start_date (expected YYYY-MM-DD): $startDate',
      );
    }
    final String ts = _isoNow(now);
    _db.execute(
      '''
INSERT INTO terms (term, start_date, updated_at)
VALUES (?, ?, ?)
ON CONFLICT(term) DO UPDATE SET
  start_date = excluded.start_date,
  updated_at = excluded.updated_at;
''',
      <Object?>[normalizedTerm, normalizedDate, ts],
    );
  }

  /// 获取某学期已确认的开学日（`null` 表示该学期不存在；空串表示未设置）。
  String? getTermStart(String term) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      'SELECT start_date FROM terms WHERE term = ?;',
      <Object?>[term.trim()],
    );
    return rs.isEmpty ? null : (rs.first['start_date'] as String?) ?? '';
  }

  /// 列出全部学期及各自课程数（按更新时间/学期倒序）。
  List<TermRecord> listTerms() {
    _ensureOpen();
    final ResultSet rs = _db.select('''
SELECT t.term, t.start_date, t.updated_at, COUNT(c.id) AS course_count
FROM terms t
LEFT JOIN courses c ON c.term = t.term
GROUP BY t.term, t.start_date, t.updated_at
ORDER BY t.updated_at DESC, t.term DESC;
''');
    return rs
        .map(
          (Row row) => TermRecord(
            term: row['term'] as String,
            startDate: (row['start_date'] as String?) ?? '',
            courseCount: (row['course_count'] as num?)?.toInt() ?? 0,
            updatedAt: row['updated_at'] as String,
          ),
        )
        .toList(growable: false);
  }

  /// 在单个事务中原子替换某学期的全部课程，并同步更新 `personal_fts`。
  int replaceCoursesForTerm({
    required String term,
    required List<CourseDraft> courses,
    DateTime? now,
  }) {
    _ensureOpen();
    final String normalizedTerm = term.trim();
    if (normalizedTerm.isEmpty) {
      throw ArgumentError.value(term, 'term', 'term must not be empty');
    }
    final String ts = _isoNow(now);
    return transaction<int>(() {
      _db.execute(
        '''
INSERT INTO terms (term, start_date, updated_at)
VALUES (?, '', ?)
ON CONFLICT(term) DO UPDATE SET updated_at = excluded.updated_at;
''',
        <Object?>[normalizedTerm, ts],
      );

      final ResultSet oldIds = _db.select(
        'SELECT id FROM courses WHERE term = ?;',
        <Object?>[normalizedTerm],
      );
      for (final Row row in oldIds) {
        _deleteFtsEntry(sourceType: 'course', sourceId: '${row['id']}');
      }
      _db.execute(
        'DELETE FROM courses WHERE term = ?;',
        <Object?>[normalizedTerm],
      );

      int inserted = 0;
      for (final CourseDraft draft in courses) {
        final String name = draft.name.trim();
        if (name.isEmpty) {
          continue;
        }
        if (draft.weekday < 1 || draft.weekday > 7) {
          throw RangeError.range(draft.weekday, 1, 7, 'weekday');
        }
        if (draft.startSection < 1 || draft.endSection < draft.startSection) {
          throw ArgumentError(
            'Invalid section range: ${draft.startSection}-${draft.endSection}',
          );
        }
        final List<int> normalizedWeeks = draft.weeks
            .where((int w) => w > 0)
            .toSet()
            .toList()
          ..sort();
        final String weeksJson = jsonEncode(normalizedWeeks);
        final String rawWeeks = draft.rawWeeks.trim().isNotEmpty
            ? draft.rawWeeks.trim()
            : CourseRecord.formatWeeksCompact(normalizedWeeks);

        _db.execute(
          '''
INSERT OR IGNORE INTO courses
  (term, name, teacher, room, weekday, start_section, end_section, weeks_json, raw_weeks, note)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
''',
          <Object?>[
            normalizedTerm,
            name,
            draft.teacher.trim(),
            draft.room.trim(),
            draft.weekday,
            draft.startSection,
            draft.endSection,
            weeksJson,
            rawWeeks,
            draft.note.trim(),
          ],
        );
        if (_db.updatedRows > 0) {
          inserted += 1;
          final int courseId = _db.lastInsertRowId;
          _syncFtsEntry(
            sourceType: 'course',
            sourceId: '$courseId',
            title: name,
            content: _buildCourseFtsContent(
              term: normalizedTerm,
              weekday: draft.weekday,
              startSection: draft.startSection,
              endSection: draft.endSection,
              rawWeeks: rawWeeks,
              room: draft.room.trim(),
              teacher: draft.teacher.trim(),
              note: draft.note.trim(),
            ),
          );
        }
      }
      return inserted;
    });
  }

  /// 查询某学期课程，支持按 `week`（过滤 `weeks_json`）与 `weekday`（1..7）组合过滤。
  List<CourseRecord> queryCourses({
    required String term,
    int? week,
    int? weekday,
  }) {
    _ensureOpen();
    final String normalizedTerm = term.trim();
    if (normalizedTerm.isEmpty) {
      return const <CourseRecord>[];
    }
    if (weekday != null && (weekday < 1 || weekday > 7)) {
      throw RangeError.range(weekday, 1, 7, 'weekday');
    }
    if (week != null && week < 1) {
      throw RangeError.value(week, 'week', 'week must be >= 1');
    }

    final ResultSet rs = weekday == null
        ? _db.select(
            '''
SELECT id, term, name, teacher, room, weekday, start_section, end_section, weeks_json, raw_weeks, note
FROM courses
WHERE term = ?
ORDER BY weekday ASC, start_section ASC, end_section ASC, id ASC;
''',
            <Object?>[normalizedTerm],
          )
        : _db.select(
            '''
SELECT id, term, name, teacher, room, weekday, start_section, end_section, weeks_json, raw_weeks, note
FROM courses
WHERE term = ? AND weekday = ?
ORDER BY start_section ASC, end_section ASC, id ASC;
''',
            <Object?>[normalizedTerm, weekday],
          );

    final List<CourseRecord> results = <CourseRecord>[];
    for (final Row row in rs) {
      final List<int> weeks = _decodeWeeksJson(row['weeks_json'] as String? ?? '[]');
      if (week != null && !weeks.contains(week)) {
        continue;
      }
      results.add(
        CourseRecord(
          id: row['id'] as int,
          term: row['term'] as String,
          name: row['name'] as String,
          teacher: (row['teacher'] as String?) ?? '',
          room: (row['room'] as String?) ?? '',
          weekday: row['weekday'] as int,
          startSection: row['start_section'] as int,
          endSection: row['end_section'] as int,
          weeks: weeks,
          rawWeeks: (row['raw_weeks'] as String?) ?? '',
          note: (row['note'] as String?) ?? '',
        ),
      );
    }
    return results;
  }

  static List<int> _decodeWeeksJson(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List<dynamic>) {
        return const <int>[];
      }
      return decoded
          .whereType<num>()
          .map((num n) => n.toInt())
          .where((int w) => w > 0)
          .toList(growable: false);
    } on FormatException {
      return const <int>[];
    }
  }

  static String _buildCourseFtsContent({
    required String term,
    required int weekday,
    required int startSection,
    required int endSection,
    required String rawWeeks,
    required String room,
    required String teacher,
    required String note,
  }) {
    const List<String> weekdayLabels = <String>['一', '二', '三', '四', '五', '六', '日'];
    final String dayLabel = weekdayLabels[(weekday - 1).clamp(0, 6)];
    return <String>[
      term,
      '周$dayLabel',
      '第$startSection-$endSection节',
      if (rawWeeks.isNotEmpty) rawWeeks,
      if (room.isNotEmpty) room,
      if (teacher.isNotEmpty) teacher,
      if (note.isNotEmpty) note,
    ].join(' ');
  }

  // ---------------------------------------------------------------------------
  // Calendar Events
  // ---------------------------------------------------------------------------

  void upsertCalendarEvent(CalendarEventRecord event, {DateTime? now}) {
    _ensureOpen();
    final String ts = _isoNow(now);
    _db.execute(
      '''
INSERT INTO calendar_events (id, title, start_at, end_at, location, note, uid, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  title = excluded.title,
  start_at = excluded.start_at,
  end_at = excluded.end_at,
  location = excluded.location,
  note = excluded.note,
  uid = excluded.uid,
  updated_at = excluded.updated_at;
''',
      <Object?>[
        event.id,
        event.title,
        event.startAt,
        event.endAt,
        event.location,
        event.note,
        event.uid,
        ts,
      ],
    );
  }

  List<CalendarEventRecord> listCalendarEvents({int limit = 200}) {
    _ensureOpen();
    final ResultSet rs = _db.select(
      '''
SELECT id, title, start_at, end_at, location, note, uid, updated_at
FROM calendar_events
ORDER BY start_at ASC, id ASC
LIMIT ?;
''',
      <Object?>[limit],
    );
    return rs
        .map(
          (Row row) => CalendarEventRecord(
            id: row['id'] as String,
            title: row['title'] as String,
            startAt: row['start_at'] as String,
            endAt: row['end_at'] as String,
            location: (row['location'] as String?) ?? '',
            note: (row['note'] as String?) ?? '',
            uid: row['uid'] as String,
            updatedAt: (row['updated_at'] as String?) ?? '',
          ),
        )
        .toList(growable: false);
  }

  bool deleteCalendarEvent(String id) {
    _ensureOpen();
    _db.execute('DELETE FROM calendar_events WHERE id = ?;', <Object?>[id]);
    return _db.updatedRows > 0;
  }

  // ---------------------------------------------------------------------------
  // FTS5 索引维护 + CJK 友好检索
  // ---------------------------------------------------------------------------

  void _syncFtsEntry({
    required String sourceType,
    required String sourceId,
    required String title,
    required String content,
  }) {
    _deleteFtsEntry(sourceType: sourceType, sourceId: sourceId);
    _db.execute(
      '''
INSERT INTO personal_fts (source_type, source_id, title, content)
VALUES (?, ?, ?, ?);
''',
      <Object?>[sourceType, sourceId, title, content],
    );
  }

  void _deleteFtsEntry({
    required String sourceType,
    required String sourceId,
  }) {
    _db.execute(
      'DELETE FROM personal_fts WHERE source_type = ? AND source_id = ?;',
      <Object?>[sourceType, sourceId],
    );
  }

  /// 全量重建 `personal_fts`（备份恢复后调用，确保索引与表完全一致）。
  void rebuildPersonalFts() {
    _ensureOpen();
    transaction<void>(() {
      _db.execute('DELETE FROM personal_fts;');
      final ResultSet memories = _db.select(
        'SELECT id, title, content, tags FROM memory_items;',
      );
      for (final Row row in memories) {
        final String tags = (row['tags'] as String?) ?? '';
        final String content = row['content'] as String;
        _db.execute(
          'INSERT INTO personal_fts (source_type, source_id, title, content) VALUES (?, ?, ?, ?);',
          <Object?>[
            'memory',
            '${row['id']}',
            (row['title'] as String?) ?? '',
            tags.trim().isEmpty ? content : '$content\n$tags',
          ],
        );
      }
      final ResultSet courses = _db.select(
        'SELECT id, term, name, teacher, room, weekday, start_section, end_section, raw_weeks, note FROM courses;',
      );
      for (final Row row in courses) {
        _db.execute(
          'INSERT INTO personal_fts (source_type, source_id, title, content) VALUES (?, ?, ?, ?);',
          <Object?>[
            'course',
            '${row['id']}',
            row['name'] as String,
            _buildCourseFtsContent(
              term: row['term'] as String,
              weekday: row['weekday'] as int,
              startSection: row['start_section'] as int,
              endSection: row['end_section'] as int,
              rawWeeks: (row['raw_weeks'] as String?) ?? '',
              room: (row['room'] as String?) ?? '',
              teacher: (row['teacher'] as String?) ?? '',
              note: (row['note'] as String?) ?? '',
            ),
          ],
        );
      }
    });
  }

  /// FTS5 检索 + CJK 子串/有序字符回退（确保搜 `雨伞` 命中 `雨伞是黑色的`、搜 `高数` 命中 `高等数学`）。
  List<PersonalSearchHit> searchPersonalFts(
    String query, {
    int limit = 20,
    Set<String>? sourceTypes,
  }) {
    _ensureOpen();
    final String trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) {
      return const <PersonalSearchHit>[];
    }

    final List<String> tokens = _extractSearchTokens(trimmed);
    if (tokens.isEmpty) {
      return const <PersonalSearchHit>[];
    }

    final Map<String, PersonalSearchHit> merged = <String, PersonalSearchHit>{};
    final List<String> allowedTypes =
        sourceTypes == null ? const <String>[] : sourceTypes.toList(growable: false);

    // 1. FTS5 MATCH（先 AND 精确匹配；若多词无命中再试 OR）
    _runFtsMatch(
      tokens: tokens,
      useOr: false,
      limit: limit,
      allowedTypes: allowedTypes,
      merged: merged,
    );
    if (merged.isEmpty && tokens.length > 1) {
      _runFtsMatch(
        tokens: tokens,
        useOr: true,
        limit: limit,
        allowedTypes: allowedTypes,
        merged: merged,
      );
    }

    // 2. CJK 子串与缩写有序子序列 LIKE 回退（unicode61 不会切分连续中文）
    if (merged.length < limit) {
      _runLikeFallback(
        rawQuery: trimmed,
        tokens: tokens,
        limit: limit,
        allowedTypes: allowedTypes,
        merged: merged,
      );
    }

    final List<PersonalSearchHit> ordered = merged.values.toList()
      ..sort((PersonalSearchHit a, PersonalSearchHit b) {
        final int byScore = b.score.compareTo(a.score);
        if (byScore != 0) {
          return byScore;
        }
        return a.sourceId.compareTo(b.sourceId);
      });
    return ordered.take(limit).toList(growable: false);
  }

  void _runFtsMatch({
    required List<String> tokens,
    required bool useOr,
    required int limit,
    required List<String> allowedTypes,
    required Map<String, PersonalSearchHit> merged,
  }) {
    final String ftsExpr = tokens
        .map((String t) => '"${t.replaceAll('"', '""')}"')
        .join(useOr ? ' OR ' : ' AND ');

    final StringBuffer sql = StringBuffer('''
SELECT source_type, source_id, title, content, bm25(personal_fts) AS rank
FROM personal_fts
WHERE personal_fts MATCH ?
''');
    final List<Object?> params = <Object?>[ftsExpr];
    if (allowedTypes.isNotEmpty) {
      final String placeholders = List<String>.filled(allowedTypes.length, '?').join(', ');
      sql.write(' AND source_type IN ($placeholders)');
      params.addAll(allowedTypes);
    }
    sql.write(' ORDER BY rank ASC LIMIT ?;');
    params.add(limit);

    try {
      final ResultSet rs = _db.select(sql.toString(), params);
      for (final Row row in rs) {
        final String sourceType = row['source_type'] as String;
        final String sourceId = row['source_id'] as String;
        final String key = '$sourceType:$sourceId';
        if (merged.containsKey(key)) {
          continue;
        }
        final String title = (row['title'] as String?) ?? '';
        final String content = (row['content'] as String?) ?? '';
        final double bm25 = (row['rank'] as num?)?.toDouble() ?? 0.0;
        // SQLite FTS5 bm25 越小（越负）越相关，映射到正分且高于回退档。
        final double score = (useOr ? 8.0 : 12.0) + (bm25 < 0 ? -bm25 : 1.0 / (1.0 + bm25));
        merged[key] = PersonalSearchHit(
          sourceType: sourceType,
          sourceId: sourceId,
          title: title,
          snippet: _buildSnippet(content, tokens),
          score: score,
        );
      }
    } on SqliteException {
      // 某些极端输入或符号可能导致 FTS5 语法异常，交给 LIKE 回退处理。
    }
  }

  void _runLikeFallback({
    required String rawQuery,
    required List<String> tokens,
    required int limit,
    required List<String> allowedTypes,
    required Map<String, PersonalSearchHit> merged,
  }) {
    final List<String> conditions = <String>[];
    final List<Object?> params = <Object?>[];

    for (final String token in tokens) {
      final String escaped = _escapeLike(token);
      final String substringPattern = '%$escaped%';
      if (_containsCjk(token) && token.runes.length >= 2 && token.runes.length <= 8) {
        final String subseqPattern = _buildOrderedCharLikePattern(token);
        conditions.add(
          "(title LIKE ? ESCAPE '\\' OR content LIKE ? ESCAPE '\\' "
          "OR title LIKE ? ESCAPE '\\' OR content LIKE ? ESCAPE '\\')",
        );
        params.addAll(<Object?>[
          substringPattern,
          substringPattern,
          subseqPattern,
          subseqPattern,
        ]);
      } else {
        conditions.add(
          "(LOWER(title) LIKE LOWER(?) ESCAPE '\\' OR LOWER(content) LIKE LOWER(?) ESCAPE '\\')",
        );
        params.addAll(<Object?>[substringPattern, substringPattern]);
      }
    }

    if (conditions.isEmpty) {
      return;
    }

    final StringBuffer sql = StringBuffer(
      'SELECT source_type, source_id, title, content FROM personal_fts WHERE ',
    );
    if (allowedTypes.isNotEmpty) {
      final String placeholders = List<String>.filled(allowedTypes.length, '?').join(', ');
      sql.write('source_type IN ($placeholders) AND ');
    }
    sql.write('(${conditions.join(' OR ')}) LIMIT ?;');

    final List<Object?> allParams = <Object?>[
      ...allowedTypes,
      ...params,
      limit * 4,
    ];

    final ResultSet rs = _db.select(sql.toString(), allParams);
    final String lowerQuery = rawQuery.toLowerCase();
    for (final Row row in rs) {
      final String sourceType = row['source_type'] as String;
      final String sourceId = row['source_id'] as String;
      final String key = '$sourceType:$sourceId';
      if (merged.containsKey(key)) {
        continue;
      }
      final String title = (row['title'] as String?) ?? '';
      final String content = (row['content'] as String?) ?? '';
      final double score = _scoreFallbackHit(
        lowerQuery: lowerQuery,
        tokens: tokens,
        title: title,
        content: content,
      );
      if (score <= 0) {
        continue;
      }
      merged[key] = PersonalSearchHit(
        sourceType: sourceType,
        sourceId: sourceId,
        title: title,
        snippet: _buildSnippet(content, tokens),
        score: score,
      );
    }
  }

  static List<String> _extractSearchTokens(String query) {
    final Iterable<RegExpMatch> matches =
        RegExp(r'[\p{L}\p{N}_]+', unicode: true).allMatches(query);
    final List<String> tokens = <String>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch match in matches) {
      final String token = match.group(0)!.trim();
      if (token.isNotEmpty && seen.add(token.toLowerCase())) {
        tokens.add(token);
      }
    }
    return tokens;
  }

  static bool _containsCjk(String text) =>
      RegExp(r'[\u3400-\u9FFF\uF900-\uFAFF]').hasMatch(text);

  static String _escapeLike(String input) => input
      .replaceAll('\\', '\\\\')
      .replaceAll('%', '\\%')
      .replaceAll('_', '\\_');

  static String _buildOrderedCharLikePattern(String token) {
    final StringBuffer buffer = StringBuffer('%');
    for (final int rune in token.runes) {
      buffer.write(_escapeLike(String.fromCharCode(rune)));
      buffer.write('%');
    }
    return buffer.toString();
  }

  static bool _isOrderedSubsequence(String needle, String haystack) {
    final List<int> needleRunes = needle.runes.toList(growable: false);
    if (needleRunes.isEmpty) {
      return false;
    }
    int idx = 0;
    for (final int rune in haystack.runes) {
      if (rune == needleRunes[idx]) {
        idx += 1;
        if (idx == needleRunes.length) {
          return true;
        }
      }
    }
    return false;
  }

  static double _scoreFallbackHit({
    required String lowerQuery,
    required List<String> tokens,
    required String title,
    required String content,
  }) {
    final String lowerTitle = title.toLowerCase();
    final String lowerContent = content.toLowerCase();
    double score = 0;

    if (lowerTitle.contains(lowerQuery)) {
      score += 6.0;
    }
    if (lowerContent.contains(lowerQuery)) {
      score += 4.0;
    }

    int matchedTokens = 0;
    for (final String token in tokens) {
      final String lowerToken = token.toLowerCase();
      if (lowerTitle.contains(lowerToken)) {
        score += 3.0;
        matchedTokens += 1;
      } else if (lowerContent.contains(lowerToken)) {
        score += 2.0;
        matchedTokens += 1;
      } else if (_containsCjk(lowerToken) && lowerToken.runes.length >= 2) {
        if (_isOrderedSubsequence(lowerToken, lowerTitle)) {
          score += 2.2;
          matchedTokens += 1;
        } else if (_isOrderedSubsequence(lowerToken, lowerContent)) {
          score += 1.4;
          matchedTokens += 1;
        }
      }
    }
    if (matchedTokens == 0) {
      return 0;
    }
    return score + (matchedTokens / tokens.length);
  }

  static String _buildSnippet(String content, List<String> tokens) {
    final String collapsed = content.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (collapsed.length <= 120) {
      return collapsed;
    }
    final String lower = collapsed.toLowerCase();
    int hitIndex = -1;
    for (final String token in tokens) {
      final int idx = lower.indexOf(token.toLowerCase());
      if (idx >= 0) {
        hitIndex = idx;
        break;
      }
    }
    if (hitIndex < 0) {
      return '${collapsed.substring(0, 120)}…';
    }
    final int start = (hitIndex - 30).clamp(0, collapsed.length);
    final int end = (start + 120).clamp(0, collapsed.length);
    final String prefix = start > 0 ? '…' : '';
    final String suffix = end < collapsed.length ? '…' : '';
    return '$prefix${collapsed.substring(start, end)}$suffix';
  }

  /// 关闭数据库连接并通知连接池移除句柄。
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _db.close();
    _onClose?.call();
  }
}

/// 进程级 `personal.db` 连接池：保证同一路径在多服务间共享唯一已初始化句柄。
class PersonalDatabasePool {
  PersonalDatabasePool._();

  static final Map<String, PersonalDatabase> _pool = <String, PersonalDatabase>{};

  static String _normalizeKey(String path) {
    final String trimmed = path.trim();
    if (trimmed == ':memory:') {
      return ':memory:';
    }
    final String absolute = File(trimmed).absolute.path;
    return Platform.isWindows ? absolute.toLowerCase() : absolute;
  }

  /// 获取或打开指定路径的共享 [PersonalDatabase] 句柄。
  ///
  /// 注意：`:memory:` 每次返回独立实例，不进入共享池。
  static PersonalDatabase open(String path) {
    final String trimmed = path.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(path, 'path', 'database path must not be empty');
    }
    if (trimmed == ':memory:') {
      return PersonalDatabase.openInMemory();
    }
    final String key = _normalizeKey(trimmed);
    final PersonalDatabase? existing = _pool[key];
    if (existing != null && !existing.isClosed) {
      return existing;
    }
    late final PersonalDatabase created;
    created = PersonalDatabase.open(
      trimmed,
      onClose: () {
        if (identical(_pool[key], created)) {
          _pool.remove(key);
        }
      },
    );
    _pool[key] = created;
    return created;
  }

  /// 当前池中活跃的文件连接数。
  static int get activeCount => _pool.length;

  /// 检查指定路径当前是否在池中处于打开状态。
  static bool isOpen(String path) {
    final String key = _normalizeKey(path);
    final PersonalDatabase? existing = _pool[key];
    return existing != null && !existing.isClosed;
  }

  /// 关闭并移除指定路径的共享连接。
  static void close(String path) {
    final String key = _normalizeKey(path);
    final PersonalDatabase? existing = _pool.remove(key);
    existing?.close();
  }

  /// 关闭并清空池中所有连接（应用退出或测试清理时调用）。
  static void closeAll() {
    final List<PersonalDatabase> handles = _pool.values.toList(growable: false);
    _pool.clear();
    for (final PersonalDatabase db in handles) {
      db.close();
    }
  }
}
