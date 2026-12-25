// `personal.db` 认证加密备份导出与导入（纯 Dart，基于 package:crypto + Random.secure）。
//
// 加密方案（Encrypt-then-MAC）：
// 1. KDF：RFC 2898 PBKDF2-HMAC-SHA256（16B 随机盐，默认 60,000 次迭代）派生 32B 主密钥；
// 2. 密钥分离：HMAC-SHA256(masterKey, domain) 分别派生独立的 encKey（32B）与 macKey（32B）；
// 3. 加密：GZIP 压缩 JSON 负载后，用 HMAC-SHA256(encKey, nonce || counter_be32) 流加密（CTR 模式）；
// 4. 认证：HMAC-SHA256(macKey, header || salt || nonce || ciphertext) 覆盖所有元数据与密文，
//    解密前恒定时间比对 MAC，口令错误或任意字节篡改均立即抛出 [FormatException]。

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import 'personal_database.dart';

/// 一次备份恢复后的统计结果。
class BackupRestoreSummary {
  const BackupRestoreSummary({
    required this.sessions,
    required this.turns,
    required this.turnEvents,
    required this.messages,
    required this.memoryItems,
    required this.memoryProfiles,
    required this.terms,
    required this.courses,
    required this.calendarEvents,
  });

  final int sessions;
  final int turns;
  final int turnEvents;
  final int messages;
  final int memoryItems;
  final int memoryProfiles;
  final int terms;
  final int courses;
  final int calendarEvents;
}

/// 认证加密备份工具。
class PersonalDatabaseBackup {
  PersonalDatabaseBackup._();

  static const int formatVersion = 1;
  static const int defaultIterations = 60000;
  static const int minIterations = 1000;
  static const int maxIterations = 1000000;
  static const int _saltLength = 16;
  static const int _nonceLength = 16;
  static const String _magic = 'YNBAK1';

  /// 将 [db] 中的个人数据导出为认证加密字符串（JSON 信封）。
  static String exportEncrypted(
    PersonalDatabase db, {
    required String passphrase,
    int iterations = defaultIterations,
    Random? random,
  }) {
    _validatePassphrase(passphrase);
    if (iterations < minIterations || iterations > maxIterations) {
      throw RangeError.range(iterations, minIterations, maxIterations, 'iterations');
    }

    final Map<String, dynamic> snapshot = _extractSnapshot(db);
    final List<int> rawJsonBytes = utf8.encode(jsonEncode(snapshot));
    final Uint8List compressed = Uint8List.fromList(gzip.encode(rawJsonBytes));

    final Random rng = random ?? Random.secure();
    final Uint8List salt = _randomBytes(rng, _saltLength);
    final Uint8List nonce = _randomBytes(rng, _nonceLength);

    final _DerivedKeys keys = _deriveKeys(
      passphrase: passphrase,
      salt: salt,
      iterations: iterations,
    );

    final Uint8List ciphertext = _xorKeystream(
      input: compressed,
      encKey: keys.encKey,
      nonce: nonce,
    );
    final Uint8List mac = _computeMac(
      macKey: keys.macKey,
      version: formatVersion,
      iterations: iterations,
      salt: salt,
      nonce: nonce,
      ciphertext: ciphertext,
    );

    return jsonEncode(<String, dynamic>{
      'magic': _magic,
      'version': formatVersion,
      'kdf': 'pbkdf2-hmac-sha256',
      'cipher': 'hmac-sha256-ctr+gzip',
      'iterations': iterations,
      'salt': base64Encode(salt),
      'nonce': base64Encode(nonce),
      'ciphertext': base64Encode(ciphertext),
      'mac': base64Encode(mac),
    });
  }

  /// 校验并解密备份载荷，将个人数据原子恢复到 [db]，随后重建 `personal_fts`。
  ///
  /// 若口令错误、信封格式损坏或密文/元数据被篡改，立即抛 [FormatException]。
  static BackupRestoreSummary importEncrypted(
    PersonalDatabase db, {
    required String encryptedPayload,
    required String passphrase,
    bool replaceExisting = true,
  }) {
    _validatePassphrase(passphrase);
    final Map<String, dynamic> snapshot = decryptSnapshot(
      encryptedPayload: encryptedPayload,
      passphrase: passphrase,
    );
    return _restoreSnapshot(db, snapshot, replaceExisting: replaceExisting);
  }

  /// 解密并校验备份信封，返回明文快照 JSON（不修改数据库，便于预览或迁移校验）。
  static Map<String, dynamic> decryptSnapshot({
    required String encryptedPayload,
    required String passphrase,
  }) {
    _validatePassphrase(passphrase);

    final Object? decodedEnvelope;
    try {
      decodedEnvelope = jsonDecode(encryptedPayload);
    } on FormatException {
      throw const FormatException('备份文件不是合法的 JSON 信封');
    }
    if (decodedEnvelope is! Map<String, dynamic>) {
      throw const FormatException('备份信封顶层结构不合法');
    }

    if (decodedEnvelope['magic'] != _magic) {
      throw const FormatException('未知的备份格式标识');
    }
    final int? version = (decodedEnvelope['version'] as num?)?.toInt();
    if (version != formatVersion) {
      throw FormatException('不支持的备份版本: $version');
    }
    final int? iterations = (decodedEnvelope['iterations'] as num?)?.toInt();
    if (iterations == null ||
        iterations < minIterations ||
        iterations > maxIterations) {
      throw const FormatException('备份迭代次数不合法');
    }

    final Uint8List salt = _decodeBase64Field(decodedEnvelope, 'salt', _saltLength);
    final Uint8List nonce = _decodeBase64Field(decodedEnvelope, 'nonce', _nonceLength);
    final Uint8List ciphertext = _decodeBase64Field(decodedEnvelope, 'ciphertext', null);
    final Uint8List expectedMac = _decodeBase64Field(decodedEnvelope, 'mac', 32);

    final _DerivedKeys keys = _deriveKeys(
      passphrase: passphrase,
      salt: salt,
      iterations: iterations,
    );
    final Uint8List actualMac = _computeMac(
      macKey: keys.macKey,
      version: version!,
      iterations: iterations,
      salt: salt,
      nonce: nonce,
      ciphertext: ciphertext,
    );

    if (!_constantTimeEquals(actualMac, expectedMac)) {
      throw const FormatException('备份校验失败：口令错误或数据已被篡改');
    }

    final Uint8List compressed = _xorKeystream(
      input: ciphertext,
      encKey: keys.encKey,
      nonce: nonce,
    );

    final List<int> rawBytes;
    try {
      rawBytes = gzip.decode(compressed);
    } on Object {
      throw const FormatException('备份解压失败：数据已损坏');
    }

    final Object? snapshot;
    try {
      snapshot = jsonDecode(utf8.decode(rawBytes));
    } on Object {
      throw const FormatException('备份明文 JSON 解析失败');
    }
    if (snapshot is! Map<String, dynamic>) {
      throw const FormatException('备份快照结构不合法');
    }
    return snapshot;
  }

  static void _validatePassphrase(String passphrase) {
    if (passphrase.isEmpty) {
      throw const FormatException('备份口令不能为空');
    }
  }

  static Uint8List _decodeBase64Field(
    Map<String, dynamic> map,
    String key,
    int? expectedLength,
  ) {
    final Object? raw = map[key];
    if (raw is! String || raw.isEmpty) {
      throw FormatException('备份缺少字段: $key');
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(raw);
    } on FormatException {
      throw FormatException('备份字段 Base64 损坏: $key');
    }
    if (expectedLength != null && bytes.length != expectedLength) {
      throw FormatException('备份字段长度异常: $key');
    }
    return bytes;
  }

  static Map<String, dynamic> _extractSnapshot(PersonalDatabase db) {
    final Database raw = db.raw;
    List<Map<String, dynamic>> dumpTable(String sql) {
      final ResultSet rs = raw.select(sql);
      return rs
          .map(
            (Row row) => <String, dynamic>{
              for (final String col in rs.columnNames) col: row[col],
            },
          )
          .toList(growable: false);
    }

    return <String, dynamic>{
      'schema_version': db.schemaVersion,
      'exported_at': DateTime.now().toUtc().toIso8601String(),
      'sessions': dumpTable(
        'SELECT id, title, created_at, updated_at FROM sessions ORDER BY created_at ASC;',
      ),
      'turns': dumpTable(
        'SELECT id, session_id, user_text, status, model, protocol, created_at, updated_at FROM turns ORDER BY created_at ASC;',
      ),
      'turn_events': dumpTable(
        'SELECT turn_id, seq, kind, payload_json, created_at FROM turn_events ORDER BY turn_id ASC, seq ASC;',
      ),
      'messages': dumpTable(
        'SELECT id, session_id, turn_id, role, content, created_at FROM messages ORDER BY id ASC;',
      ),
      'memory_events': dumpTable(
        'SELECT id, kind, payload_json, created_at FROM memory_events ORDER BY id ASC;',
      ),
      'memory_items': dumpTable(
        'SELECT id, kind, title, content, tags, source, confidence, expires_at, created_at, updated_at FROM memory_items ORDER BY id ASC;',
      ),
      'memory_profiles': dumpTable(
        'SELECT key, value, updated_at FROM memory_profiles ORDER BY key ASC;',
      ),
      'memory_blobs': dumpTable(
        'SELECT id, turn_id, content, created_at FROM memory_blobs ORDER BY id ASC;',
      ),
      'terms': dumpTable(
        'SELECT term, start_date, updated_at FROM terms ORDER BY term ASC;',
      ),
      'courses': dumpTable(
        'SELECT id, term, name, teacher, room, weekday, start_section, end_section, weeks_json, raw_weeks, note FROM courses ORDER BY id ASC;',
      ),
      'calendar_events': dumpTable(
        'SELECT id, title, start_at, end_at, location, note, uid, updated_at FROM calendar_events ORDER BY start_at ASC;',
      ),
    };
  }

  static BackupRestoreSummary _restoreSnapshot(
    PersonalDatabase db,
    Map<String, dynamic> snapshot, {
    required bool replaceExisting,
  }) {
    List<Map<String, dynamic>> readRows(String key) {
      final Object? raw = snapshot[key];
      if (raw == null) {
        return const <Map<String, dynamic>>[];
      }
      if (raw is! List<dynamic>) {
        throw FormatException('备份表格式不合法: $key');
      }
      return raw.whereType<Map<String, dynamic>>().toList(growable: false);
    }

    final List<Map<String, dynamic>> sessions = readRows('sessions');
    final List<Map<String, dynamic>> turns = readRows('turns');
    final List<Map<String, dynamic>> turnEvents = readRows('turn_events');
    final List<Map<String, dynamic>> messages = readRows('messages');
    final List<Map<String, dynamic>> memoryEvents = readRows('memory_events');
    final List<Map<String, dynamic>> memoryItems = readRows('memory_items');
    final List<Map<String, dynamic>> memoryProfiles = readRows('memory_profiles');
    final List<Map<String, dynamic>> memoryBlobs = readRows('memory_blobs');
    final List<Map<String, dynamic>> terms = readRows('terms');
    final List<Map<String, dynamic>> courses = readRows('courses');
    final List<Map<String, dynamic>> calendarEvents = readRows('calendar_events');

    return db.transaction<BackupRestoreSummary>(() {
      final Database raw = db.raw;
      if (replaceExisting) {
        raw.execute('DELETE FROM turn_events;');
        raw.execute('DELETE FROM messages;');
        raw.execute('DELETE FROM turns;');
        raw.execute('DELETE FROM sessions;');
        raw.execute('DELETE FROM memory_events;');
        raw.execute('DELETE FROM memory_items;');
        raw.execute('DELETE FROM memory_profiles;');
        raw.execute('DELETE FROM memory_blobs;');
        raw.execute('DELETE FROM courses;');
        raw.execute('DELETE FROM terms;');
        raw.execute('DELETE FROM calendar_events;');
        raw.execute('DELETE FROM personal_fts;');
      }

      for (final Map<String, dynamic> row in sessions) {
        raw.execute(
          '''
INSERT OR REPLACE INTO sessions (id, title, created_at, updated_at)
VALUES (?, ?, ?, ?);
''',
          <Object?>[
            row['id'] as String,
            (row['title'] as String?) ?? '',
            row['created_at'] as String,
            row['updated_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in turns) {
        raw.execute(
          '''
INSERT OR REPLACE INTO turns (id, session_id, user_text, status, model, protocol, created_at, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?);
''',
          <Object?>[
            row['id'] as String,
            row['session_id'] as String,
            (row['user_text'] as String?) ?? '',
            (row['status'] as String?) ?? 'done',
            (row['model'] as String?) ?? '',
            (row['protocol'] as String?) ?? '',
            row['created_at'] as String,
            row['updated_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in turnEvents) {
        raw.execute(
          '''
INSERT OR REPLACE INTO turn_events (turn_id, seq, kind, payload_json, created_at)
VALUES (?, ?, ?, ?, ?);
''',
          <Object?>[
            row['turn_id'] as String,
            (row['seq'] as num).toInt(),
            row['kind'] as String,
            (row['payload_json'] as String?) ?? '{}',
            row['created_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in messages) {
        raw.execute(
          '''
INSERT OR REPLACE INTO messages (id, session_id, turn_id, role, content, created_at)
VALUES (?, ?, ?, ?, ?, ?);
''',
          <Object?>[
            (row['id'] as num?)?.toInt(),
            row['session_id'] as String,
            row['turn_id'] as String?,
            row['role'] as String,
            (row['content'] as String?) ?? '',
            row['created_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in memoryEvents) {
        raw.execute(
          '''
INSERT OR REPLACE INTO memory_events (id, kind, payload_json, created_at)
VALUES (?, ?, ?, ?);
''',
          <Object?>[
            (row['id'] as num?)?.toInt(),
            row['kind'] as String,
            (row['payload_json'] as String?) ?? '{}',
            row['created_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in memoryItems) {
        raw.execute(
          '''
INSERT OR REPLACE INTO memory_items
  (id, kind, title, content, tags, source, confidence, expires_at, created_at, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
''',
          <Object?>[
            (row['id'] as num?)?.toInt(),
            row['kind'] as String,
            (row['title'] as String?) ?? '',
            (row['content'] as String?) ?? '',
            (row['tags'] as String?) ?? '',
            (row['source'] as String?) ?? 'user',
            (row['confidence'] as num?)?.toDouble() ?? 1.0,
            (row['expires_at'] as num?)?.toInt(),
            row['created_at'] as String,
            row['updated_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in memoryProfiles) {
        raw.execute(
          '''
INSERT OR REPLACE INTO memory_profiles (key, value, updated_at)
VALUES (?, ?, ?);
''',
          <Object?>[
            row['key'] as String,
            (row['value'] as String?) ?? '',
            row['updated_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in memoryBlobs) {
        raw.execute(
          '''
INSERT OR REPLACE INTO memory_blobs (id, turn_id, content, created_at)
VALUES (?, ?, ?, ?);
''',
          <Object?>[
            row['id'] as String,
            row['turn_id'] as String?,
            (row['content'] as String?) ?? '',
            row['created_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in terms) {
        final String startDate = (row['start_date'] as String?) ?? '';
        if (startDate.isNotEmpty && !isValidIsoDate(startDate)) {
          throw FormatException('备份中包含非法开学日: $startDate');
        }
        raw.execute(
          '''
INSERT OR REPLACE INTO terms (term, start_date, updated_at)
VALUES (?, ?, ?);
''',
          <Object?>[
            row['term'] as String,
            startDate,
            row['updated_at'] as String,
          ],
        );
      }

      for (final Map<String, dynamic> row in courses) {
        raw.execute(
          '''
INSERT OR REPLACE INTO courses
  (id, term, name, teacher, room, weekday, start_section, end_section, weeks_json, raw_weeks, note)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
''',
          <Object?>[
            (row['id'] as num?)?.toInt(),
            row['term'] as String,
            row['name'] as String,
            (row['teacher'] as String?) ?? '',
            (row['room'] as String?) ?? '',
            (row['weekday'] as num).toInt(),
            (row['start_section'] as num).toInt(),
            (row['end_section'] as num).toInt(),
            (row['weeks_json'] as String?) ?? '[]',
            (row['raw_weeks'] as String?) ?? '',
            (row['note'] as String?) ?? '',
          ],
        );
      }

      for (final Map<String, dynamic> row in calendarEvents) {
        raw.execute(
          '''
INSERT OR REPLACE INTO calendar_events
  (id, title, start_at, end_at, location, note, uid, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?);
''',
          <Object?>[
            row['id'] as String,
            row['title'] as String,
            row['start_at'] as String,
            row['end_at'] as String,
            (row['location'] as String?) ?? '',
            (row['note'] as String?) ?? '',
            row['uid'] as String,
            (row['updated_at'] as String?) ?? '',
          ],
        );
      }

      db.rebuildPersonalFts();

      return BackupRestoreSummary(
        sessions: sessions.length,
        turns: turns.length,
        turnEvents: turnEvents.length,
        messages: messages.length,
        memoryItems: memoryItems.length,
        memoryProfiles: memoryProfiles.length,
        terms: terms.length,
        courses: courses.length,
        calendarEvents: calendarEvents.length,
      );
    });
  }

  static Uint8List _randomBytes(Random rng, int length) {
    final Uint8List out = Uint8List(length);
    for (int i = 0; i < length; i++) {
      out[i] = rng.nextInt(256);
    }
    return out;
  }

  static _DerivedKeys _deriveKeys({
    required String passphrase,
    required Uint8List salt,
    required int iterations,
  }) {
    final Uint8List masterKey = _pbkdf2HmacSha256(
      password: Uint8List.fromList(utf8.encode(passphrase)),
      salt: salt,
      iterations: iterations,
      keyLength: 32,
    );
    final Hmac kdfHmac = Hmac(sha256, masterKey);
    final Uint8List encKey =
        Uint8List.fromList(kdfHmac.convert(utf8.encode('yunong-backup-enc-v1')).bytes);
    final Uint8List macKey =
        Uint8List.fromList(kdfHmac.convert(utf8.encode('yunong-backup-mac-v1')).bytes);
    return _DerivedKeys(encKey: encKey, macKey: macKey);
  }

  /// 标准 RFC 2898 PBKDF2-HMAC-SHA256。
  static Uint8List _pbkdf2HmacSha256({
    required Uint8List password,
    required Uint8List salt,
    required int iterations,
    required int keyLength,
  }) {
    final Hmac hmac = Hmac(sha256, password);
    const int hashLen = 32;
    final int blockCount = (keyLength + hashLen - 1) ~/ hashLen;
    final Uint8List output = Uint8List(blockCount * hashLen);
    final Uint8List saltWithIndex = Uint8List(salt.length + 4)
      ..setRange(0, salt.length, salt);

    for (int blockIndex = 1; blockIndex <= blockCount; blockIndex++) {
      saltWithIndex[salt.length] = (blockIndex >> 24) & 0xff;
      saltWithIndex[salt.length + 1] = (blockIndex >> 16) & 0xff;
      saltWithIndex[salt.length + 2] = (blockIndex >> 8) & 0xff;
      saltWithIndex[salt.length + 3] = blockIndex & 0xff;

      List<int> u = hmac.convert(saltWithIndex).bytes;
      final Uint8List t = Uint8List.fromList(u);
      for (int i = 1; i < iterations; i++) {
        u = hmac.convert(u).bytes;
        for (int j = 0; j < hashLen; j++) {
          t[j] ^= u[j];
        }
      }
      output.setRange((blockIndex - 1) * hashLen, blockIndex * hashLen, t);
    }
    return Uint8List.sublistView(output, 0, keyLength);
  }

  static Uint8List _xorKeystream({
    required Uint8List input,
    required Uint8List encKey,
    required Uint8List nonce,
  }) {
    final Hmac prf = Hmac(sha256, encKey);
    final Uint8List out = Uint8List(input.length);
    final Uint8List counterInput = Uint8List(nonce.length + 4)
      ..setRange(0, nonce.length, nonce);

    int offset = 0;
    int counter = 0;
    while (offset < input.length) {
      counterInput[nonce.length] = (counter >> 24) & 0xff;
      counterInput[nonce.length + 1] = (counter >> 16) & 0xff;
      counterInput[nonce.length + 2] = (counter >> 8) & 0xff;
      counterInput[nonce.length + 3] = counter & 0xff;

      final List<int> block = prf.convert(counterInput).bytes;
      final int remaining = input.length - offset;
      final int chunk = remaining < block.length ? remaining : block.length;
      for (int i = 0; i < chunk; i++) {
        out[offset + i] = input[offset + i] ^ block[i];
      }
      offset += chunk;
      counter += 1;
    }
    return out;
  }

  static Uint8List _computeMac({
    required Uint8List macKey,
    required int version,
    required int iterations,
    required Uint8List salt,
    required Uint8List nonce,
    required Uint8List ciphertext,
  }) {
    final BytesBuilder builder = BytesBuilder(copy: false)
      ..add(utf8.encode(_magic))
      ..add(_uint32Be(version))
      ..add(_uint32Be(iterations))
      ..add(salt)
      ..add(nonce)
      ..add(ciphertext);
    return Uint8List.fromList(Hmac(sha256, macKey).convert(builder.takeBytes()).bytes);
  }

  static Uint8List _uint32Be(int value) => Uint8List.fromList(<int>[
        (value >> 24) & 0xff,
        (value >> 16) & 0xff,
        (value >> 8) & 0xff,
        value & 0xff,
      ]);

  static bool _constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) {
      return false;
    }
    int diff = 0;
    for (int i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

class _DerivedKeys {
  const _DerivedKeys({required this.encKey, required this.macKey});

  final Uint8List encKey;
  final Uint8List macKey;
}
