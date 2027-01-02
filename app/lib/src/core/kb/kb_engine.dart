// Encrypted Commercial Knowledge Pack Engine (`kb_<pack_id>.enc.db`).
//
// Security invariants:
// 1. ZERO plaintext knowledge entries are ever written to disk — only `YNKB1`
//    AES-256-GCM encrypted envelopes are persisted atomically (tmp + rename).
// 2. Installed pack metadata is stored in `PersonalDatabase` (`installed_kb_packs`)
//    with ZERO DEK material.
// 3. Time-limited DEK leases are persisted ONLY in `SecureStorageClient`
//    (Windows DPAPI / Android KeyStore / InMemorySecureStorageClient in tests).
// 4. Every search re-checks lease expiration; expired leases immediately auto-lock,
//    wipe in-memory SQLite FTS5 databases, zero cached DEKs, and throw `LEASE_EXPIRED`.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import '../db/personal_database.dart';
import '../secrets/secure_secret_backend.dart';
import 'kb_crypto.dart';
import 'kb_models.dart';

class _UnlockedPack {
  _UnlockedPack({
    required this.packId,
    required this.version,
    required this.keyVersion,
    required this.signature,
    required this.title,
    required this.lease,
    required this.db,
    required this.entries,
  });

  final String packId;
  final int version;
  final int keyVersion;
  final String signature;
  final String title;
  final KbLease lease;
  final Database db;
  final Map<String, KbEntry> entries;

  void wipeAndClose() {
    entries.clear();
    db.close();
  }
}

/// Manages local encrypted commercial knowledge packs, leases, and in-memory FTS5 search.
class KbPackEngine {
  KbPackEngine({
    required PersonalDatabase personalDb,
    required SecureStorageClient secureStorage,
    required String kbDir,
    DateTime Function()? clock,
    KbCrypto? crypto,
  })  : _personalDb = personalDb,
        _secureStorage = secureStorage,
        _kbDir = kbDir,
        _clock = clock ?? (() => DateTime.now().toUtc()),
        _crypto = crypto ?? KbCrypto();

  static const int packSchemaVersion = 1;
  static const String _leaseKeyPrefix = 'kb.lease.';
  static final RegExp _packIdPattern = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$');

  final PersonalDatabase _personalDb;
  final SecureStorageClient _secureStorage;
  final String _kbDir;
  final DateTime Function() _clock;
  final KbCrypto _crypto;

  final Map<String, _UnlockedPack> _unlocked = <String, _UnlockedPack>{};
  final Set<String> _signatureInvalidPacks = <String>{};

  String _validatePackId(String packId) {
    final String trimmed = packId.trim();
    if (!_packIdPattern.hasMatch(trimmed)) {
      throw KbException('BAD_INPUT', 'Invalid pack_id: $packId');
    }
    return trimmed;
  }

  /// Returns the on-disk encrypted pack path `<kbDir>/kb_<packId>.enc.db`.
  String packFilePath(String packId) {
    final String id = _validatePackId(packId);
    return <String>[_kbDir, 'kb_$id.enc.db'].join(Platform.pathSeparator);
  }

  String _leaseStorageKey(String packId) => '$_leaseKeyPrefix$packId';

  /// Returns the currently installed integer version for [packId], or `0` if not installed.
  int installedVersion(String packId) {
    final String id = _validatePackId(packId);
    final ResultSet rs = _personalDb.raw.select(
      'SELECT version FROM installed_kb_packs WHERE pack_id = ?;',
      <Object?>[id],
    );
    if (rs.isEmpty) {
      return 0;
    }
    return int.tryParse((rs.first['version'] as String?) ?? '') ?? 0;
  }

  /// Lists all installed pack records from `personal.db` (`installed_kb_packs`).
  List<InstalledKbPackRecord> listInstalledPacks() {
    final ResultSet rs = _personalDb.raw.select('''
SELECT pack_id, version, title, file_path, signature, last_synced_at
FROM installed_kb_packs
ORDER BY pack_id ASC;
''');
    return rs
        .map(
          (Row row) => InstalledKbPackRecord(
            packId: row['pack_id'] as String,
            version: int.tryParse((row['version'] as String?) ?? '') ?? 0,
            title: (row['title'] as String?) ?? '',
            filePath: (row['file_path'] as String?) ?? '',
            signature: (row['signature'] as String?) ?? '',
            lastSyncedAt: (row['last_synced_at'] as String?) ?? '',
          ),
        )
        .toList(growable: false);
  }

  /// Inspects the current lifecycle state of [packId].
  Future<KbPackState> stateOf(String packId) async {
    final String id = _validatePackId(packId);
    if (_signatureInvalidPacks.contains(id)) {
      return KbPackState.signatureInvalid;
    }

    final _UnlockedPack? unlocked = _unlocked[id];
    if (unlocked != null) {
      if (unlocked.lease.isExpiredAt(_clock())) {
        await lock(id);
        return KbPackState.expired;
      }
      return KbPackState.unlocked;
    }

    final bool installed =
        installedVersion(id) > 0 || File(packFilePath(id)).existsSync();
    if (!installed) {
      return KbPackState.uninstalled;
    }

    final KbLease? storedLease = await loadStoredLease(id);
    if (storedLease != null && storedLease.isExpiredAt(_clock())) {
      return KbPackState.expired;
    }
    return KbPackState.locked;
  }

  /// Loads a persisted [KbLease] for [packId] from [SecureStorageClient], if present.
  Future<KbLease?> loadStoredLease(String packId) async {
    final String id = _validatePackId(packId);
    final String? raw = await _secureStorage.read(key: _leaseStorageKey(id));
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      return KbLease.fromJson(decoded);
    } on Object {
      return null;
    }
  }

  Future<void> _saveLease(KbLease lease) async {
    await _secureStorage.write(
      key: _leaseStorageKey(lease.packId),
      value: jsonEncode(lease.toJson()),
    );
  }

  /// Verifies a signed incremental diff, merges entries + tombstones, atomically
  /// writes the AES-256-GCM `.enc.db` file, updates `installed_kb_packs` (no DEK),
  /// stores the lease in [SecureStorageClient], and refreshes the in-memory FTS5 index.
  Future<int> applySignedDiff(
    KbDiffPayload diff, {
    required KbLease lease,
    String? pinnedPubkeyB64,
    String packTitle = '',
  }) async {
    final String id = _validatePackId(diff.packId);
    if (lease.packId != id) {
      throw const KbException('BAD_INPUT', 'Lease pack_id does not match diff pack_id');
    }

    // 1. Verify Ed25519 signature BEFORE decrypting or mutating state.
    final bool validSig = await _crypto.verifyDiffSignature(
      diff,
      pinnedPubkeyB64: pinnedPubkeyB64,
    );
    if (!validSig) {
      _signatureInvalidPacks.add(id);
      throw const KbException(
        'SIGNATURE_INVALID',
        'KB diff Ed25519 signature verification failed',
      );
    }

    // 2. Verify lease is not expired.
    final DateTime now = _clock();
    if (lease.isExpiredAt(now)) {
      await lock(id);
      throw const KbException('LEASE_EXPIRED', 'KB lease has expired');
    }
    final Uint8List newDek = lease.decodeDek();

    // 3. Load existing entries (if already installed) so incremental diffs merge cleanly.
    final Map<String, KbEntry> mergedEntries = <String, KbEntry>{};
    String effectiveTitle = packTitle.trim();

    final _UnlockedPack? existingUnlocked = _unlocked[id];
    if (existingUnlocked != null) {
      mergedEntries.addAll(existingUnlocked.entries);
      if (effectiveTitle.isEmpty) {
        effectiveTitle = existingUnlocked.title;
      }
    } else {
      final File existingFile = File(packFilePath(id));
      if (existingFile.existsSync()) {
        final KbLease? previousLease = await loadStoredLease(id);
        final Uint8List? readDek = await _resolveReadDekForExistingPack(
          file: existingFile,
          packId: id,
          preferredDek: newDek,
          previousLease: previousLease,
        );
        if (readDek == null) {
          newDek.fillRange(0, newDek.length, 0);
          throw const KbException(
            'DECRYPT_FAILED',
            'Unable to decrypt existing encrypted pack for incremental merge',
          );
        }
        try {
          final _PackDocument existingDoc = await _decryptFileToDocument(
            file: existingFile,
            packId: id,
            dek: readDek,
          );
          for (final KbEntry e in existingDoc.entries) {
            if (!e.deleted) {
              mergedEntries[e.entryId] = e;
            }
          }
          if (effectiveTitle.isEmpty) {
            effectiveTitle = existingDoc.title;
          }
        } finally {
          if (!identical(readDek, newDek)) {
            readDek.fillRange(0, readDek.length, 0);
          }
        }
      }
    }

    // 4. Apply incremental diff entries in canonical (version ASC, entryId ASC) order.
    final List<KbEntry> orderedDiff = List<KbEntry>.of(diff.entries)
      ..sort((KbEntry a, KbEntry b) {
        final int byVersion = a.version.compareTo(b.version);
        if (byVersion != 0) {
          return byVersion;
        }
        return compareUtf8Bytes(a.entryId, b.entryId);
      });

    for (final KbEntry entry in orderedDiff) {
      if (entry.deleted) {
        mergedEntries.remove(entry.entryId);
      } else {
        mergedEntries[entry.entryId] = entry;
      }
    }

    final String syncedAtIso = now.toUtc().toIso8601String();
    final _PackDocument nextDoc = _PackDocument(
      packId: id,
      version: diff.latestVersion,
      schemaVer: packSchemaVersion,
      keyVersion: lease.keyVersion > 0 ? lease.keyVersion : diff.keyVersion,
      title: effectiveTitle,
      signature: diff.signature,
      updatedAt: syncedAtIso,
      entries: mergedEntries.values.toList(growable: false),
    );

    // 5. Serialize, compress, AES-256-GCM encrypt, and write atomically (tmp + rename).
    final Uint8List compressedPlaintext =
        Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(nextDoc.toJson()))));
    final Uint8List encryptedEnvelope;
    try {
      encryptedEnvelope = await _crypto.encryptPackPayload(
        compressedPlaintext,
        newDek,
        packId: id,
      );
    } finally {
      // Zero raw DEK material immediately once encryption completes (never retain in RAM).
      newDek.fillRange(0, newDek.length, 0);
    }
    final String targetPath = packFilePath(id);
    await _atomicWriteBytes(targetPath, encryptedEnvelope);

    // 6. Persist lease ONLY to SecureStorageClient, metadata ONLY to personal.db (no DEK).
    await _saveLease(lease);
    _upsertInstalledMeta(
      packId: id,
      version: nextDoc.version,
      title: effectiveTitle,
      filePath: targetPath,
      signature: diff.signature,
      lastSyncedAt: syncedAtIso,
    );

    // 7. Refresh in-memory SQLite + FTS5 index.
    _signatureInvalidPacks.remove(id);
    final Database memDb = _buildInMemoryFtsDb(nextDoc);
    final _UnlockedPack? prev = _unlocked.remove(id);
    prev?.wipeAndClose();
    _unlocked[id] = _UnlockedPack(
      packId: id,
      version: nextDoc.version,
      keyVersion: nextDoc.keyVersion,
      signature: nextDoc.signature,
      title: nextDoc.title,
      lease: lease,
      db: memDb,
      entries: mergedEntries,
    );

    return mergedEntries.length;
  }

  /// Decrypts an installed `.enc.db` pack into an in-memory SQLite + FTS5 index.
  Future<void> unlock(String packId, {KbLease? lease}) async {
    final String id = _validatePackId(packId);
    final KbLease? effectiveLease = lease ?? await loadStoredLease(id);
    if (effectiveLease == null) {
      throw KbException('PACK_LOCKED', 'No active lease stored for pack $id');
    }
    if (effectiveLease.packId != id) {
      throw const KbException('BAD_INPUT', 'Lease pack_id does not match requested pack');
    }
    if (effectiveLease.isExpiredAt(_clock())) {
      await lock(id);
      throw KbException('LEASE_EXPIRED', 'Lease expired for pack $id');
    }

    final File file = File(packFilePath(id));
    if (!file.existsSync()) {
      throw KbException('PACK_NOT_FOUND', 'Encrypted pack file missing for $id');
    }

    final Uint8List dek = effectiveLease.decodeDek();
    final _PackDocument doc;
    try {
      doc = await _decryptFileToDocument(file: file, packId: id, dek: dek);
    } finally {
      // Zero raw DEK immediately after decryption so it never lingers in RAM.
      dek.fillRange(0, dek.length, 0);
    }

    if (lease != null) {
      await _saveLease(lease);
    }

    final Map<String, KbEntry> activeMap = <String, KbEntry>{
      for (final KbEntry entry in doc.entries)
        if (!entry.deleted) entry.entryId: entry,
    };
    final Database memDb = _buildInMemoryFtsDb(doc);
    final _UnlockedPack? prev = _unlocked.remove(id);
    prev?.wipeAndClose();
    _unlocked[id] = _UnlockedPack(
      packId: id,
      version: doc.version,
      keyVersion: doc.keyVersion,
      signature: doc.signature,
      title: doc.title,
      lease: effectiveLease,
      db: memDb,
      entries: activeMap,
    );
  }

  /// Searches a single unlocked pack using in-memory SQLite FTS5 + CJK fallback.
  ///
  /// Re-checks lease expiration before EVERY search.
  Future<List<KbSearchHit>> search(
    String packId,
    String query, {
    int limit = 8,
  }) async {
    final String id = _validatePackId(packId);
    final _UnlockedPack? pack = _unlocked[id];
    if (pack == null) {
      final KbLease? stored = await loadStoredLease(id);
      if (stored != null && stored.isExpiredAt(_clock())) {
        throw KbException('LEASE_EXPIRED', 'Lease expired for pack $id');
      }
      throw KbException('PACK_LOCKED', 'Pack $id is locked');
    }

    if (pack.lease.isExpiredAt(_clock())) {
      await lock(id);
      throw KbException('LEASE_EXPIRED', 'Lease expired for pack $id');
    }

    final String trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) {
      return const <KbSearchHit>[];
    }

    return _searchInMemoryDb(
      packId: id,
      db: pack.db,
      query: trimmed,
      limit: limit,
    );
  }

  /// Searches across all currently unlocked packs, auto-locking any expired packs.
  Future<List<KbSearchHit>> searchAllUnlocked(
    String query, {
    int limit = 8,
  }) async {
    final String trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) {
      return const <KbSearchHit>[];
    }

    final List<String> packIds = _unlocked.keys.toList(growable: false);
    if (packIds.isEmpty) {
      return const <KbSearchHit>[];
    }

    final List<KbSearchHit> merged = <KbSearchHit>[];
    int expiredCount = 0;

    for (final String id in packIds) {
      try {
        final List<KbSearchHit> hits = await search(id, trimmed, limit: limit);
        merged.addAll(hits);
      } on KbException catch (err) {
        if (err.code == 'LEASE_EXPIRED') {
          expiredCount += 1;
          continue;
        }
        rethrow;
      }
    }

    if (merged.isEmpty && expiredCount == packIds.length) {
      throw const KbException('LEASE_EXPIRED', 'All unlocked KB leases have expired');
    }

    merged.sort((KbSearchHit a, KbSearchHit b) {
      final int byScore = b.score.compareTo(a.score);
      if (byScore != 0) {
        return byScore;
      }
      return compareUtf8Bytes(a.entryId, b.entryId);
    });
    return merged.take(limit).toList(growable: false);
  }

  /// Locks [packId], wiping its in-memory SQLite DB and cached DEK.
  ///
  /// When [revokeLease] is true, also deletes the persisted lease from [SecureStorageClient].
  Future<void> lock(String packId, {bool revokeLease = false}) async {
    final String id = _validatePackId(packId);
    final _UnlockedPack? existing = _unlocked.remove(id);
    existing?.wipeAndClose();
    if (revokeLease) {
      await _secureStorage.delete(key: _leaseStorageKey(id));
    }
  }

  /// Locks all unlocked packs (and optionally revokes all persisted leases).
  Future<void> lockAll({bool revokeLeases = false}) async {
    final Set<String> allIds = <String>{
      ..._unlocked.keys,
      if (revokeLeases)
        ...listInstalledPacks().map((InstalledKbPackRecord r) => r.packId),
    };
    for (final String id in allIds) {
      await lock(id, revokeLease: revokeLeases);
    }
  }

  /// Closes and wipes all in-memory SQLite databases and cached DEKs.
  void dispose() {
    final List<_UnlockedPack> active = _unlocked.values.toList(growable: false);
    _unlocked.clear();
    for (final _UnlockedPack pack in active) {
      pack.wipeAndClose();
    }
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  Future<Uint8List?> _resolveReadDekForExistingPack({
    required File file,
    required String packId,
    required Uint8List preferredDek,
    required KbLease? previousLease,
  }) async {
    final Uint8List envelope = await file.readAsBytes();
    try {
      await _crypto.decryptPackPayload(envelope, preferredDek, packId: packId);
      return preferredDek;
    } on KbException {
      if (previousLease == null) {
        return null;
      }
      final Uint8List prevDek = previousLease.decodeDek();
      try {
        await _crypto.decryptPackPayload(envelope, prevDek, packId: packId);
        return prevDek;
      } on KbException {
        prevDek.fillRange(0, prevDek.length, 0);
        return null;
      }
    }
  }

  Future<_PackDocument> _decryptFileToDocument({
    required File file,
    required String packId,
    required Uint8List dek,
  }) async {
    final Uint8List envelope = await file.readAsBytes();
    final Uint8List compressed =
        await _crypto.decryptPackPayload(envelope, dek, packId: packId);
    final List<int> rawJsonBytes;
    try {
      rawJsonBytes = gzip.decode(compressed);
    } on Object {
      throw const KbException('DECRYPT_FAILED', 'Decrypted pack payload failed gzip decode');
    }
    try {
      final Object? decoded = jsonDecode(utf8.decode(rawJsonBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const KbException('DECRYPT_FAILED', 'Decrypted pack JSON is not an object');
      }
      return _PackDocument.fromJson(decoded);
    } on KbException {
      rethrow;
    } on Object catch (err) {
      throw KbException('DECRYPT_FAILED', 'Decrypted pack JSON parse failed: $err');
    }
  }

  Future<void> _atomicWriteBytes(String targetPath, Uint8List bytes) async {
    final File target = File(targetPath);
    if (!target.parent.existsSync()) {
      await target.parent.create(recursive: true);
    }
    final File tmp = File(
      '$targetPath.tmp.${DateTime.now().microsecondsSinceEpoch}',
    );
    await tmp.writeAsBytes(bytes, flush: true);
    try {
      if (target.existsSync()) {
        await target.delete();
      }
      await tmp.rename(targetPath);
    } on Object {
      if (tmp.existsSync()) {
        await tmp.delete();
      }
      rethrow;
    }
  }

  void _upsertInstalledMeta({
    required String packId,
    required int version,
    required String title,
    required String filePath,
    required String signature,
    required String lastSyncedAt,
  }) {
    _personalDb.raw.execute(
      '''
INSERT INTO installed_kb_packs (pack_id, version, title, file_path, signature, last_synced_at)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(pack_id) DO UPDATE SET
  version = excluded.version,
  title = CASE WHEN excluded.title != '' THEN excluded.title ELSE installed_kb_packs.title END,
  file_path = excluded.file_path,
  signature = excluded.signature,
  last_synced_at = excluded.last_synced_at;
''',
      <Object?>[packId, '$version', title, filePath, signature, lastSyncedAt],
    );
  }

  Database _buildInMemoryFtsDb(_PackDocument doc) {
    final Database db = sqlite3.openInMemory();
    try {
      db.execute('''
CREATE TABLE kb_meta (
  pack_id TEXT PRIMARY KEY,
  version INTEGER NOT NULL,
  schema_ver INTEGER NOT NULL,
  key_version INTEGER NOT NULL,
  updated_at TEXT NOT NULL,
  signature TEXT NOT NULL
);
''');
      db.execute('''
CREATE TABLE kb_entries (
  id TEXT PRIMARY KEY,
  version INTEGER NOT NULL,
  category TEXT NOT NULL,
  title TEXT NOT NULL,
  content TEXT NOT NULL,
  source_ref TEXT NOT NULL,
  tags TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted INTEGER NOT NULL DEFAULT 0
);
''');
      db.execute('''
CREATE VIRTUAL TABLE kb_fts USING fts5(
  entry_id UNINDEXED,
  title,
  content,
  tags,
  tokenize='unicode61'
);
''');

      db.execute(
        '''
INSERT INTO kb_meta (pack_id, version, schema_ver, key_version, updated_at, signature)
VALUES (?, ?, ?, ?, ?, ?);
''',
        <Object?>[
          doc.packId,
          doc.version,
          doc.schemaVer,
          doc.keyVersion,
          doc.updatedAt,
          doc.signature,
        ],
      );

      final PreparedStatement insertEntry = db.prepare('''
INSERT INTO kb_entries (id, version, category, title, content, source_ref, tags, updated_at, deleted)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
''');
      final PreparedStatement insertFts = db.prepare('''
INSERT INTO kb_fts (entry_id, title, content, tags)
VALUES (?, ?, ?, ?);
''');
      try {
        for (final KbEntry entry in doc.entries) {
          if (entry.deleted) {
            continue;
          }
          insertEntry.execute(<Object?>[
            entry.entryId,
            entry.version,
            entry.category,
            entry.title,
            entry.content,
            entry.sourceRef,
            entry.tags,
            entry.updatedAt,
            0,
          ]);
          insertFts.execute(<Object?>[
            entry.entryId,
            entry.title,
            entry.content,
            entry.tags,
          ]);
        }
      } finally {
        insertEntry.close();
        insertFts.close();
      }
      return db;
    } on Object {
      db.close();
      rethrow;
    }
  }

  List<KbSearchHit> _searchInMemoryDb({
    required String packId,
    required Database db,
    required String query,
    required int limit,
  }) {
    final List<String> tokens = _extractSearchTokens(query);
    if (tokens.isEmpty) {
      return const <KbSearchHit>[];
    }

    final Map<String, KbSearchHit> merged = <String, KbSearchHit>{};

    // 1. FTS5 MATCH (AND first, then OR for multi-token queries)
    _runFtsMatch(
      packId: packId,
      db: db,
      tokens: tokens,
      useOr: false,
      limit: limit,
      merged: merged,
    );
    if (merged.isEmpty && tokens.length > 1) {
      _runFtsMatch(
        packId: packId,
        db: db,
        tokens: tokens,
        useOr: true,
        limit: limit,
        merged: merged,
      );
    }

    // 2. CJK substring & ordered-abbreviation fallback (unicode61 does not segment CJK)
    if (merged.length < limit) {
      _runLikeFallback(
        packId: packId,
        db: db,
        rawQuery: query,
        tokens: tokens,
        limit: limit,
        merged: merged,
      );
    }

    final List<KbSearchHit> ordered = merged.values.toList()
      ..sort((KbSearchHit a, KbSearchHit b) {
        final int byScore = b.score.compareTo(a.score);
        if (byScore != 0) {
          return byScore;
        }
        return compareUtf8Bytes(a.entryId, b.entryId);
      });
    return ordered.take(limit).toList(growable: false);
  }

  void _runFtsMatch({
    required String packId,
    required Database db,
    required List<String> tokens,
    required bool useOr,
    required int limit,
    required Map<String, KbSearchHit> merged,
  }) {
    final String ftsExpr = tokens
        .map((String t) => '"${t.replaceAll('"', '""')}"')
        .join(useOr ? ' OR ' : ' AND ');
    try {
      final ResultSet rs = db.select(
        '''
SELECT e.id, e.category, e.title, e.content, e.source_ref, e.tags, bm25(kb_fts) AS rank
FROM kb_fts
JOIN kb_entries e ON e.id = kb_fts.entry_id
WHERE kb_fts MATCH ? AND e.deleted = 0
ORDER BY rank ASC
LIMIT ?;
''',
        <Object?>[ftsExpr, limit],
      );
      for (final Row row in rs) {
        final String entryId = row['id'] as String;
        if (merged.containsKey(entryId)) {
          continue;
        }
        final double bm25 = (row['rank'] as num?)?.toDouble() ?? 0.0;
        final double score =
            (useOr ? 8.0 : 12.0) + (bm25 < 0 ? -bm25 : 1.0 / (1.0 + bm25));
        final String content = (row['content'] as String?) ?? '';
        merged[entryId] = KbSearchHit(
          packId: packId,
          entryId: entryId,
          category: (row['category'] as String?) ?? '',
          title: (row['title'] as String?) ?? '',
          snippet: _buildSnippet(content, tokens),
          sourceRef: (row['source_ref'] as String?) ?? '',
          tags: (row['tags'] as String?) ?? '',
          score: score,
        );
      }
    } on SqliteException {
      // Fallback handles punctuation/syntax edge cases.
    }
  }

  void _runLikeFallback({
    required String packId,
    required Database db,
    required String rawQuery,
    required List<String> tokens,
    required int limit,
    required Map<String, KbSearchHit> merged,
  }) {
    final List<String> conditions = <String>[];
    final List<Object?> params = <Object?>[];

    for (final String token in tokens) {
      final String escaped = _escapeLike(token);
      final String subPattern = '%$escaped%';
      if (_containsCjk(token) && token.runes.length >= 2 && token.runes.length <= 8) {
        final String seqPattern = _buildOrderedCharLikePattern(token);
        conditions.add(
          "(title LIKE ? ESCAPE '\\' OR content LIKE ? ESCAPE '\\' OR tags LIKE ? ESCAPE '\\' "
          "OR title LIKE ? ESCAPE '\\' OR content LIKE ? ESCAPE '\\' OR tags LIKE ? ESCAPE '\\')",
        );
        params.addAll(<Object?>[
          subPattern,
          subPattern,
          subPattern,
          seqPattern,
          seqPattern,
          seqPattern,
        ]);
      } else {
        conditions.add(
          "(LOWER(title) LIKE LOWER(?) ESCAPE '\\' OR LOWER(content) LIKE LOWER(?) ESCAPE '\\' "
          "OR LOWER(tags) LIKE LOWER(?) ESCAPE '\\')",
        );
        params.addAll(<Object?>[subPattern, subPattern, subPattern]);
      }
    }

    if (conditions.isEmpty) {
      return;
    }

    final ResultSet rs = db.select(
      '''
SELECT id, category, title, content, source_ref, tags
FROM kb_entries
WHERE deleted = 0 AND (${conditions.join(' OR ')})
LIMIT ?;
''',
      <Object?>[...params, limit * 4],
    );
    final String lowerQuery = rawQuery.toLowerCase();
    for (final Row row in rs) {
      final String entryId = row['id'] as String;
      if (merged.containsKey(entryId)) {
        continue;
      }
      final String title = (row['title'] as String?) ?? '';
      final String content = (row['content'] as String?) ?? '';
      final String tags = (row['tags'] as String?) ?? '';
      final double score = _scoreFallbackHit(
        lowerQuery: lowerQuery,
        tokens: tokens,
        title: title,
        content: content,
        tags: tags,
      );
      if (score <= 0) {
        continue;
      }
      merged[entryId] = KbSearchHit(
        packId: packId,
        entryId: entryId,
        category: (row['category'] as String?) ?? '',
        title: title,
        snippet: _buildSnippet(content, tokens),
        sourceRef: (row['source_ref'] as String?) ?? '',
        tags: tags,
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
    required String tags,
  }) {
    final String lowerTitle = title.toLowerCase();
    final String lowerContent = content.toLowerCase();
    final String lowerTags = tags.toLowerCase();
    double score = 0;

    if (lowerTitle.contains(lowerQuery)) {
      score += 6.0;
    }
    if (lowerContent.contains(lowerQuery)) {
      score += 4.0;
    }
    if (lowerTags.contains(lowerQuery)) {
      score += 3.0;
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
      } else if (lowerTags.contains(lowerToken)) {
        score += 1.8;
        matchedTokens += 1;
      } else if (_containsCjk(lowerToken) && lowerToken.runes.length >= 2) {
        if (_isOrderedSubsequence(lowerToken, lowerTitle)) {
          score += 2.2;
          matchedTokens += 1;
        } else if (_isOrderedSubsequence(lowerToken, lowerContent) ||
            _isOrderedSubsequence(lowerToken, lowerTags)) {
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
      return '${collapsed.substring(0, 120)}...';
    }
    final int start = (hitIndex - 30).clamp(0, collapsed.length);
    final int end = (start + 120).clamp(0, collapsed.length);
    final String prefix = start > 0 ? '...' : '';
    final String suffix = end < collapsed.length ? '...' : '';
    return '$prefix${collapsed.substring(start, end)}$suffix';
  }
}

class _PackDocument {
  const _PackDocument({
    required this.packId,
    required this.version,
    required this.schemaVer,
    required this.keyVersion,
    required this.title,
    required this.signature,
    required this.updatedAt,
    required this.entries,
  });

  factory _PackDocument.fromJson(Map<String, dynamic> json) {
    final List<dynamic> rawEntries =
        (json['entries'] as List<dynamic>?) ?? const <dynamic>[];
    return _PackDocument(
      packId: (json['pack_id'] as String?) ?? '',
      version: (json['version'] as num?)?.toInt() ?? 0,
      schemaVer: (json['schema_ver'] as num?)?.toInt() ?? 1,
      keyVersion: (json['key_version'] as num?)?.toInt() ?? 0,
      title: (json['title'] as String?) ?? '',
      signature: (json['signature'] as String?) ?? '',
      updatedAt: (json['updated_at'] as String?) ?? '',
      entries: rawEntries
          .whereType<Map<String, dynamic>>()
          .map(KbEntry.fromJson)
          .toList(growable: false),
    );
  }

  final String packId;
  final int version;
  final int schemaVer;
  final int keyVersion;
  final String title;
  final String signature;
  final String updatedAt;
  final List<KbEntry> entries;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'pack_id': packId,
        'version': version,
        'schema_ver': schemaVer,
        'key_version': keyVersion,
        'title': title,
        'signature': signature,
        'updated_at': updatedAt,
        'entries':
            entries.map((KbEntry e) => e.toJson()).toList(growable: false),
      };
}
