// Data models for encrypted commercial knowledge packs, leases, and entitlements.
//
// Wire field names match Go server `server/internal/kb/` and `/api/v1/me` /
// `/api/v1/entitlements/redeem` byte-for-byte.

import 'dart:convert';
import 'dart:typed_data';

/// Lifecycle state of a local encrypted knowledge pack.
enum KbPackState {
  uninstalled,
  locked,
  unlocked,
  expired,
  signatureInvalid,
}

/// Structured exception for KB engine, crypto, lease, and sync failures.
class KbException implements Exception {
  const KbException(this.code, this.message);

  /// Standard codes:
  /// - `ENTITLEMENT_EXPIRED`
  /// - `SIGNATURE_INVALID`
  /// - `LEASE_EXPIRED`
  /// - `PACK_LOCKED`
  /// - `PACK_NOT_FOUND`
  /// - `DECRYPT_FAILED`
  /// - `UNAUTHORIZED`
  /// - `BAD_INPUT`
  /// - `NETWORK_ERROR`
  /// - `SERVER_ERROR`
  final String code;
  final String message;

  @override
  String toString() => 'KbException($code: $message)';
}

/// Metadata for an available commercial knowledge pack from `GET /api/v1/kb/packs`.
class KbPackMeta {
  const KbPackMeta({
    required this.packId,
    required this.name,
    required this.description,
    required this.schoolScope,
    required this.currentVersion,
    required this.keyVersion,
    required this.signingPubkey,
    required this.updatedAt,
  });

  factory KbPackMeta.fromJson(Map<String, dynamic> json) => KbPackMeta(
        packId: (json['pack_id'] as String?) ?? '',
        name: (json['name'] as String?) ?? '',
        description: (json['description'] as String?) ?? '',
        schoolScope: (json['school_scope'] as String?) ?? '',
        currentVersion: (json['current_version'] as num?)?.toInt() ?? 0,
        keyVersion: (json['key_version'] as num?)?.toInt() ?? 0,
        signingPubkey: (json['signing_pubkey'] as String?) ?? '',
        updatedAt: (json['updated_at'] as String?) ?? '',
      );

  final String packId;
  final String name;
  final String description;
  final String schoolScope;
  final int currentVersion;
  final int keyVersion;
  final String signingPubkey;
  final String updatedAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'pack_id': packId,
        'name': name,
        'description': description,
        'school_scope': schoolScope,
        'current_version': currentVersion,
        'key_version': keyVersion,
        'signing_pubkey': signingPubkey,
        'updated_at': updatedAt,
      };
}

/// A single structured knowledge entry (or tombstone when [deleted] is true).
class KbEntry {
  const KbEntry({
    required this.entryId,
    required this.version,
    required this.category,
    required this.title,
    required this.content,
    required this.sourceRef,
    required this.tags,
    required this.deleted,
    required this.updatedAt,
  });

  factory KbEntry.fromJson(Map<String, dynamic> json) => KbEntry(
        entryId: (json['entry_id'] as String?) ?? (json['id'] as String?) ?? '',
        version: (json['version'] as num?)?.toInt() ?? 0,
        category: (json['category'] as String?) ?? '',
        title: (json['title'] as String?) ?? '',
        content: (json['content'] as String?) ?? '',
        sourceRef: (json['source_ref'] as String?) ?? '',
        tags: (json['tags'] as String?) ?? '',
        deleted: json['deleted'] == true || json['deleted'] == 1,
        updatedAt: (json['updated_at'] as String?) ?? '',
      );

  final String entryId;
  final int version;
  final String category;
  final String title;
  final String content;
  final String sourceRef;
  final String tags;
  final bool deleted;
  final String updatedAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'entry_id': entryId,
        'version': version,
        'category': category,
        'title': title,
        'content': content,
        'source_ref': sourceRef,
        'tags': tags,
        'deleted': deleted,
        'updated_at': updatedAt,
      };
}

/// Signed incremental diff payload from `GET /api/v1/kb/packs/{pack_id}/diff?since=<int>`.
class KbDiffPayload {
  const KbDiffPayload({
    required this.packId,
    required this.fromVersion,
    required this.latestVersion,
    required this.keyVersion,
    required this.entries,
    required this.signingPubkey,
    required this.signature,
  });

  factory KbDiffPayload.fromJson(Map<String, dynamic> json) {
    final List<dynamic> rawEntries =
        (json['entries'] as List<dynamic>?) ?? const <dynamic>[];
    return KbDiffPayload(
      packId: (json['pack_id'] as String?) ?? '',
      fromVersion: (json['from_version'] as num?)?.toInt() ?? 0,
      latestVersion: (json['latest_version'] as num?)?.toInt() ?? 0,
      keyVersion: (json['key_version'] as num?)?.toInt() ?? 0,
      entries: rawEntries
          .whereType<Map<String, dynamic>>()
          .map(KbEntry.fromJson)
          .toList(growable: false),
      signingPubkey: (json['signing_pubkey'] as String?) ?? '',
      signature: (json['signature'] as String?) ?? '',
    );
  }

  final String packId;
  final int fromVersion;
  final int latestVersion;
  final int keyVersion;
  final List<KbEntry> entries;
  final String signingPubkey;
  final String signature;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'pack_id': packId,
        'from_version': fromVersion,
        'latest_version': latestVersion,
        'key_version': keyVersion,
        'entries':
            entries.map((KbEntry e) => e.toJson()).toList(growable: false),
        'signing_pubkey': signingPubkey,
        'signature': signature,
      };
}

/// Time-limited DEK lease returned by `POST /api/v1/kb/lease`.
///
/// Never exposes [dekB64] in [toString].
class KbLease {
  const KbLease({
    required this.packId,
    required this.keyVersion,
    required this.dekB64,
    required this.leaseExpiresAt,
    required this.ttlHours,
  });

  factory KbLease.fromJson(Map<String, dynamic> json) {
    final String rawExpires = (json['lease_expires_at'] as String?) ?? '';
    final DateTime? parsed = DateTime.tryParse(rawExpires);
    if (parsed == null) {
      throw KbException(
        'BAD_INPUT',
        'Invalid lease_expires_at timestamp: $rawExpires',
      );
    }
    return KbLease(
      packId: (json['pack_id'] as String?) ?? '',
      keyVersion: (json['key_version'] as num?)?.toInt() ?? 0,
      dekB64: (json['dek_b64'] as String?) ?? '',
      leaseExpiresAt: parsed.toUtc(),
      ttlHours: (json['ttl_hours'] as num?)?.toInt() ?? 0,
    );
  }

  final String packId;
  final int keyVersion;
  final String dekB64;
  final DateTime leaseExpiresAt;
  final int ttlHours;

  /// Decodes the 32-byte AES-256 DEK from base64.
  Uint8List decodeDek() {
    final Uint8List bytes;
    try {
      bytes = base64Decode(dekB64);
    } on FormatException {
      throw const KbException('DECRYPT_FAILED', 'Malformed base64 DEK in lease');
    }
    if (bytes.length != 32) {
      throw KbException(
        'DECRYPT_FAILED',
        'Invalid DEK length: expected 32 bytes, got ${bytes.length}',
      );
    }
    return bytes;
  }

  /// Returns true when the lease is expired at [now] (boundary inclusive).
  bool isExpiredAt(DateTime now) => !now.toUtc().isBefore(leaseExpiresAt.toUtc());

  Map<String, dynamic> toJson() => <String, dynamic>{
        'pack_id': packId,
        'key_version': keyVersion,
        'dek_b64': dekB64,
        'lease_expires_at': leaseExpiresAt.toUtc().toIso8601String(),
        'ttl_hours': ttlHours,
      };

  @override
  String toString() =>
      'KbLease(packId: $packId, keyVersion: $keyVersion, expiresAt: ${leaseExpiresAt.toIso8601String()})';
}

/// A search hit from an unlocked encrypted knowledge pack.
class KbSearchHit {
  const KbSearchHit({
    required this.packId,
    required this.entryId,
    required this.category,
    required this.title,
    required this.snippet,
    required this.sourceRef,
    required this.tags,
    required this.score,
  });

  final String packId;
  final String entryId;
  final String category;
  final String title;
  final String snippet;
  final String sourceRef;
  final String tags;
  final double score;
}

/// Local installed pack metadata stored in `personal.db` (`installed_kb_packs`).
///
/// Never stores plaintext DEK.
class InstalledKbPackRecord {
  const InstalledKbPackRecord({
    required this.packId,
    required this.version,
    required this.title,
    required this.filePath,
    required this.signature,
    required this.lastSyncedAt,
  });

  final String packId;
  final int version;
  final String title;
  final String filePath;
  final String signature;
  final String lastSyncedAt;
}

/// Active subscription entitlement status from `/api/v1/me` or `/api/v1/entitlements/redeem`.
class EntitlementStatus {
  const EntitlementStatus({
    required this.active,
    required this.planCode,
    this.startsAt,
    this.expiresAt,
  });

  factory EntitlementStatus.fromJson(Map<String, dynamic> json) {
    final String? rawStarts = json['starts_at'] as String?;
    final String? rawExpires = json['expires_at'] as String?;
    final DateTime? expires =
        rawExpires != null && rawExpires.isNotEmpty ? DateTime.tryParse(rawExpires)?.toUtc() : null;
    final bool active = json.containsKey('active')
        ? json['active'] == true
        : (expires != null && DateTime.now().toUtc().isBefore(expires));
    return EntitlementStatus(
      active: active,
      planCode: (json['plan_code'] as String?) ?? '',
      startsAt: rawStarts != null && rawStarts.isNotEmpty
          ? DateTime.tryParse(rawStarts)?.toUtc()
          : null,
      expiresAt: expires,
    );
  }

  final bool active;
  final String planCode;
  final DateTime? startsAt;
  final DateTime? expiresAt;
}

/// Account & entitlement profile returned by `GET /api/v1/me`.
class UserProfile {
  const UserProfile({
    required this.userId,
    required this.email,
    required this.entitlement,
    required this.allowedModels,
    required this.kbPacks,
  });

  factory UserProfile.fromJson(Map<String, dynamic> json) {
    final Object? rawEnt = json['entitlement'];
    final EntitlementStatus entitlement = rawEnt is Map<String, dynamic>
        ? EntitlementStatus.fromJson(rawEnt)
        : const EntitlementStatus(active: false, planCode: '');
    final List<dynamic> rawModels =
        (json['allowed_models'] as List<dynamic>?) ?? const <dynamic>[];
    final List<dynamic> rawPacks =
        (json['kb_packs'] as List<dynamic>?) ?? const <dynamic>[];
    return UserProfile(
      userId: (json['user_id'] as String?) ?? '',
      email: (json['email'] as String?) ?? '',
      entitlement: entitlement,
      allowedModels:
          rawModels.map((dynamic m) => '$m').where((String m) => m.isNotEmpty).toList(growable: false),
      kbPacks: rawPacks
          .whereType<Map<String, dynamic>>()
          .map(KbPackMeta.fromJson)
          .toList(growable: false),
    );
  }

  final String userId;
  final String email;
  final EntitlementStatus entitlement;
  final List<String> allowedModels;
  final List<KbPackMeta> kbPacks;
}
