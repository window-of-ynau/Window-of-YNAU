// Anti-hallucination academic citation formatter and validator.
// Supports GB/T 7714-2015 (bilingual zh/en) and APA 7th edition.

import '../../l10n/paper_strings.dart';
import 'paper_models.dart';

final RegExp _cjkPattern = RegExp(r'[\u4e00-\u9fff]');
final RegExp _trailingPeriodPattern = RegExp(r'[.。]+$');
final RegExp _whitespacePattern = RegExp(r'\s+');
final RegExp _inlineCitationGroupPattern = RegExp(
  r'\[(@[^\s;\[\]@]+(?:\s*;\s*@[^\s;\[\]@]+)*)\]',
);

/// Thrown when strict citation rendering encounters unbound keys or missing local papers.
class UnverifiedCitationException implements Exception {
  const UnverifiedCitationException(this.report, [this.message = '']);

  final CitationValidationReport report;
  final String message;

  @override
  String toString() {
    if (message.isNotEmpty) {
      return 'UnverifiedCitationException: $message';
    }
    final List<String> reasons = <String>[];
    if (report.unboundKeys.isNotEmpty) {
      reasons.add('unbound keys: ${report.unboundKeys.join(', ')}');
    }
    if (report.missingPaperIds.isNotEmpty) {
      reasons.add('missing papers: ${report.missingPaperIds.join(', ')}');
    }
    return 'UnverifiedCitationException(${reasons.join('; ')})';
  }
}

/// Deterministic bibliography and inline citation formatter (GB/T 7714-2015 & APA 7th).
class CitationFormatter {
  const CitationFormatter._();

  /// Returns true when the paper's title or authors primarily contain CJK characters.
  static bool isPrimarilyChinese(PaperRecord paper) {
    if (_cjkPattern.hasMatch(paper.title)) {
      return true;
    }
    for (final String author in paper.authors) {
      if (_cjkPattern.hasMatch(author)) {
        return true;
      }
    }
    return false;
  }

  /// Formats a [PaperRecord] in GB/T 7714-2015 format.
  static String formatGbT7714(PaperRecord paper, {int? index}) {
    final bool isZh = isPrimarilyChinese(paper);
    final List<String> cleanAuthors = paper.authors
        .map((String a) => a.trim())
        .where((String a) => a.isNotEmpty)
        .toList(growable: false);

    final String prefix = index != null ? '[$index] ' : '';
    final List<String> segments = <String>[];

    if (cleanAuthors.isNotEmpty) {
      if (cleanAuthors.length <= 3) {
        segments.add(cleanAuthors.join(', '));
      } else {
        final String etAl = isZh ? PaperS.gbEtAlZh : PaperS.gbEtAlEn;
        segments.add('${cleanAuthors.take(3).join(', ')}, $etAl');
      }
    }

    final String cleanTitle = _stripTrailingPeriod(paper.title.trim());
    final String titleText =
        cleanTitle.isNotEmpty ? cleanTitle : PaperS.untitledPaper;
    final String cleanVenue = _stripTrailingPeriod(paper.venue.trim());
    final bool isArxivPreprint =
        paper.normalizedArxivId.isNotEmpty && cleanVenue.isEmpty;
    final String typeTag = isArxivPreprint ? '[EB/OL]' : '[J]';
    segments.add('$titleText$typeTag');

    if (cleanVenue.isNotEmpty && paper.year != null) {
      segments.add('$cleanVenue, ${paper.year}');
    } else if (cleanVenue.isNotEmpty) {
      segments.add(cleanVenue);
    } else if (paper.year != null) {
      segments.add('${paper.year}');
    }

    final String normDoi = paper.normalizedDoi;
    final String normArxiv = paper.normalizedArxivId;
    final String cleanUrl = paper.url.trim();
    if (normDoi.isNotEmpty) {
      segments.add('DOI: $normDoi');
    } else if (normArxiv.isNotEmpty) {
      segments.add('arXiv:$normArxiv');
    } else if (cleanUrl.isNotEmpty) {
      segments.add(cleanUrl);
    }

    final String body = segments
        .map((String s) => _stripTrailingPeriod(s.trim()))
        .where((String s) => s.isNotEmpty)
        .join('. ');

    return '$prefix$body.';
  }

  /// Formats a [PaperRecord] in APA 7th edition reference list format.
  static String formatApa7(PaperRecord paper) {
    final List<String> formattedAuthors = paper.authors
        .map((String a) => _formatApaAuthor(a))
        .where((String a) => a.isNotEmpty)
        .toList(growable: false);

    final String yearToken =
        paper.year != null ? '(${paper.year})' : '(${PaperS.noDateEn})';
    final String cleanTitle = _stripTrailingPeriod(paper.title.trim());
    final String titleText =
        cleanTitle.isNotEmpty ? cleanTitle : PaperS.untitledPaper;
    final String cleanVenue = _stripTrailingPeriod(paper.venue.trim());

    final StringBuffer buffer = StringBuffer();

    if (formattedAuthors.isNotEmpty) {
      final String authorLine = _joinApaAuthors(formattedAuthors);
      buffer.write(authorLine);
      if (!authorLine.endsWith('.')) {
        buffer.write('.');
      }
      buffer.write(' $yearToken. $titleText.');
    } else {
      buffer.write('$titleText. $yearToken.');
    }

    if (cleanVenue.isNotEmpty) {
      buffer.write(' $cleanVenue.');
    } else if (paper.normalizedArxivId.isNotEmpty) {
      buffer.write(' arXiv.');
    }

    final String normDoi = paper.normalizedDoi;
    final String cleanUrl = paper.url.trim();
    final String normArxiv = paper.normalizedArxivId;
    if (normDoi.isNotEmpty) {
      buffer.write(' https://doi.org/$normDoi');
    } else if (cleanUrl.isNotEmpty) {
      buffer.write(' $cleanUrl');
    } else if (normArxiv.isNotEmpty) {
      buffer.write(' https://arxiv.org/abs/$normArxiv');
    }

    return buffer.toString().trim();
  }

  /// Formats an inline parenthetical APA 7th citation such as `(Smith, 2024)`.
  static String formatInlineApa7(PaperRecord paper) {
    return '(${formatInlineApa7Inner(paper)})';
  }

  /// Formats the inner body of an APA 7th parenthetical citation without outer parentheses.
  static String formatInlineApa7Inner(PaperRecord paper) {
    final String yearStr =
        paper.year != null ? '${paper.year}' : PaperS.noDateEn;
    final List<String> cleanAuthors = paper.authors
        .map((String a) => a.trim())
        .where((String a) => a.isNotEmpty)
        .toList(growable: false);

    if (cleanAuthors.isEmpty) {
      final String shortTitle = _stripTrailingPeriod(paper.title.trim());
      final String fallback = shortTitle.length > 24
          ? '${shortTitle.substring(0, 24)}...'
          : (shortTitle.isNotEmpty ? shortTitle : PaperS.untitledPaper);
      return '$fallback, $yearStr';
    }

    if (cleanAuthors.length == 1) {
      return '${_extractInlineSurname(cleanAuthors.first)}, $yearStr';
    }
    if (cleanAuthors.length == 2) {
      return '${_extractInlineSurname(cleanAuthors[0])} & ${_extractInlineSurname(cleanAuthors[1])}, $yearStr';
    }
    final String firstSurname = _extractInlineSurname(cleanAuthors.first);
    if (_cjkPattern.hasMatch(firstSurname)) {
      return '$firstSurname ${PaperS.gbEtAlZh}, $yearStr';
    }
    return '$firstSurname et al., $yearStr';
  }

  /// Formats a [PaperRecord] using the requested [style].
  static String format(
    PaperRecord paper,
    CitationStyle style, {
    int? index,
  }) {
    switch (style) {
      case CitationStyle.gbT7714:
        return formatGbT7714(paper, index: index);
      case CitationStyle.apa7:
        return formatApa7(paper);
    }
  }

  static String _formatApaAuthor(String raw) {
    final String trimmed = raw.trim().replaceAll(_whitespacePattern, ' ');
    if (trimmed.isEmpty) {
      return '';
    }
    // Keep CJK author names intact.
    if (_cjkPattern.hasMatch(trimmed)) {
      return trimmed;
    }

    if (trimmed.contains(',')) {
      final List<String> parts = trimmed.split(',');
      final String surname = parts.first.trim();
      final String given = parts.skip(1).join(' ').trim();
      final String initials = _buildInitials(given);
      if (initials.isEmpty) {
        return surname;
      }
      return '$surname, $initials';
    }

    final List<String> tokens = trimmed.split(' ');
    if (tokens.length == 1) {
      return tokens.first;
    }
    final String surname = tokens.last;
    final String given = tokens.sublist(0, tokens.length - 1).join(' ');
    final String initials = _buildInitials(given);
    if (initials.isEmpty) {
      return surname;
    }
    return '$surname, $initials';
  }

  static String _buildInitials(String given) {
    final List<String> tokens = given
        .trim()
        .split(_whitespacePattern)
        .where((String t) => t.isNotEmpty)
        .toList(growable: false);
    if (tokens.isEmpty) {
      return '';
    }
    final List<String> initials = <String>[];
    for (final String token in tokens) {
      if (token.contains('-')) {
        final List<String> subParts = token
            .split('-')
            .where((String p) => p.isNotEmpty)
            .map((String p) => '${p[0].toUpperCase()}.')
            .toList(growable: false);
        if (subParts.isNotEmpty) {
          initials.add(subParts.join('-'));
        }
      } else {
        final String stripped = token.replaceAll('.', '');
        if (stripped.isNotEmpty) {
          initials.add('${stripped[0].toUpperCase()}.');
        }
      }
    }
    return initials.join(' ');
  }

  static String _joinApaAuthors(List<String> authors) {
    if (authors.length == 1) {
      return authors.first;
    }
    if (authors.length == 2) {
      return '${authors[0]}, & ${authors[1]}';
    }
    if (authors.length <= 20) {
      final String head = authors.sublist(0, authors.length - 1).join(', ');
      return '$head, & ${authors.last}';
    }
    // APA 7th rule for 21+ authors: first 19 authors, ellipsis, final author.
    final String head = authors.take(19).join(', ');
    return '$head, ... ${authors.last}';
  }

  static String _extractInlineSurname(String raw) {
    final String trimmed = raw.trim().replaceAll(_whitespacePattern, ' ');
    if (_cjkPattern.hasMatch(trimmed)) {
      return trimmed;
    }
    if (trimmed.contains(',')) {
      return trimmed.split(',').first.trim();
    }
    final List<String> parts = trimmed.split(' ');
    return parts.isNotEmpty ? parts.last : trimmed;
  }

  static String _stripTrailingPeriod(String text) {
    return text.replaceFirst(_trailingPeriodPattern, '').trim();
  }
}

/// Validates inline `[@key]` citations against bound local library entries
/// and renders verified Markdown with an auto-generated bibliography.
class CitationValidator {
  const CitationValidator._();

  /// Extracts distinct inline citation keys from `[@key]` and `[@k1; @k2]` in appearance order.
  static List<String> extractInlineKeys(String markdown) {
    final List<String> ordered = <String>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch match
        in _inlineCitationGroupPattern.allMatches(markdown)) {
      final String groupBody = match.group(1) ?? '';
      for (final String key in _parseGroupKeys(groupBody)) {
        if (seen.add(key)) {
          ordered.add(key);
        }
      }
    }
    return List<String>.unmodifiable(ordered);
  }

  /// Validates every inline citation in [draftMd] against [citations] and [papersById].
  /// Any unbound key or missing paper in [papersById] sets [CitationValidationReport.valid] to false.
  static CitationValidationReport validate({
    required String draftMd,
    required Map<String, PaperRecord> papersById,
    required List<WritingCitationRecord> citations,
    CitationStyle style = CitationStyle.gbT7714,
  }) {
    final Map<String, WritingCitationRecord> byKey =
        <String, WritingCitationRecord>{};
    final List<String> boundKeys = <String>[];
    for (final WritingCitationRecord citation in citations) {
      if (!byKey.containsKey(citation.citeKey)) {
        byKey[citation.citeKey] = citation;
        boundKeys.add(citation.citeKey);
      }
    }

    final List<String> citedKeys = extractInlineKeys(draftMd);
    final Set<String> citedSet = citedKeys.toSet();

    final List<String> unboundKeys = <String>[];
    final List<String> missingPaperIds = <String>[];
    final Set<String> missingPaperIdSet = <String>{};
    final List<ResolvedCitation> orderedReferences = <ResolvedCitation>[];

    int nextIndex = 1;
    for (final String key in citedKeys) {
      final WritingCitationRecord? binding = byKey[key];
      if (binding == null) {
        unboundKeys.add(key);
        continue;
      }
      final PaperRecord? paper = papersById[binding.paperId];
      if (paper == null) {
        if (missingPaperIdSet.add(binding.paperId)) {
          missingPaperIds.add(binding.paperId);
        }
        continue;
      }
      final int idx = nextIndex;
      nextIndex += 1;
      orderedReferences.add(
        ResolvedCitation(
          index: idx,
          citeKey: key,
          citation: binding,
          paper: paper,
          formattedReference: CitationFormatter.format(
            paper,
            style,
            index: idx,
          ),
          inlineText: style == CitationStyle.gbT7714
              ? '[$idx]'
              : CitationFormatter.formatInlineApa7(paper),
        ),
      );
    }

    // Also flag any bound citation whose paper record has disappeared from local DB.
    for (final WritingCitationRecord binding in citations) {
      if (!papersById.containsKey(binding.paperId) &&
          missingPaperIdSet.add(binding.paperId)) {
        missingPaperIds.add(binding.paperId);
      }
    }

    final List<String> unusedKeys = boundKeys
        .where((String k) => !citedSet.contains(k))
        .toList(growable: false);

    final bool valid = unboundKeys.isEmpty && missingPaperIds.isEmpty;

    return CitationValidationReport(
      valid: valid,
      citedKeys: citedKeys,
      boundKeys: List<String>.unmodifiable(boundKeys),
      unboundKeys: List<String>.unmodifiable(unboundKeys),
      unusedKeys: List<String>.unmodifiable(unusedKeys),
      missingPaperIds: List<String>.unmodifiable(missingPaperIds),
      orderedReferences: List<ResolvedCitation>.unmodifiable(orderedReferences),
    );
  }

  /// Replaces valid `[@key]` tokens with numbered `[1]` (GB/T 7714) or `(Author, Year)` (APA 7th)
  /// in appearance order and appends a verified bibliography section.
  /// Throws [UnverifiedCitationException] when [strict] is true and validation fails.
  static String renderVerifiedMarkdown(
    WritingProjectRecord project,
    Map<String, PaperRecord> papersById,
    List<WritingCitationRecord> citations, {
    bool strict = true,
    bool includeTitle = true,
  }) {
    final CitationValidationReport report = validate(
      draftMd: project.draftMd,
      papersById: papersById,
      citations: citations,
      style: project.citationStyle,
    );
    if (strict && !report.valid) {
      throw UnverifiedCitationException(report);
    }

    final Map<String, ResolvedCitation> resolvedByKey =
        <String, ResolvedCitation>{
      for (final ResolvedCitation ref in report.orderedReferences)
        ref.citeKey: ref,
    };

    final String renderedBody = project.draftMd.replaceAllMapped(
      _inlineCitationGroupPattern,
      (Match match) {
        final String groupBody = match.group(1) ?? '';
        final List<String> keys = _parseGroupKeys(groupBody);
        if (keys.isEmpty) {
          return match.group(0) ?? '';
        }

        if (project.citationStyle == CitationStyle.gbT7714) {
          final List<String> parts = <String>[];
          bool allResolved = true;
          for (final String key in keys) {
            final ResolvedCitation? resolved = resolvedByKey[key];
            if (resolved == null) {
              allResolved = false;
              parts.add('@$key');
            } else {
              parts.add('${resolved.index}');
            }
          }
          if (!allResolved) {
            return '[${parts.join('; ')}]';
          }
          return '[${parts.join(', ')}]';
        }

        // APA 7th inline parenthetical citation.
        final List<String> innerParts = <String>[];
        bool allResolved = true;
        for (final String key in keys) {
          final ResolvedCitation? resolved = resolvedByKey[key];
          if (resolved == null) {
            allResolved = false;
            innerParts.add('@$key');
          } else {
            innerParts.add(
              CitationFormatter.formatInlineApa7Inner(resolved.paper),
            );
          }
        }
        if (!allResolved) {
          return '[${innerParts.join('; ')}]';
        }
        return '(${innerParts.join('; ')})';
      },
    ).trim();

    final StringBuffer out = StringBuffer();
    final String cleanTitle = project.title.trim();
    if (includeTitle && cleanTitle.isNotEmpty) {
      final bool bodyAlreadyStartsWithTitle =
          renderedBody.startsWith('# $cleanTitle') ||
              renderedBody.startsWith('#$cleanTitle');
      if (!bodyAlreadyStartsWithTitle) {
        out.writeln('# $cleanTitle');
        out.writeln();
      }
    }

    if (renderedBody.isNotEmpty) {
      out.writeln(renderedBody);
    }

    if (report.orderedReferences.isNotEmpty) {
      if (out.isNotEmpty) {
        out.writeln();
      }
      final String refHeading =
          project.citationStyle == CitationStyle.gbT7714
              ? PaperS.referencesHeadingZh
              : PaperS.referencesHeadingEn;
      out.writeln('## $refHeading');
      out.writeln();
      for (final ResolvedCitation ref in report.orderedReferences) {
        out.writeln(ref.formattedReference);
      }
    }

    return out.toString().trimRight();
  }

  static List<String> _parseGroupKeys(String groupBody) {
    final List<String> keys = <String>[];
    for (final String rawToken in groupBody.split(';')) {
      final String trimmed = rawToken.trim();
      if (trimmed.startsWith('@') && trimmed.length > 1) {
        keys.add(trimmed.substring(1).trim());
      }
    }
    return keys;
  }
}
