// 多会话持久化仓库（基于统一 personal.db 的 sessions + messages 表）。
//
// 设计原则：
// - 懒持久化：新建空对话不落空行，发出第一条用户消息时才写入 sessions 表；
// - 容错降级：若测试环境未初始化 DB 或路径不可写，自动降级为内存模式不崩 UI。

import 'package:flutter/foundation.dart';

import '../l10n/strings.dart';
import 'db/personal_database.dart';

/// 本地对话会话状态管理（支持新建、切换、持久化消息与删除）。
class ChatSessionStore extends ChangeNotifier {
  ChatSessionStore({PersonalDatabase? database}) : _db = database {
    if (_db != null) {
      reload();
    }
  }

  final PersonalDatabase? _db;
  List<SessionRecord> _sessions = const <SessionRecord>[];
  String? _activeSessionId;

  bool get persistent => _db != null;
  List<SessionRecord> get sessions => _sessions;
  String? get activeSessionId => _activeSessionId;

  SessionRecord? get activeSession {
    final String? id = _activeSessionId;
    if (id == null) {
      return null;
    }
    for (final SessionRecord s in _sessions) {
      if (s.id == id) {
        return s;
      }
    }
    return null;
  }

  void reload() {
    final PersonalDatabase? db = _db;
    if (db == null) {
      return;
    }
    try {
      _sessions = db.listSessions(limit: 80);
      if (_activeSessionId != null &&
          !_sessions.any((SessionRecord s) => s.id == _activeSessionId)) {
        _activeSessionId = null;
      }
      notifyListeners();
    } on Object {
      // 忽略只读/关闭态异常
    }
  }

  /// 开启一段新对话草稿（尚未落库，待首条消息发出时自动落盘）。
  void startNewSession() {
    if (_activeSessionId == null) {
      return;
    }
    _activeSessionId = null;
    notifyListeners();
  }

  /// 切换到已有会话并返回历史消息。
  List<MessageRecord> selectSession(String sessionId) {
    _activeSessionId = sessionId;
    notifyListeners();
    return loadMessages(sessionId);
  }

  List<MessageRecord> loadMessages(String sessionId) {
    final PersonalDatabase? db = _db;
    if (db == null) {
      return const <MessageRecord>[];
    }
    try {
      return db.listMessages(sessionId, limit: 300);
    } on Object {
      return const <MessageRecord>[];
    }
  }

  /// 确保当前已有持久化会话（首条消息自动取前 28 字作为标题）。
  String? ensureSession({required String firstPrompt}) {
    final PersonalDatabase? db = _db;
    if (db == null) {
      return null;
    }
    if (_activeSessionId != null) {
      return _activeSessionId;
    }
    final String id =
        'sess_${DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(36)}';
    final String title = _titleFromPrompt(firstPrompt);
    try {
      db.upsertSession(id: id, title: title);
      _activeSessionId = id;
      _sessions = db.listSessions(limit: 80);
      notifyListeners();
      return id;
    } on Object {
      return null;
    }
  }

  /// 持久化一条消息（role = 'user' | 'assistant'）。
  void appendMessage({
    required String role,
    required String content,
    String? firstPromptHint,
  }) {
    final PersonalDatabase? db = _db;
    final String trimmed = content.trim();
    if (db == null || trimmed.isEmpty) {
      return;
    }
    final String? sid =
        _activeSessionId ?? ensureSession(firstPrompt: firstPromptHint ?? trimmed);
    if (sid == null) {
      return;
    }
    try {
      db.insertMessage(sessionId: sid, role: role, content: content);
      _sessions = db.listSessions(limit: 80);
      notifyListeners();
    } on Object {
      // 落盘失败不阻断前台对话
    }
  }

  /// 删除指定会话（若正处于该会话则回到新对话空态）。
  void deleteSession(String sessionId) {
    final PersonalDatabase? db = _db;
    if (db == null) {
      return;
    }
    try {
      db.deleteSession(sessionId);
      if (_activeSessionId == sessionId) {
        _activeSessionId = null;
      }
      _sessions = db.listSessions(limit: 80);
      notifyListeners();
    } on Object {
      // 忽略异常
    }
  }

  /// 清空当前会话（删除数据库记录并复位到新对话态）。
  void clearActiveSession() {
    final String? sid = _activeSessionId;
    if (sid != null) {
      deleteSession(sid);
    }
  }

  static String _titleFromPrompt(String raw) {
    final String singleLine = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (singleLine.isEmpty) {
      return SessionS.newChat;
    }
    if (singleLine.length <= 28) {
      return singleLine;
    }
    return '${singleLine.substring(0, 28)}…';
  }
}
