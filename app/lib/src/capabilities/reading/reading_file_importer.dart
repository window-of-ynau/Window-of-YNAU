// Local file importer for companion reading handouts (.md / .markdown / .txt).
// Keeps pure deterministic byte/text parsing separate from the platform picker
// (`file_selector`) so unit and widget tests remain fast and reproducible.

import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../l10n/learning_strings.dart';

/// Maximum allowed file size (2 MiB) for local reading imports.
const int kMaxReadingImportBytes = 2 * 1024 * 1024;

/// Supported lowercase file extensions (without leading dot).
const Set<String> kSupportedReadingExtensions = <String>{
  'md',
  'markdown',
  'txt',
};

/// Typed failure reasons for local reading file imports.
enum ReadingImportReason {
  unsupportedExtension,
  fileTooLarge,
  emptyFile,
  binaryOrUnreadable,
  ioError,
}

/// Structured exception thrown during local file picking or parsing.
@immutable
class ReadingImportException implements Exception {
  const ReadingImportException(this.reason, [this.detail]);

  final ReadingImportReason reason;
  final String? detail;

  @override
  String toString() => detail == null
      ? 'ReadingImportException($reason)'
      : 'ReadingImportException($reason: $detail)';
}

/// Raw file payload returned by the system picker or a test stub.
@immutable
class PickedReadingFile {
  const PickedReadingFile({
    required this.name,
    required this.bytes,
    this.sizeBytes,
  });

  final String name;
  final Uint8List bytes;
  final int? sizeBytes;
}

/// Validated, normalized handout ready to persist in [ReadingService].
@immutable
class ReadingImportResult {
  const ReadingImportResult({
    required this.title,
    required this.body,
    required this.hadMalformedUtf8,
  });

  final String title;
  final String body;
  final bool hadMalformedUtf8;
}

/// Validates, decodes, and extracts title/body from local text files.
class ReadingFileImporter {
  const ReadingFileImporter._();

  static final RegExp _h1Pattern = RegExp(r'^#\s+(.+)$');
  static final RegExp _fencePattern = RegExp(r'^\s*(```|~~~)');

  /// Opens the native system file picker for `.md`, `.markdown`, and `.txt`.
  ///
  /// Checks file size before loading all bytes into memory to avoid OOM on
  /// oversized files. Returns `null` when the user cancels.
  static Future<PickedReadingFile?> pickFromSystem({
    int maxBytes = kMaxReadingImportBytes,
  }) async {
    try {
      final XFile? xfile = await openFile(
        acceptedTypeGroups: const <XTypeGroup>[
          XTypeGroup(
            label: 'Markdown / Text',
            extensions: <String>['md', 'markdown', 'txt'],
          ),
        ],
      );
      if (xfile == null) {
        return null;
      }
      final int sizeBytes = await xfile.length();
      if (sizeBytes > maxBytes) {
        throw ReadingImportException(
          ReadingImportReason.fileTooLarge,
          'File size $sizeBytes exceeds $maxBytes bytes',
        );
      }
      if (sizeBytes == 0) {
        throw const ReadingImportException(ReadingImportReason.emptyFile);
      }
      final Uint8List bytes = await xfile.readAsBytes();
      final String name =
          xfile.name.trim().isNotEmpty ? xfile.name : _basename(xfile.path);
      return PickedReadingFile(
        name: name,
        bytes: bytes,
        sizeBytes: sizeBytes >= 0 ? sizeBytes : null,
      );
    } on ReadingImportException {
      rethrow;
    } on MissingPluginException catch (err) {
      throw ReadingImportException(ReadingImportReason.ioError, err.message);
    } on PlatformException catch (err) {
      throw ReadingImportException(ReadingImportReason.ioError, err.message);
    } on Object catch (err) {
      throw ReadingImportException(ReadingImportReason.ioError, err.toString());
    }
  }

  /// Deterministically validates and decodes a [PickedReadingFile].
  static ReadingImportResult parsePickedFile(
    PickedReadingFile file, {
    int maxBytes = kMaxReadingImportBytes,
  }) {
    final String baseName = _basename(file.name);
    final int dotIndex = baseName.lastIndexOf('.');
    final String ext = dotIndex >= 0 && dotIndex < baseName.length - 1
        ? baseName.substring(dotIndex + 1).toLowerCase()
        : '';
    if (!kSupportedReadingExtensions.contains(ext)) {
      throw ReadingImportException(
        ReadingImportReason.unsupportedExtension,
        'Unsupported extension: .$ext',
      );
    }

    final int? declaredSize = file.sizeBytes;
    if (declaredSize != null) {
      if (declaredSize > maxBytes) {
        throw ReadingImportException(
          ReadingImportReason.fileTooLarge,
          'File size $declaredSize exceeds $maxBytes bytes',
        );
      }
      if (declaredSize <= 0 && file.bytes.isEmpty) {
        throw const ReadingImportException(ReadingImportReason.emptyFile);
      }
    }

    if (file.bytes.length > maxBytes) {
      throw ReadingImportException(
        ReadingImportReason.fileTooLarge,
        'Payload size ${file.bytes.length} exceeds $maxBytes bytes',
      );
    }
    if (file.bytes.isEmpty) {
      throw const ReadingImportException(ReadingImportReason.emptyFile);
    }

    for (int i = 0; i < file.bytes.length; i++) {
      if (file.bytes[i] == 0x00) {
        throw const ReadingImportException(
          ReadingImportReason.binaryOrUnreadable,
          'Binary NUL byte detected',
        );
      }
    }

    Uint8List payload = file.bytes;
    if (payload.length >= 3 &&
        payload[0] == 0xEF &&
        payload[1] == 0xBB &&
        payload[2] == 0xBF) {
      payload = Uint8List.sublistView(payload, 3);
    }
    if (payload.isEmpty) {
      throw const ReadingImportException(ReadingImportReason.emptyFile);
    }

    String decoded;
    bool hadMalformedUtf8 = false;
    try {
      decoded = utf8.decode(payload, allowMalformed: false);
    } on FormatException {
      decoded = utf8.decode(payload, allowMalformed: true);
      hadMalformedUtf8 = true;
    }

    final String normalized = _trimOuterBlankLines(
      decoded.replaceAll('\r\n', '\n').replaceAll('\r', '\n'),
    );
    if (normalized.trim().isEmpty) {
      throw const ReadingImportException(ReadingImportReason.emptyFile);
    }

    final String stem = dotIndex > 0 ? baseName.substring(0, dotIndex).trim() : '';
    final String title = _extractTitle(normalized, fallbackStem: stem);

    return ReadingImportResult(
      title: title,
      body: normalized,
      hadMalformedUtf8: hadMalformedUtf8,
    );
  }

  static String _basename(String rawName) {
    final String trimmed = rawName.trim();
    if (trimmed.isEmpty) {
      return '';
    }
    final int slash = trimmed.lastIndexOf('/');
    final int backslash = trimmed.lastIndexOf('\\');
    final int sep = slash > backslash ? slash : backslash;
    return sep >= 0 ? trimmed.substring(sep + 1) : trimmed;
  }

  static String _trimOuterBlankLines(String text) {
    final List<String> lines = text.split('\n');
    int start = 0;
    while (start < lines.length && lines[start].trim().isEmpty) {
      start++;
    }
    int end = lines.length;
    while (end > start && lines[end - 1].trim().isEmpty) {
      end--;
    }
    return lines.sublist(start, end).join('\n');
  }

  static String _extractTitle(String body, {required String fallbackStem}) {
    bool inCodeFence = false;
    for (final String rawLine in body.split('\n')) {
      if (_fencePattern.hasMatch(rawLine)) {
        inCodeFence = !inCodeFence;
        continue;
      }
      if (inCodeFence) {
        continue;
      }
      final RegExpMatch? match = _h1Pattern.firstMatch(rawLine.trimRight());
      if (match != null) {
        final String cleaned =
            match.group(1)!.replaceFirst(RegExp(r'\s*#+$'), '').trim();
        if (cleaned.isNotEmpty) {
          return cleaned;
        }
      }
    }
    if (fallbackStem.isNotEmpty) {
      return fallbackStem;
    }
    return ReadingS.untitledDocument;
  }
}
