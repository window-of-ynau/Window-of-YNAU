// Cryptographic primitives for encrypted commercial knowledge packs:
// - Canonical Ed25519 diff payload & signature verification (byte-for-byte parity
//   with Go `server/internal/kb/`).
// - AES-256-GCM authenticated pack envelope (`YNKB1` magic + 12B nonce +
//   ciphertext + 16B GCM tag, bound to packId AAD).

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash_crypto;
import 'package:cryptography/cryptography.dart';

import 'kb_models.dart';

/// Compares two strings in UTF-8 byte order to match Go `string <` identically.
int compareUtf8Bytes(String a, String b) {
  final List<int> bytesA = utf8.encode(a);
  final List<int> bytesB = utf8.encode(b);
  final int minLen = bytesA.length < bytesB.length ? bytesA.length : bytesB.length;
  for (int i = 0; i < minLen; i++) {
    final int diff = bytesA[i] - bytesB[i];
    if (diff != 0) {
      return diff;
    }
  }
  return bytesA.length - bytesB.length;
}

/// Builds the canonical UTF-8 byte payload signed by Ed25519 on Go server.
///
/// Format:
/// - Line 0: `yunong-kb-diff-v1`
/// - Line 1: `<packId>|<fromVersion>|<latestVersion>|<keyVersion>|<count>`
/// - Subsequent lines: lowercase hex SHA-256 of
///   `<entryId>\x00<version>\x00<category>\x00<title>\x00<content>\x00<sourceRef>\x00<tags>\x00<deleted 1|0>`
///   sorted ascending by `(version ASC, entryId ASC)`.
Uint8List canonicalKbDiffBytes({
  required String packId,
  required int fromVersion,
  required int latestVersion,
  required int keyVersion,
  required List<KbEntry> entries,
}) {
  final List<KbEntry> sorted = List<KbEntry>.of(entries)
    ..sort((KbEntry a, KbEntry b) {
      final int byVersion = a.version.compareTo(b.version);
      if (byVersion != 0) {
        return byVersion;
      }
      return compareUtf8Bytes(a.entryId, b.entryId);
    });

  final List<String> lines = <String>[
    'yunong-kb-diff-v1',
    '$packId|$fromVersion|$latestVersion|$keyVersion|${sorted.length}',
  ];

  for (final KbEntry entry in sorted) {
    final String record =
        '${entry.entryId}\x00${entry.version}\x00${entry.category}\x00'
        '${entry.title}\x00${entry.content}\x00${entry.sourceRef}\x00'
        '${entry.tags}\x00${entry.deleted ? '1' : '0'}';
    final String digestHex =
        hash_crypto.sha256.convert(utf8.encode(record)).toString();
    lines.add(digestHex);
  }

  return Uint8List.fromList(utf8.encode(lines.join('\n')));
}

/// Pure-Dart Ed25519 + AES-256-GCM cryptography helper for KB packs.
class KbCrypto {
  KbCrypto({Random? random}) : _random = random ?? Random.secure();

  static const String envelopeMagic = 'YNKB1';
  static final Uint8List _magicBytes = Uint8List.fromList(utf8.encode(envelopeMagic));
  static const int nonceLength = 12;
  static const int macLength = 16;
  static const int dekLength = 32;
  static const int _ed25519PubkeyLength = 32;
  static const int _ed25519SignatureLength = 64;

  final Ed25519 _ed25519 = Ed25519();
  final AesGcm _aesGcm = AesGcm.with256bits();
  final Random _random;

  /// Verifies the Ed25519 signature over [diff].
  ///
  /// When [pinnedPubkeyB64] is supplied, the payload's `signing_pubkey` MUST
  /// match the pinned key in constant time before verifying the signature.
  Future<bool> verifyDiffSignature(
    KbDiffPayload diff, {
    String? pinnedPubkeyB64,
  }) async {
    if (diff.signature.trim().isEmpty || diff.signingPubkey.trim().isEmpty) {
      return false;
    }

    final Uint8List signatureBytes;
    final Uint8List pubkeyBytes;
    try {
      signatureBytes = base64Decode(diff.signature.trim());
      pubkeyBytes = base64Decode(diff.signingPubkey.trim());
    } on FormatException {
      return false;
    }

    if (signatureBytes.length != _ed25519SignatureLength ||
        pubkeyBytes.length != _ed25519PubkeyLength) {
      return false;
    }

    if (pinnedPubkeyB64 != null && pinnedPubkeyB64.trim().isNotEmpty) {
      final Uint8List pinnedBytes;
      try {
        pinnedBytes = base64Decode(pinnedPubkeyB64.trim());
      } on FormatException {
        return false;
      }
      if (!_constantTimeEquals(pubkeyBytes, pinnedBytes)) {
        return false;
      }
    }

    final Uint8List message = canonicalKbDiffBytes(
      packId: diff.packId,
      fromVersion: diff.fromVersion,
      latestVersion: diff.latestVersion,
      keyVersion: diff.keyVersion,
      entries: diff.entries,
    );

    try {
      final SimplePublicKey publicKey = SimplePublicKey(
        pubkeyBytes,
        type: KeyPairType.ed25519,
      );
      return await _ed25519.verify(
        message,
        signature: Signature(signatureBytes, publicKey: publicKey),
      );
    } on Object {
      return false;
    }
  }

  /// Encrypts [plaintext] into an authenticated `YNKB1` AES-256-GCM envelope:
  /// `[5B 'YNKB1'][12B random nonce][N bytes ciphertext][16B MAC tag]`.
  Future<Uint8List> encryptPackPayload(
    Uint8List plaintext,
    Uint8List dek, {
    String? packId,
  }) async {
    if (dek.length != dekLength) {
      throw KbException(
        'DECRYPT_FAILED',
        'Invalid DEK length: expected $dekLength bytes, got ${dek.length}',
      );
    }
    final Uint8List nonce = _randomBytes(nonceLength);
    final List<int> aad = _buildAad(packId);
    final SecretBox box = await _aesGcm.encrypt(
      plaintext,
      secretKey: SecretKey(dek),
      nonce: nonce,
      aad: aad,
    );

    final BytesBuilder builder = BytesBuilder(copy: false)
      ..add(_magicBytes)
      ..add(box.nonce)
      ..add(box.cipherText)
      ..add(box.mac.bytes);
    return builder.takeBytes();
  }

  /// Decrypts and authenticates an `YNKB1` AES-256-GCM envelope.
  ///
  /// Throws [KbException] (`DECRYPT_FAILED`) on bad magic, truncated envelope,
  /// wrong DEK, wrong [packId] AAD, or any tampered byte.
  Future<Uint8List> decryptPackPayload(
    Uint8List envelope,
    Uint8List dek, {
    String? packId,
  }) async {
    if (dek.length != dekLength) {
      throw KbException(
        'DECRYPT_FAILED',
        'Invalid DEK length: expected $dekLength bytes, got ${dek.length}',
      );
    }
    final int minLen = _magicBytes.length + nonceLength + macLength;
    if (envelope.length < minLen) {
      throw const KbException('DECRYPT_FAILED', 'Encrypted pack envelope is truncated');
    }
    for (int i = 0; i < _magicBytes.length; i++) {
      if (envelope[i] != _magicBytes[i]) {
        throw const KbException('DECRYPT_FAILED', 'Invalid encrypted pack header magic');
      }
    }

    final int nonceStart = _magicBytes.length;
    final int cipherStart = nonceStart + nonceLength;
    final int macStart = envelope.length - macLength;

    final Uint8List nonce = Uint8List.sublistView(envelope, nonceStart, cipherStart);
    final Uint8List cipherText = Uint8List.sublistView(envelope, cipherStart, macStart);
    final Uint8List macBytes = Uint8List.sublistView(envelope, macStart);

    try {
      final List<int> clear = await _aesGcm.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
        secretKey: SecretKey(dek),
        aad: _buildAad(packId),
      );
      return Uint8List.fromList(clear);
    } on SecretBoxAuthenticationError {
      throw const KbException(
        'DECRYPT_FAILED',
        'Pack authentication failed: wrong DEK, swapped pack, or tampered ciphertext',
      );
    } on Object catch (err) {
      throw KbException('DECRYPT_FAILED', 'Failed to decrypt pack payload: $err');
    }
  }

  /// Generates a fresh Ed25519 key pair for deterministic unit/integration tests.
  Future<SimpleKeyPair> generateTestKeyPair({List<int>? seed}) {
    if (seed != null) {
      return _ed25519.newKeyPairFromSeed(seed);
    }
    return _ed25519.newKeyPair();
  }

  /// Signs a diff payload using [keyPair] and returns a signed [KbDiffPayload] for tests.
  Future<KbDiffPayload> signDiffForTest({
    required SimpleKeyPair keyPair,
    required String packId,
    required int fromVersion,
    required int latestVersion,
    required int keyVersion,
    required List<KbEntry> entries,
  }) async {
    final SimplePublicKey pubKey = await keyPair.extractPublicKey();
    final Uint8List payload = canonicalKbDiffBytes(
      packId: packId,
      fromVersion: fromVersion,
      latestVersion: latestVersion,
      keyVersion: keyVersion,
      entries: entries,
    );
    final Signature signature = await _ed25519.sign(payload, keyPair: keyPair);
    return KbDiffPayload(
      packId: packId,
      fromVersion: fromVersion,
      latestVersion: latestVersion,
      keyVersion: keyVersion,
      entries: entries,
      signingPubkey: base64Encode(pubKey.bytes),
      signature: base64Encode(signature.bytes),
    );
  }

  static List<int> _buildAad(String? packId) {
    if (packId == null || packId.isEmpty) {
      return const <int>[];
    }
    return utf8.encode('yunong-kb-pack-v1:$packId');
  }

  Uint8List _randomBytes(int length) {
    final Uint8List out = Uint8List(length);
    for (int i = 0; i < length; i++) {
      out[i] = _random.nextInt(256);
    }
    return out;
  }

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
