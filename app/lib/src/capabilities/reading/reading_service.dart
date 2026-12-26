// Companion reading capability: local handout persistence, Markdown section
// parser, deterministic key-term extractor, FTS5 sync, and grounded AI prompt
// context builder.

import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/db/personal_database.dart';
import '../../l10n/learning_strings.dart';

/// A structured section split from a Markdown or plain-text reading document.
@immutable
class ReadingSection {
  const ReadingSection({
    required this.index,
    required this.heading,
    required this.level,
    required this.content,
    required this.keyTerms,
  });

  final int index;
  final String heading;
  final int level;
  final String content;
  final List<String> keyTerms;
}

/// Persisted reading document (handout / courseware).
@immutable
class ReadingDocument {
  const ReadingDocument({
    required this.id,
    required this.title,
    required this.courseTag,
    required this.body,
    required this.sections,
    required this.keyTerms,
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final String title;
  final String courseTag;
  final String body;
  final List<ReadingSection> sections;
  final List<String> keyTerms;
  final String createdAt;
  final String updatedAt;
}

/// Persisted companion reading annotation tied to a document and section.
@immutable
class ReadingAnnotation {
  const ReadingAnnotation({
    required this.id,
    required this.documentId,
    required this.sectionTitle,
    required this.quote,
    required this.note,
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final int documentId;
  final String sectionTitle;
  final String quote;
  final String note;
  final String createdAt;
  final String updatedAt;
}

/// Local-first companion reading service backed by [PersonalDatabase].
///
/// - Handouts are stored in `memory_items` (`kind: 'reading_doc'`) and indexed
///   in `personal_fts` (`sourceType: 'reading_doc'`).
/// - Notes are stored in `memory_items` (`kind: 'reading_note'`, tagged with
///   `doc:<id>`) and indexed in `personal_fts` (`sourceType: 'reading_note'`).
class ReadingService {
  ReadingService(this.db);

  static const String docKind = 'reading_doc';
  static const String noteKind = 'reading_note';
  static const String docSourceType = 'reading_doc';
  static const String noteSourceType = 'reading_note';

  final PersonalDatabase db;

  static final RegExp _headingPattern = RegExp(r'^(#{1,3})\s+(.+?)\s*#*$');
  static final RegExp _fencePattern = RegExp(r'^\s*(```|~~~)');
  static final RegExp _boldAsteriskPattern = RegExp(r'\*\*([^*\n]{2,40})\*\*');
  static final RegExp _boldUnderscorePattern = RegExp(r'__([^_\n]{2,40})__');
  static final RegExp _definitionLinePattern = RegExp(
    r'^(?:[-*+]\s+|\d+[.)]\s+)?([^\s:\uFF1A#`>][^:\uFF1A\n]{1,36}?)\s*[:\uFF1A]\s+\S+',
  );
  static final RegExp _urlPrefixPattern = RegExp(r'^https?$', caseSensitive: false);

  /// Deterministically splits `#`, `##`, `###` headings into [ReadingSection]s.
  ///
  /// Plain text with no headings becomes a single root section (`level: 0`).
  List<ReadingSection> parseSections(String markdown) =>
      parseMarkdownSections(markdown);

  /// Static entry point for splitting Markdown headings without a DB instance.
  static List<ReadingSection> parseMarkdownSections(String markdown) {
    final String normalized = markdown.replaceAll('\r\n', '\n').trim();
    if (normalized.isEmpty) {
      return const <ReadingSection>[];
    }

    final List<String> lines = normalized.split('\n');
    final List<_MutableSection> rawSections = <_MutableSection>[];
    bool inCodeFence = false;

    for (final String line in lines) {
      if (_fencePattern.hasMatch(line)) {
        inCodeFence = !inCodeFence;
      }
      final RegExpMatch? headingMatch =
          inCodeFence ? null : _headingPattern.firstMatch(line.trimRight());
      if (headingMatch != null) {
        final int level = headingMatch.group(1)!.length;
        final String heading = headingMatch.group(2)!.trim();
        rawSections.add(
          _MutableSection(
            heading: heading.isEmpty ? ReadingS.defaultSectionHeading : heading,
            level: level,
          ),
        );
        continue;
      }

      if (rawSections.isEmpty) {
        rawSections.add(
          _MutableSection(
            heading: ReadingS.defaultSectionHeading,
            level: 0,
          ),
        );
      }
      rawSections.last.lines.add(line);
    }

    final List<ReadingSection> result = <ReadingSection>[];
    for (int i = 0; i < rawSections.length; i++) {
      final _MutableSection raw = rawSections[i];
      final String content = raw.lines.join('\n').trim();
      final String extractSource =
          raw.level > 0 ? '${raw.heading}\n$content' : content;
      result.add(
        ReadingSection(
          index: i,
          heading: raw.heading,
          level: raw.level,
          content: content,
          keyTerms: extractTerms(extractSource, maxTerms: 6),
        ),
      );
    }
    return List<ReadingSection>.unmodifiable(result);
  }

  /// Deterministically extracts key terms from bold spans (`**term**`),
  /// definition lines (`Term: ...` / `Term\uFF1A...`), and Markdown headings.
  List<String> extractKeyTerms(String content, {int maxTerms = 8}) =>
      extractTerms(content, maxTerms: maxTerms);

  /// Static entry point for extracting key terms without a DB instance.
  static List<String> extractTerms(String content, {int maxTerms = 8}) {
    if (maxTerms <= 0 || content.trim().isEmpty) {
      return const <String>[];
    }

    final List<String> terms = <String>[];
    final Set<String> seen = <String>{};

    void tryAdd(String raw) {
      if (terms.length >= maxTerms) {
        return;
      }
      String cleaned = raw.trim();
      cleaned = cleaned.replaceAll(RegExp(r'^[*_`~\[\]()\s]+'), '');
      cleaned = cleaned.replaceAll(RegExp(r'[*_`~\[\]()\s]+$'), '');
      cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ');
      if (cleaned.length < 2 || cleaned.length > 40) {
        return;
      }
      if (_urlPrefixPattern.hasMatch(cleaned)) {
        return;
      }
      final String key = cleaned.toLowerCase();
      if (seen.add(key)) {
        terms.add(cleaned);
      }
    }

    // 1. Bold spans (`**term**` and `__term__`)
    for (final RegExpMatch match in _boldAsteriskPattern.allMatches(content)) {
      tryAdd(match.group(1)!);
    }
    for (final RegExpMatch match in _boldUnderscorePattern.allMatches(content)) {
      tryAdd(match.group(1)!);
    }

    // 2. Definition lines (`X: ...` / `X：...`)
    final List<String> lines = content.replaceAll('\r\n', '\n').split('\n');
    bool inCodeFence = false;
    for (final String rawLine in lines) {
      final String line = rawLine.trim();
      if (_fencePattern.hasMatch(line)) {
        inCodeFence = !inCodeFence;
        continue;
      }
      if (inCodeFence || line.isEmpty) {
        continue;
      }
      final RegExpMatch? defMatch = _definitionLinePattern.firstMatch(line);
      if (defMatch != null) {
        final String candidate = defMatch.group(1)!.trim();
        if (!candidate.contains('://')) {
          tryAdd(candidate);
        }
      }
    }

    // 3. Markdown headings (`#` / `##` / `###`)
    inCodeFence = false;
    for (final String rawLine in lines) {
      final String line = rawLine.trim();
      if (_fencePattern.hasMatch(line)) {
        inCodeFence = !inCodeFence;
        continue;
      }
      if (inCodeFence) {
        continue;
      }
      final RegExpMatch? headingMatch = _headingPattern.firstMatch(line);
      if (headingMatch != null) {
        tryAdd(headingMatch.group(2)!);
      }
    }

    return List<String>.unmodifiable(terms);
  }

  /// Persists a Markdown/plain-text handout and indexes it in `personal_fts`.
  ReadingDocument addDocument({
    required String title,
    required String body,
    String courseTag = '',
    DateTime? now,
  }) {
    final String cleanTitle = title.trim();
    final String cleanBody = body.replaceAll('\r\n', '\n').trim();
    final String cleanCourse = courseTag.trim();

    if (cleanTitle.isEmpty) {
      throw ArgumentError.value(title, 'title', 'document title must not be empty');
    }
    if (cleanBody.isEmpty) {
      throw ArgumentError.value(body, 'body', 'document body must not be empty');
    }

    final String tags = cleanCourse.isEmpty ? '' : 'course:$cleanCourse';
    final int id = db.transaction<int>(() {
      final int insertedId = db.insertMemoryItem(
        kind: docKind,
        title: cleanTitle,
        content: cleanBody,
        tags: tags,
        source: 'reading',
        confidence: 1.0,
        now: now,
      );
      final String ftsContent =
          cleanCourse.isEmpty ? cleanBody : '$cleanCourse\n$cleanBody';
      db.upsertFtsDocument(
        sourceType: docSourceType,
        sourceId: '$insertedId',
        title: cleanTitle,
        content: ftsContent,
      );
      return insertedId;
    });

    return getDocument(id)!;
  }

  /// Lists all persisted reading documents, optionally filtered by [courseTag].
  List<ReadingDocument> listDocuments({
    String? courseTag,
    int limit = 100,
  }) {
    final List<MemoryItemRecord> rows = db.listMemoryItems(
      kind: docKind,
      limit: limit,
    );
    final String filter = courseTag?.trim().toLowerCase() ?? '';
    final List<ReadingDocument> docs = <ReadingDocument>[];
    for (final MemoryItemRecord row in rows) {
      final ReadingDocument doc = _rowToDocument(row);
      if (filter.isNotEmpty && doc.courseTag.toLowerCase() != filter) {
        continue;
      }
      docs.add(doc);
    }
    return List<ReadingDocument>.unmodifiable(docs);
  }

  /// Returns a single reading document by [id], or `null` if missing.
  ReadingDocument? getDocument(int id) {
    final MemoryItemRecord? row = db.getMemoryItem(id);
    if (row == null || row.kind != docKind) {
      return null;
    }
    return _rowToDocument(row);
  }

  /// Deletes a reading document along with all of its annotations and FTS
  /// index entries inside a single transaction.
  bool deleteDocument(int id) {
    final ReadingDocument? existing = getDocument(id);
    if (existing == null) {
      return false;
    }
    return db.transaction<bool>(() {
      final List<ReadingAnnotation> notes = listAnnotations(id, limit: 1000);
      for (final ReadingAnnotation note in notes) {
        db.deleteMemoryItem(note.id);
        db.deleteFtsDocument(
          sourceType: noteSourceType,
          sourceId: '${note.id}',
        );
      }
      final bool deleted = db.deleteMemoryItem(id);
      db.deleteFtsDocument(
        sourceType: docSourceType,
        sourceId: '$id',
      );
      return deleted;
    });
  }

  /// Adds an annotation tied to [documentId] and [sectionTitle], syncing it to
  /// `personal_fts` under `sourceType: 'reading_note'`.
  ReadingAnnotation addAnnotation({
    required int documentId,
    required String sectionTitle,
    String quote = '',
    required String note,
    DateTime? now,
  }) {
    final ReadingDocument? doc = getDocument(documentId);
    if (doc == null) {
      throw StateError('Reading document not found: $documentId');
    }
    final String cleanNote = note.trim();
    if (cleanNote.isEmpty) {
      throw ArgumentError.value(note, 'note', 'annotation note must not be empty');
    }
    final String cleanSection = sectionTitle.trim().isEmpty
        ? ReadingS.defaultSectionHeading
        : sectionTitle.trim();
    final String cleanQuote = quote.trim();

    final String payloadJson = jsonEncode(<String, dynamic>{
      'doc_id': documentId,
      'section': cleanSection,
      'quote': cleanQuote,
      'note': cleanNote,
    });
    final String tags = 'doc:$documentId,section:$cleanSection';

    final int noteId = db.transaction<int>(() {
      final int insertedId = db.insertMemoryItem(
        kind: noteKind,
        title: cleanSection,
        content: payloadJson,
        tags: tags,
        source: 'reading',
        confidence: 1.0,
        now: now,
      );
      final String ftsBody = <String>[
        doc.title,
        cleanSection,
        if (cleanQuote.isNotEmpty) cleanQuote,
        cleanNote,
      ].join('\n');
      db.upsertFtsDocument(
        sourceType: noteSourceType,
        sourceId: '$insertedId',
        title: '${doc.title} · $cleanSection',
        content: ftsBody,
      );
      return insertedId;
    });

    final MemoryItemRecord row = db.getMemoryItem(noteId)!;
    return _rowToAnnotation(row)!;
  }

  /// Lists all annotations belonging to [docId].
  List<ReadingAnnotation> listAnnotations(int docId, {int limit = 200}) {
    final List<MemoryItemRecord> rows = db.listMemoryItems(
      kind: noteKind,
      limit: limit * 2,
    );
    final List<ReadingAnnotation> notes = <ReadingAnnotation>[];
    for (final MemoryItemRecord row in rows) {
      final ReadingAnnotation? parsed = _rowToAnnotation(row);
      if (parsed != null && parsed.documentId == docId) {
        notes.add(parsed);
        if (notes.length >= limit) {
          break;
        }
      }
    }
    return List<ReadingAnnotation>.unmodifiable(notes);
  }

  /// Deletes a single annotation and its `reading_note` FTS entry.
  bool deleteAnnotation(int annotationId) {
    final MemoryItemRecord? existing = db.getMemoryItem(annotationId);
    if (existing == null || existing.kind != noteKind) {
      return false;
    }
    return db.transaction<bool>(() {
      final bool deleted = db.deleteMemoryItem(annotationId);
      db.deleteFtsDocument(
        sourceType: noteSourceType,
        sourceId: '$annotationId',
      );
      return deleted;
    });
  }

  /// Searches across both persisted reading handouts (`reading_doc`) and
  /// companion reading annotations (`reading_note`) using `personal_fts`.
  List<PersonalSearchHit> searchDocumentsAndNotes(
    String query, {
    int limit = 20,
  }) {
    return db.searchPersonalFts(
      query,
      limit: limit,
      sourceTypes: const <String>{docSourceType, noteSourceType},
    );
  }

  /// Builds grounded prompt context for AI companion Q&A around a specific
  /// document section, including extracted key terms and user annotations.
  String buildSectionPromptContext(int docId, int sectionIndex) {
    final ReadingDocument? doc = getDocument(docId);
    if (doc == null) {
      throw StateError('Reading document not found: $docId');
    }
    if (doc.sections.isEmpty) {
      return <String>[
        ReadingS.promptContextHeader(
          doc.title,
          doc.courseTag,
          ReadingS.defaultSectionHeading,
        ),
        ReadingS.promptExcerptHeader,
        doc.body,
        ReadingS.promptAskFooter,
      ].join('\n\n');
    }

    final int clampedIndex = sectionIndex.clamp(0, doc.sections.length - 1);
    final ReadingSection section = doc.sections[clampedIndex];
    final List<ReadingAnnotation> sectionNotes = listAnnotations(docId)
        .where((ReadingAnnotation n) => n.sectionTitle == section.heading)
        .toList(growable: false);

    final StringBuffer buffer = StringBuffer();
    buffer.writeln(
      ReadingS.promptContextHeader(doc.title, doc.courseTag, section.heading),
    );
    if (section.keyTerms.isNotEmpty) {
      buffer.writeln(ReadingS.promptKeyTermsLine(section.keyTerms));
    }
    buffer.writeln();
    buffer.writeln(ReadingS.promptExcerptHeader);
    buffer.writeln(section.content.isEmpty ? section.heading : section.content);

    if (sectionNotes.isNotEmpty) {
      buffer.writeln();
      buffer.writeln(ReadingS.promptNotesHeader);
      for (final ReadingAnnotation item in sectionNotes) {
        if (item.quote.isNotEmpty) {
          buffer.writeln('> ${item.quote}');
        }
        buffer.writeln('- ${item.note}');
      }
    }

    buffer.writeln();
    buffer.write(ReadingS.promptAskFooter);
    return buffer.toString();
  }

  ReadingDocument _rowToDocument(MemoryItemRecord row) {
    final String courseTag = _extractCourseTag(row.tags);
    final List<ReadingSection> sections = parseMarkdownSections(row.content);
    final List<String> keyTerms = extractTerms(row.content, maxTerms: 8);
    return ReadingDocument(
      id: row.id,
      title: row.title.isEmpty ? ReadingS.untitledDocument : row.title,
      courseTag: courseTag,
      body: row.content,
      sections: sections,
      keyTerms: keyTerms,
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
    );
  }

  static String _extractCourseTag(String tags) {
    for (final String part in tags.split(',')) {
      final String trimmed = part.trim();
      if (trimmed.startsWith('course:')) {
        return trimmed.substring('course:'.length).trim();
      }
    }
    return '';
  }

  static ReadingAnnotation? _rowToAnnotation(MemoryItemRecord row) {
    int? docId;
    String section = row.title;
    String quote = '';
    String note = row.content;

    try {
      final Object? decoded = jsonDecode(row.content);
      if (decoded is Map<String, dynamic>) {
        docId = (decoded['doc_id'] as num?)?.toInt();
        final Object? secVal = decoded['section'];
        if (secVal is String && secVal.trim().isNotEmpty) {
          section = secVal.trim();
        }
        final Object? quoteVal = decoded['quote'];
        if (quoteVal is String) {
          quote = quoteVal.trim();
        }
        final Object? noteVal = decoded['note'];
        if (noteVal is String) {
          note = noteVal.trim();
        }
      }
    } on FormatException {
      // Fallback to tag parsing for legacy/plain entries.
    }

    if (docId == null) {
      for (final String part in row.tags.split(',')) {
        final String trimmed = part.trim();
        if (trimmed.startsWith('doc:')) {
          docId = int.tryParse(trimmed.substring('doc:'.length).trim());
          break;
        }
      }
    }
    if (docId == null) {
      return null;
    }

    return ReadingAnnotation(
      id: row.id,
      documentId: docId,
      sectionTitle: section.isEmpty ? ReadingS.defaultSectionHeading : section,
      quote: quote,
      note: note,
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
    );
  }
}

class _MutableSection {
  _MutableSection({
    required this.heading,
    required this.level,
  });

  final String heading;
  final int level;
  final List<String> lines = <String>[];
}
