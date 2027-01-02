import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/db/db_backup.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/timetable_service.dart';

void main() {
  tearDown(() {
    PersonalDatabasePool.closeAll();
  });

  group('PersonalDatabase schema & PRAGMAs', () {
    test('initializes all v2 tables once and applies PRAGMAs on file-backed DB', () {
      final Directory tempDir = Directory.systemTemp.createTempSync('yn_personal_db_');
      addTearDown(() {
        PersonalDatabasePool.closeAll();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final String dbPath = '${tempDir.path}${Platform.pathSeparator}nested${Platform.pathSeparator}personal.db';
      final PersonalDatabase db = PersonalDatabase.open(dbPath);
      try {
        final Map<String, Object?> pragmas = db.inspectPragmas();
        expect((pragmas['journal_mode'] as String).toLowerCase(), 'wal');
        expect(pragmas['busy_timeout'], 5000);
        expect(pragmas['foreign_keys'], 1);
        expect(pragmas['synchronous'], 1); // NORMAL = 1

        expect(db.schemaVersion, PersonalDatabase.currentSchemaVersion);
        final Set<String> tables = db.listTableNames();
        for (final String requiredTable in const <String>[
          'schema_migrations',
          'sessions',
          'turns',
          'turn_events',
          'messages',
          'memory_events',
          'memory_items',
          'memory_profiles',
          'memory_blobs',
          'personal_fts',
          'terms',
          'courses',
          'calendar_events',
          'papers',
          'paper_notes',
          'writing_projects',
          'writing_citations',
          'installed_kb_packs',
        ]) {
          expect(tables, contains(requiredTable), reason: 'missing table $requiredTable');
        }
      } finally {
        db.close();
      }

      // Reopen is idempotent: schema_migrations has exactly 1 row.
      final PersonalDatabase reopened = PersonalDatabase.open(dbPath);
      try {
        expect(reopened.schemaVersion, PersonalDatabase.currentSchemaVersion);
        final int migrationCount =
            reopened.raw.select('SELECT COUNT(*) AS c FROM schema_migrations;').first['c'] as int;
        expect(migrationCount, 1);
      } finally {
        reopened.close();
      }
    });
  });

  group('Sessions, turns, monotonic turn_events, and messages', () {
    test('supports full lifecycle with monotonic seq and cascade delete', () {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      db.upsertSession(id: 'sess-1', title: '选课咨询');
      expect(db.listSessions(), hasLength(1));

      db.createTurn(
        id: 'turn-1',
        sessionId: 'sess-1',
        userText: '帮我查周三的课',
        model: 'deepseek-chat',
        protocol: 'openai',
      );
      final TurnEventRecord e1 = db.appendTurnEvent(
        turnId: 'turn-1',
        kind: 'tool_call',
        payload: <String, dynamic>{'name': 'query_courses', 'weekday': 3},
      );
      final TurnEventRecord e2 = db.appendTurnEvent(
        turnId: 'turn-1',
        kind: 'tool_result',
        payload: <String, dynamic>{'count': 2},
      );
      final TurnEventRecord e3 = db.appendTurnEvent(
        turnId: 'turn-1',
        kind: 'assistant_delta',
        payload: <String, dynamic>{'text': '周三上午有高等数学'},
      );
      expect(<int>[e1.seq, e2.seq, e3.seq], <int>[1, 2, 3]);
      expect(e1.payload['name'], 'query_courses');

      final List<TurnEventRecord> tail = db.listTurnEvents('turn-1', afterSeq: 1);
      expect(tail.map((TurnEventRecord e) => e.seq).toList(), <int>[2, 3]);

      expect(db.updateTurnStatus(turnId: 'turn-1', status: 'done'), isTrue);
      expect(db.listTurns('sess-1').single.status, 'done');

      db.insertMessage(
        sessionId: 'sess-1',
        turnId: 'turn-1',
        role: 'user',
        content: '帮我查周三的课',
      );
      db.insertMessage(
        sessionId: 'sess-1',
        turnId: 'turn-1',
        role: 'assistant',
        content: '周三上午有高等数学',
      );
      expect(db.listMessages('sess-1'), hasLength(2));

      // Deleting session cascades to turns, turn_events, and messages.
      expect(db.deleteSession('sess-1'), isTrue);
      expect(db.listTurns('sess-1'), isEmpty);
      expect(db.listTurnEvents('turn-1'), isEmpty);
      expect(db.listMessages('sess-1'), isEmpty);
    });
  });

  group('Terms & Courses', () {
    test('validates YYYY-MM-DD strictly including leap years', () {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      db.setTermStart(term: '2024-2025-2', startDate: '2024-02-29');
      expect(db.getTermStart('2024-2025-2'), '2024-02-29');

      // Clearing with empty string is allowed.
      db.setTermStart(term: '2024-2025-2', startDate: '');
      expect(db.getTermStart('2024-2025-2'), '');

      for (final String badDate in const <String>[
        '2025-02-29', // non-leap year
        '2026-02-30',
        '2026-13-01',
        '2026/09/01',
        '2026-9-1',
        'invalid',
      ]) {
        expect(
          () => db.setTermStart(term: '2025-2026-1', startDate: badDate),
          throwsFormatException,
          reason: 'expected FormatException for $badDate',
        );
      }
    });

    test('atomically replaces courses and filters accurately by week and weekday', () {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      final int count1 = db.replaceCoursesForTerm(
        term: '2025-2026-2',
        courses: const <CourseDraft>[
          CourseDraft(
            name: '高等数学',
            teacher: '张老师',
            room: '教A-101',
            weekday: 1,
            startSection: 1,
            endSection: 2,
            weeks: <int>[1, 2, 3, 4, 5, 6, 7, 8],
            rawWeeks: '1-8周',
          ),
          // Exact duplicate should be ignored by UNIQUE constraint
          CourseDraft(
            name: '高等数学',
            teacher: '张老师',
            room: '教A-101',
            weekday: 1,
            startSection: 1,
            endSection: 2,
            weeks: <int>[1, 2, 3, 4, 5, 6, 7, 8],
            rawWeeks: '1-8周',
          ),
          CourseDraft(
            name: '大学物理实验',
            teacher: '李老师',
            room: '实验楼302',
            weekday: 1,
            startSection: 5,
            endSection: 6,
            weeks: <int>[2, 4, 6, 8],
            rawWeeks: '2-8双周',
          ),
          CourseDraft(
            name: '植物生理学',
            teacher: '王老师',
            room: '农学楼204',
            weekday: 3,
            startSection: 3,
            endSection: 4,
            weeks: <int>[1, 3, 5, 7],
            rawWeeks: '1-7单周',
          ),
        ],
      );
      expect(count1, 3);

      db.setTermStart(term: '2025-2026-2', startDate: '2026-03-02');
      final List<TermRecord> terms = db.listTerms();
      expect(terms, hasLength(1));
      expect(terms.single.courseCount, 3);
      expect(terms.single.toTermSummary().startsOn, '2026-03-02');

      // Week 1 Monday -> only 高等数学 (大学物理实验 is even weeks only)
      final List<CourseRecord> w1Mon =
          db.queryCourses(term: '2025-2026-2', week: 1, weekday: 1);
      expect(w1Mon.map((CourseRecord c) => c.name).toList(), <String>['高等数学']);

      // Week 2 Monday -> both 高等数学 and 大学物理实验
      final List<CourseRecord> w2Mon =
          db.queryCourses(term: '2025-2026-2', week: 2, weekday: 1);
      expect(
        w2Mon.map((CourseRecord c) => c.name).toList(),
        <String>['高等数学', '大学物理实验'],
      );

      // Week 2 across all weekdays -> excludes odd-week 植物生理学
      final List<CourseRecord> w2All = db.queryCourses(term: '2025-2026-2', week: 2);
      expect(w2All.map((CourseRecord c) => c.name).toList(), <String>['高等数学', '大学物理实验']);

      // StoredCourse compatibility bridge
      final StoredCourse stored = w1Mon.single.toStoredCourse();
      expect(stored.name, '高等数学');
      expect(stored.startPeriod, 1);
      expect(stored.endPeriod, 2);
      expect(stored.room, '教A-101');

      // Replacing courses removes old courses and their FTS entries
      final int count2 = db.replaceCoursesForTerm(
        term: '2025-2026-2',
        courses: const <CourseDraft>[
          CourseDraft(
            name: '线性代数',
            weekday: 2,
            startSection: 1,
            endSection: 2,
            weeks: <int>[1, 2, 3],
          ),
        ],
      );
      expect(count2, 1);
      expect(db.queryCourses(term: '2025-2026-2').single.name, '线性代数');
      expect(db.searchPersonalFts('植物生理学'), isEmpty);
      expect(db.searchPersonalFts('线性代数'), isNotEmpty);
    });
  });

  group('Memory layers & CJK-friendly FTS5 search', () {
    test('syncs memory_items to personal_fts and handles CJK substring & abbreviation fallback', () {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      final int id1 = db.insertMemoryItem(
        kind: 'fact',
        title: '物品记录',
        content: '雨伞是黑色的，放在图书馆三楼储物柜',
        tags: '生活',
      );
      final int id2 = db.insertMemoryItem(
        kind: 'note',
        title: '高等数学复习',
        content: '重点复习多元微积分和级数收敛判别法',
        tags: '期末',
      );
      db.setMemoryProfile('major', '农学');
      db.putMemoryBlob(id: 'blob-1', turnId: null, content: '完整工具返回原文');
      db.appendMemoryEvent(kind: 'fact_added', payload: <String, dynamic>{'id': id1});

      expect(db.getMemoryProfile('major'), '农学');
      expect(db.getMemoryBlob('blob-1'), '完整工具返回原文');

      // CJK contiguous substring inside a continuous CJK sentence
      final List<PersonalSearchHit> umbrellaHits = db.searchPersonalFts('雨伞');
      expect(umbrellaHits, hasLength(1));
      expect(umbrellaHits.single.sourceId, '$id1');

      // CJK abbreviation ("高数" -> "高等数学")
      final List<PersonalSearchHit> mathHits = db.searchPersonalFts('高数');
      expect(mathHits, isNotEmpty);
      expect(mathHits.first.sourceId, '$id2');
      expect(mathHits.first.title, '高等数学复习');

      // FTS5 special punctuation never throws syntax error
      expect(() => db.searchPersonalFts('C++ "quoted" OR (foo:bar)'), returnsNormally);

      // Non-matching Chinese query returns empty (no false positives)
      expect(db.searchPersonalFts('不存在的词汇'), isEmpty);

      // Update syncs FTS cleanly
      expect(
        db.updateMemoryItem(
          id: id1,
          kind: 'fact',
          title: '物品记录',
          content: '雨伞换成了深蓝色折叠伞',
        ),
        isTrue,
      );
      expect(db.searchPersonalFts('黑色'), isEmpty);
      expect(db.searchPersonalFts('深蓝色'), hasLength(1));

      // Delete removes from FTS cleanly
      expect(db.deleteMemoryItem(id1), isTrue);
      expect(db.searchPersonalFts('深蓝色'), isEmpty);
    });
  });

  group('PersonalDatabasePool', () {
    test('shares single open handle per file path and cleans up on close', () {
      final Directory tempDir = Directory.systemTemp.createTempSync('yn_pool_');
      addTearDown(() {
        PersonalDatabasePool.closeAll();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final String path = '${tempDir.path}${Platform.pathSeparator}personal.db';
      final PersonalDatabase first = PersonalDatabasePool.open(path);
      final PersonalDatabase second = PersonalDatabasePool.open(path);
      expect(identical(first, second), isTrue);
      expect(PersonalDatabasePool.activeCount, 1);
      expect(PersonalDatabasePool.isOpen(path), isTrue);

      // In-memory paths are never pooled.
      final PersonalDatabase m1 = PersonalDatabasePool.open(':memory:');
      final PersonalDatabase m2 = PersonalDatabasePool.open(':memory:');
      expect(identical(m1, m2), isFalse);
      m1.close();
      m2.close();

      // Closing direct handle removes from pool cleanly.
      first.close();
      expect(PersonalDatabasePool.isOpen(path), isFalse);
      expect(PersonalDatabasePool.activeCount, 0);

      final PersonalDatabase third = PersonalDatabasePool.open(path);
      expect(third.isClosed, isFalse);
      PersonalDatabasePool.close(path);
      expect(third.isClosed, isTrue);
      expect(PersonalDatabasePool.activeCount, 0);
    });
  });

  group('PersonalDatabaseBackup (authenticated encryption)', () {
    test('exports and restores full personal data + FTS index cleanly', () {
      final PersonalDatabase src = PersonalDatabase.openInMemory();
      final PersonalDatabase dst = PersonalDatabase.openInMemory();
      addTearDown(() {
        src.close();
        dst.close();
      });

      src.upsertSession(id: 's1', title: '论文写作');
      src.createTurn(id: 't1', sessionId: 's1', userText: '整理文献');
      src.appendTurnEvent(
        turnId: 't1',
        kind: 'assistant_done',
        payload: <String, dynamic>{'ok': true},
      );
      src.insertMessage(sessionId: 's1', turnId: 't1', role: 'user', content: '整理文献');
      src.insertMemoryItem(
        kind: 'fact',
        title: '偏好',
        content: '雨伞是黑色的',
      );
      src.setMemoryProfile('language', 'zh-CN');
      src.putMemoryBlob(id: 'b1', turnId: 't1', content: 'DCP archived tool output');
      src.setTermStart(term: '2025-2026-2', startDate: '2026-03-02');
      src.replaceCoursesForTerm(
        term: '2025-2026-2',
        courses: const <CourseDraft>[
          CourseDraft(
            name: '高等数学',
            room: '教B-202',
            weekday: 2,
            startSection: 1,
            endSection: 2,
            weeks: <int>[1, 2, 3],
          ),
        ],
      );
      src.upsertCalendarEvent(
        const CalendarEventRecord(
          id: 'ev-1',
          title: '组会',
          startAt: '2026-03-10T14:00:00Z',
          endAt: '2026-03-10T15:30:00Z',
          location: '会议室A',
          uid: 'uid-ev-1@yunong',
        ),
      );

      final String encrypted1 = PersonalDatabaseBackup.exportEncrypted(
        src,
        passphrase: 'correct-horse-battery-staple',
        iterations: 2000,
      );
      final String encrypted2 = PersonalDatabaseBackup.exportEncrypted(
        src,
        passphrase: 'correct-horse-battery-staple',
        iterations: 2000,
      );
      expect(encrypted1, isNot(encrypted2), reason: 'fresh salt+nonce must randomize ciphertext');
      expect(encrypted1, isNot(contains('雨伞是黑色的')));
      expect(encrypted1, isNot(contains('高等数学')));

      final BackupRestoreSummary summary = PersonalDatabaseBackup.importEncrypted(
        dst,
        encryptedPayload: encrypted1,
        passphrase: 'correct-horse-battery-staple',
      );
      expect(summary.sessions, 1);
      expect(summary.turns, 1);
      expect(summary.turnEvents, 1);
      expect(summary.messages, 1);
      expect(summary.memoryItems, 1);
      expect(summary.memoryProfiles, 1);
      expect(summary.terms, 1);
      expect(summary.courses, 1);
      expect(summary.calendarEvents, 1);

      expect(dst.listSessions().single.title, '论文写作');
      expect(dst.getTermStart('2025-2026-2'), '2026-03-02');
      expect(dst.queryCourses(term: '2025-2026-2', week: 2).single.name, '高等数学');
      expect(dst.getMemoryProfile('language'), 'zh-CN');
      expect(dst.getMemoryBlob('b1'), 'DCP archived tool output');
      expect(dst.listCalendarEvents().single.uid, 'uid-ev-1@yunong');

      // FTS index is rebuilt automatically on import.
      expect(dst.searchPersonalFts('雨伞'), hasLength(1));
      expect(dst.searchPersonalFts('高数'), hasLength(1));
    });

    test('rejects wrong passphrase, tampered ciphertext, tampered header, and empty passphrase', () {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);
      db.insertMemoryItem(kind: 'note', title: '机密', content: '只属于我自己的笔记');

      expect(
        () => PersonalDatabaseBackup.exportEncrypted(db, passphrase: ''),
        throwsFormatException,
      );

      final String payload = PersonalDatabaseBackup.exportEncrypted(
        db,
        passphrase: 'right-pass',
        iterations: 2000,
      );

      // Wrong passphrase
      expect(
        () => PersonalDatabaseBackup.decryptSnapshot(
          encryptedPayload: payload,
          passphrase: 'wrong-pass',
        ),
        throwsFormatException,
      );

      // Tampered ciphertext byte
      final Map<String, dynamic> envelope =
          jsonDecode(payload) as Map<String, dynamic>;
      final List<int> cipherBytes = base64Decode(envelope['ciphertext'] as String);
      cipherBytes[0] ^= 0x01;
      final String tamperedCipher = jsonEncode(<String, dynamic>{
        ...envelope,
        'ciphertext': base64Encode(cipherBytes),
      });
      expect(
        () => PersonalDatabaseBackup.decryptSnapshot(
          encryptedPayload: tamperedCipher,
          passphrase: 'right-pass',
        ),
        throwsFormatException,
      );

      // Tampered iterations metadata (covered by MAC)
      final String tamperedIter = jsonEncode(<String, dynamic>{
        ...envelope,
        'iterations': 2001,
      });
      expect(
        () => PersonalDatabaseBackup.decryptSnapshot(
          encryptedPayload: tamperedIter,
          passphrase: 'right-pass',
        ),
        throwsFormatException,
      );

      // Corrupted JSON
      expect(
        () => PersonalDatabaseBackup.decryptSnapshot(
          encryptedPayload: 'not-json',
          passphrase: 'right-pass',
        ),
        throwsFormatException,
      );
    });
  });
}
