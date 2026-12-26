// Pure-Dart data models and canonicalization helpers for Wave 3 Track 3B
// (Academic paper search, local literature repository, anti-hallucination
// citation engine, and Markdown/OOXML .docx exporter).

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Supported academic citation formatting standards.
enum CitationStyle {
  gbT7714('gb-t-7714'),
  apa7('apa-7');

  const CitationStyle(this.wireValue);

  final String wireValue;

  static CitationStyle fromWireValue(String? raw) {
    final String normalized = (raw ?? '').trim().toLowerCase();
    switch (normalized) {
      case 'apa-7':
      case 'apa7':
      case 'apa_7':
        return CitationStyle.apa7;
      case 'gb-t-7714':
      case 'gbt7714':
      case 'gb_t_7714':
      default:
        return CitationStyle.gbT7714;
    }
  }
}

/// Supported upstream open academic metadata sources.
enum AcademicSource {
  openAlex('openalex'),
  crossref('crossref'),
  arxiv('arxiv');

  const AcademicSource(this.wireValue);

  final String wireValue;

  static AcademicSource? fromWireValue(String? raw) {
    final String normalized = (raw ?? '').trim().toLowerCase();
    for (final AcademicSource value in AcademicSource.values) {
      if (value.wireValue == normalized) {
        return value;
      }
    }
    return null;
  }
}

final RegExp _doiPrefixPattern = RegExp(
  r'^(?:https?://(?:dx\.)?doi\.org/|doi:\s*)',
  caseSensitive: false,
);

final RegExp _arxivPrefixPattern = RegExp(
  r'^(?:https?://arxiv\.org/(?:abs|pdf)/|arxiv:\s*)',
  caseSensitive: false,
);

final RegExp _arxivVersionPattern = RegExp(r'v\d+$', caseSensitive: false);
final RegExp _nonDedupTitleCharPattern = RegExp(r'[^a-z0-9\u4e00-\u9fff]');
final RegExp _tagSplitPattern = RegExp(r'[,;\n]+');

/// Canonicalizes a DOI by stripping resolver URLs / `doi:` prefix and lowercasing.
String normalizeDoi(String raw) {
  final String trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return '';
  }
  return trimmed.replaceFirst(_doiPrefixPattern, '').trim().toLowerCase();
}

/// Canonicalizes an arXiv identifier by stripping URL/prefix, `.pdf`, and `vN` version.
String normalizeArxivId(String raw) {
  String value = raw.trim();
  if (value.isEmpty) {
    return '';
  }
  value = value.replaceFirst(_arxivPrefixPattern, '').trim();
  final int queryIdx = value.indexOf('?');
  if (queryIdx >= 0) {
    value = value.substring(0, queryIdx);
  }
  if (value.toLowerCase().endsWith('.pdf')) {
    value = value.substring(0, value.length - 4);
  }
  value = value.replaceFirst(_arxivVersionPattern, '').trim();
  return value.toLowerCase();
}

/// Canonicalizes a paper title to lowercase ASCII alphanumeric + CJK characters for dedup.
String normalizePaperTitleForDedup(String title) {
  return title.toLowerCase().replaceAll(_nonDedupTitleCharPattern, '');
}

/// Parses a comma/semicolon-separated tag string into deduplicated trimmed tags.
List<String> parsePaperTags(String raw) {
  if (raw.trim().isEmpty) {
    return const <String>[];
  }
  final List<String> result = <String>[];
  final Set<String> seen = <String>{};
  for (final String part in raw.split(_tagSplitPattern)) {
    final String cleaned = part.trim();
    if (cleaned.isNotEmpty && seen.add(cleaned.toLowerCase())) {
      result.add(cleaned);
    }
  }
  return List<String>.unmodifiable(result);
}

/// Generates a deterministic paper ID from canonical identifiers or title+year.
String buildDeterministicPaperId({
  String doi = '',
  String arxivId = '',
  String title = '',
  int? year,
}) {
  final String normDoi = normalizeDoi(doi);
  if (normDoi.isNotEmpty) {
    final String digest =
        sha256.convert(utf8.encode('doi:$normDoi')).toString().substring(0, 16);
    return 'paper_doi_$digest';
  }
  final String normArxiv = normalizeArxivId(arxivId);
  if (normArxiv.isNotEmpty) {
    final String digest = sha256
        .convert(utf8.encode('arxiv:$normArxiv'))
        .toString()
        .substring(0, 16);
    return 'paper_arxiv_$digest';
  }
  final String normTitle = normalizePaperTitleForDedup(title);
  final String seed = 'title:$normTitle::${year ?? ''}';
  final String digest =
      sha256.convert(utf8.encode(seed)).toString().substring(0, 16);
  return 'paper_$digest';
}

/// Local or remote academic paper record.
class PaperRecord {
  const PaperRecord({
    required this.id,
    this.doi = '',
    this.arxivId = '',
    required this.title,
    this.authors = const <String>[],
    this.year,
    this.venue = '',
    this.abstractText = '',
    this.url = '',
    this.localPath = '',
    this.tags = const <String>[],
    this.createdAt = '',
    this.updatedAt = '',
    this.source,
  });

  final String id;
  final String doi;
  final String arxivId;
  final String title;
  final List<String> authors;
  final int? year;
  final String venue;
  final String abstractText;
  final String url;
  final String localPath;
  final List<String> tags;
  final String createdAt;
  final String updatedAt;

  /// Explicit upstream source metadata when produced by [AcademicSearchClient].
  final AcademicSource? source;

  /// Canonical lowercase DOI without resolver URL prefix.
  String get normalizedDoi => normalizeDoi(doi);

  /// Canonical lowercase arXiv ID without URL prefix or `vN` version suffix.
  String get normalizedArxivId => normalizeArxivId(arxivId);

  /// Comma-joined tags representation matching the SQLite `papers.tags` column.
  String get tagsCsv => tags.join(', ');

  /// Source metadata helper: returns explicit [source] or infers it from identifiers/URL.
  AcademicSource? get resolvedSource {
    if (source != null) {
      return source;
    }
    if (normalizedArxivId.isNotEmpty ||
        url.toLowerCase().contains('arxiv.org')) {
      return AcademicSource.arxiv;
    }
    if (url.toLowerCase().contains('openalex.org')) {
      return AcademicSource.openAlex;
    }
    if (normalizedDoi.isNotEmpty) {
      return AcademicSource.crossref;
    }
    return null;
  }

  /// Human-readable source label for metadata display.
  String get sourceLabel {
    final AcademicSource? resolved = resolvedSource;
    if (resolved == null) {
      return 'local';
    }
    switch (resolved) {
      case AcademicSource.openAlex:
        return 'OpenAlex';
      case AcademicSource.crossref:
        return 'Crossref';
      case AcademicSource.arxiv:
        return 'arXiv';
    }
  }

  PaperRecord copyWith({
    String? id,
    String? doi,
    String? arxivId,
    String? title,
    List<String>? authors,
    int? year,
    bool clearYear = false,
    String? venue,
    String? abstractText,
    String? url,
    String? localPath,
    List<String>? tags,
    String? createdAt,
    String? updatedAt,
    AcademicSource? source,
  }) {
    return PaperRecord(
      id: id ?? this.id,
      doi: doi ?? this.doi,
      arxivId: arxivId ?? this.arxivId,
      title: title ?? this.title,
      authors: authors ?? this.authors,
      year: clearYear ? null : (year ?? this.year),
      venue: venue ?? this.venue,
      abstractText: abstractText ?? this.abstractText,
      url: url ?? this.url,
      localPath: localPath ?? this.localPath,
      tags: tags ?? this.tags,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      source: source ?? this.source,
    );
  }
}

/// Reading note attached to a local paper (`paper_notes` table).
class PaperNoteRecord {
  const PaperNoteRecord({
    required this.id,
    required this.paperId,
    this.section = '',
    required this.content,
    this.pageRef = '',
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final String paperId;
  final String section;
  final String content;
  final String pageRef;
  final String createdAt;
  final String updatedAt;

  PaperNoteRecord copyWith({
    int? id,
    String? paperId,
    String? section,
    String? content,
    String? pageRef,
    String? createdAt,
    String? updatedAt,
  }) {
    return PaperNoteRecord(
      id: id ?? this.id,
      paperId: paperId ?? this.paperId,
      section: section ?? this.section,
      content: content ?? this.content,
      pageRef: pageRef ?? this.pageRef,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// Academic writing project (`writing_projects` table).
class WritingProjectRecord {
  const WritingProjectRecord({
    required this.id,
    required this.title,
    this.citationStyle = CitationStyle.gbT7714,
    this.outlineMd = '',
    this.draftMd = '',
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final CitationStyle citationStyle;
  final String outlineMd;
  final String draftMd;
  final String createdAt;
  final String updatedAt;

  WritingProjectRecord copyWith({
    String? id,
    String? title,
    CitationStyle? citationStyle,
    String? outlineMd,
    String? draftMd,
    String? createdAt,
    String? updatedAt,
  }) {
    return WritingProjectRecord(
      id: id ?? this.id,
      title: title ?? this.title,
      citationStyle: citationStyle ?? this.citationStyle,
      outlineMd: outlineMd ?? this.outlineMd,
      draftMd: draftMd ?? this.draftMd,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// Explicit binding between a writing project and a verified local paper (`writing_citations`).
class WritingCitationRecord {
  const WritingCitationRecord({
    required this.projectId,
    required this.paperId,
    required this.citeKey,
    this.note = '',
    required this.createdAt,
  });

  final String projectId;
  final String paperId;
  final String citeKey;
  final String note;
  final String createdAt;
}

/// Multi-source academic search result with fault-tolerant per-source error map.
class PaperSearchResult {
  const PaperSearchResult({
    required this.hits,
    required this.sourceErrors,
  });

  final List<PaperRecord> hits;
  final Map<AcademicSource, String> sourceErrors;

  bool get hasErrors => sourceErrors.isNotEmpty;
}

/// Single verified citation resolved in appearance order.
class ResolvedCitation {
  const ResolvedCitation({
    required this.index,
    required this.citeKey,
    required this.citation,
    required this.paper,
    required this.formattedReference,
    required this.inlineText,
  });

  final int index;
  final String citeKey;
  final WritingCitationRecord citation;
  final PaperRecord paper;
  final String formattedReference;
  final String inlineText;
}

/// Anti-hallucination citation validation report for a writing draft.
class CitationValidationReport {
  const CitationValidationReport({
    required this.valid,
    required this.citedKeys,
    required this.boundKeys,
    required this.unboundKeys,
    required this.unusedKeys,
    required this.missingPaperIds,
    required this.orderedReferences,
  });

  final bool valid;
  final List<String> citedKeys;
  final List<String> boundKeys;
  final List<String> unboundKeys;
  final List<String> unusedKeys;
  final List<String> missingPaperIds;
  final List<ResolvedCitation> orderedReferences;
}
