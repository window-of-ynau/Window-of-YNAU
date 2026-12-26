// Pure-Dart multi-source bilingual academic paper search client.
// Supports OpenAlex, Crossref, and arXiv (Atom XML) with parallel execution,
// fault isolation, cross-source deduplication, and field merging.

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'paper_models.dart';

final RegExp _whitespaceCollapse = RegExp(r'\s+');
final RegExp _htmlTagPattern = RegExp(r'<[^>]+>');
final RegExp _cjkCharPattern = RegExp(r'[\u4e00-\u9fff]');
final RegExp _xmlEntryPattern = RegExp(
  r'<entry\b[^>]*>([\s\S]*?)</entry>',
  caseSensitive: false,
);
final RegExp _xmlAuthorBlockPattern = RegExp(
  r'<author\b[^>]*>([\s\S]*?)</author>',
  caseSensitive: false,
);
final RegExp _xmlLinkTagPattern = RegExp(
  r'<link\b([^>]*)/?>',
  caseSensitive: false,
);
final RegExp _xmlAttrPattern = RegExp(
  r'''([a-zA-Z0-9_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
);
final RegExp _yearPrefixPattern = RegExp(r'^\s*(\d{4})');
final RegExp _numericCharEntityPattern = RegExp(r'&#(\d+);');
final RegExp _hexCharEntityPattern = RegExp(r'&#x([0-9a-fA-F]+);');

/// Pure-Dart academic search client across OpenAlex, Crossref, and arXiv.
class AcademicSearchClient {
  AcademicSearchClient({
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 15),
    this.userAgent = 'YunongAcademicClient/2.0 (mailto:yunong-app@ynau.edu.cn)',
  })  : _httpClient = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  final http.Client _httpClient;
  final bool _ownsClient;
  final Duration timeout;
  final String userAgent;

  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }

  /// Queries all enabled [sources] in parallel, deduplicates hits across sources,
  /// merges missing fields, and isolates individual source failures in [PaperSearchResult.sourceErrors].
  Future<PaperSearchResult> search(
    String query, {
    Set<AcademicSource> sources = const <AcademicSource>{
      AcademicSource.openAlex,
      AcademicSource.crossref,
      AcademicSource.arxiv,
    },
    int limitPerSource = 10,
  }) async {
    final String trimmed = query.trim();
    if (trimmed.isEmpty || sources.isEmpty || limitPerSource <= 0) {
      return const PaperSearchResult(
        hits: <PaperRecord>[],
        sourceErrors: <AcademicSource, String>{},
      );
    }

    // Preserve deterministic source iteration order.
    final List<AcademicSource> orderedSources = AcademicSource.values
        .where(sources.contains)
        .toList(growable: false);

    final Map<AcademicSource, List<PaperRecord>> perSourceHits =
        <AcademicSource, List<PaperRecord>>{};
    final Map<AcademicSource, String> sourceErrors =
        <AcademicSource, String>{};

    await Future.wait<void>(
      orderedSources.map((AcademicSource source) async {
        try {
          final List<PaperRecord> hits = await _querySingleSource(
            source,
            trimmed,
            limitPerSource,
          );
          perSourceHits[source] = hits;
        } catch (err) {
          sourceErrors[source] = err.toString();
        }
      }),
    );

    final List<PaperRecord> combined = <PaperRecord>[];
    for (final AcademicSource source in orderedSources) {
      final List<PaperRecord>? list = perSourceHits[source];
      if (list != null) {
        combined.addAll(list);
      }
    }

    final List<PaperRecord> deduplicated = deduplicateAndMerge(combined);
    return PaperSearchResult(
      hits: List<PaperRecord>.unmodifiable(deduplicated),
      sourceErrors: Map<AcademicSource, String>.unmodifiable(sourceErrors),
    );
  }

  Future<List<PaperRecord>> _querySingleSource(
    AcademicSource source,
    String query,
    int limit,
  ) {
    switch (source) {
      case AcademicSource.openAlex:
        return _searchOpenAlex(query, limit);
      case AcademicSource.crossref:
        return _searchCrossref(query, limit);
      case AcademicSource.arxiv:
        return _searchArxiv(query, limit);
    }
  }

  Map<String, String> get _defaultHeaders => <String, String>{
        'User-Agent': userAgent,
        'Accept': 'application/json, application/atom+xml, text/xml;q=0.9',
      };

  Future<http.Response> _get(Uri uri) async {
    final http.Response response = await _httpClient
        .get(uri, headers: _defaultHeaders)
        .timeout(timeout);
    if (response.statusCode != 200) {
      throw StateError('HTTP ${response.statusCode} from ${uri.host}');
    }
    return response;
  }

  // ---------------------------------------------------------------------------
  // OpenAlex
  // ---------------------------------------------------------------------------

  Future<List<PaperRecord>> _searchOpenAlex(String query, int limit) async {
    final Uri uri = Uri.https(
      'api.openalex.org',
      '/works',
      <String, String>{
        'search': query,
        'per-page': '$limit',
      },
    );
    final http.Response response = await _get(uri);
    final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Invalid OpenAlex JSON payload');
    }
    final Object? rawResults = decoded['results'];
    if (rawResults is! List<Object?>) {
      return const <PaperRecord>[];
    }

    final List<PaperRecord> papers = <PaperRecord>[];
    for (final Object? item in rawResults) {
      if (item is! Map<String, Object?>) {
        continue;
      }
      final PaperRecord? parsed = parseOpenAlexWork(item);
      if (parsed != null) {
        papers.add(parsed);
      }
    }
    return papers;
  }

  /// Parses a single OpenAlex work JSON object into a [PaperRecord].
  static PaperRecord? parseOpenAlexWork(Map<String, Object?> work) {
    final String title = _cleanInlineText(
      _asString(work['display_name']).isNotEmpty
          ? _asString(work['display_name'])
          : _asString(work['title']),
    );
    if (title.isEmpty) {
      return null;
    }

    final String doi = normalizeDoi(_asString(work['doi']));
    final Map<String, Object?>? primaryLocation =
        _asMap(work['primary_location']);
    final Map<String, Object?>? sourceObj =
        _asMap(primaryLocation?['source']) ?? _asMap(work['host_venue']);
    final Map<String, Object?>? openAccess = _asMap(work['open_access']);

    final String venue = _cleanInlineText(_asString(sourceObj?['display_name']));
    final String landingUrl = _asString(primaryLocation?['landing_page_url']);
    final String oaUrl = _asString(openAccess?['oa_url']);
    final String fallbackUrl =
        doi.isNotEmpty ? 'https://doi.org/$doi' : _asString(work['id']);
    final String url = landingUrl.isNotEmpty
        ? landingUrl
        : (oaUrl.isNotEmpty ? oaUrl : fallbackUrl);

    String arxivId = '';
    final Map<String, Object?>? ids = _asMap(work['ids']);
    final String rawArxiv = _asString(ids?['arxiv']);
    if (rawArxiv.isNotEmpty) {
      arxivId = normalizeArxivId(rawArxiv);
    } else if (url.toLowerCase().contains('arxiv.org/')) {
      arxivId = normalizeArxivId(url);
    }

    final List<String> authors = <String>[];
    final Object? rawAuthorships = work['authorships'];
    if (rawAuthorships is List<Object?>) {
      for (final Object? entry in rawAuthorships) {
        if (entry is! Map<String, Object?>) {
          continue;
        }
        final Map<String, Object?>? authorMap = _asMap(entry['author']);
        final String name = _cleanInlineText(
          _asString(authorMap?['display_name']).isNotEmpty
              ? _asString(authorMap?['display_name'])
              : _asString(entry['raw_author_name']),
        );
        if (name.isNotEmpty) {
          authors.add(name);
        }
      }
    }

    final int? year = _asInt(work['publication_year']);
    final String abstractText = reconstructOpenAlexAbstract(
      _asMap(work['abstract_inverted_index']),
    );

    final String id = buildDeterministicPaperId(
      doi: doi,
      arxivId: arxivId,
      title: title,
      year: year,
    );

    return PaperRecord(
      id: id,
      doi: doi,
      arxivId: arxivId,
      title: title,
      authors: List<String>.unmodifiable(authors),
      year: year,
      venue: venue,
      abstractText: abstractText,
      url: url,
      source: AcademicSource.openAlex,
    );
  }

  /// Reconstructs ordered text from an OpenAlex `abstract_inverted_index` map.
  static String reconstructOpenAlexAbstract(Map<String, Object?>? index) {
    if (index == null || index.isEmpty) {
      return '';
    }
    final List<MapEntry<int, String>> positioned = <MapEntry<int, String>>[];
    index.forEach((String word, Object? rawPositions) {
      if (rawPositions is! List<Object?>) {
        return;
      }
      for (final Object? pos in rawPositions) {
        final int? idx = _asInt(pos);
        if (idx != null && idx >= 0) {
          positioned.add(MapEntry<int, String>(idx, word));
        }
      }
    });
    if (positioned.isEmpty) {
      return '';
    }
    positioned.sort(
      (MapEntry<int, String> a, MapEntry<int, String> b) =>
          a.key.compareTo(b.key),
    );
    return _cleanInlineText(
      positioned.map((MapEntry<int, String> e) => e.value).join(' '),
    );
  }

  // ---------------------------------------------------------------------------
  // Crossref
  // ---------------------------------------------------------------------------

  Future<List<PaperRecord>> _searchCrossref(String query, int limit) async {
    final Uri uri = Uri.https(
      'api.crossref.org',
      '/works',
      <String, String>{
        'query': query,
        'rows': '$limit',
      },
    );
    final http.Response response = await _get(uri);
    final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Invalid Crossref JSON payload');
    }
    final Map<String, Object?>? message = _asMap(decoded['message']);
    final Object? rawItems = message?['items'];
    if (rawItems is! List<Object?>) {
      return const <PaperRecord>[];
    }

    final List<PaperRecord> papers = <PaperRecord>[];
    for (final Object? item in rawItems) {
      if (item is! Map<String, Object?>) {
        continue;
      }
      final PaperRecord? parsed = parseCrossrefItem(item);
      if (parsed != null) {
        papers.add(parsed);
      }
    }
    return papers;
  }

  /// Parses a single Crossref work item into a [PaperRecord].
  static PaperRecord? parseCrossrefItem(Map<String, Object?> item) {
    final String rawTitle = _firstStringFromList(item['title']);
    final String title = _cleanInlineText(stripHtmlAndDecodeEntities(rawTitle));
    if (title.isEmpty) {
      return null;
    }

    final String doi = normalizeDoi(_asString(item['DOI']));
    final List<String> authors = <String>[];
    final Object? rawAuthors = item['author'];
    if (rawAuthors is List<Object?>) {
      for (final Object? entry in rawAuthors) {
        if (entry is! Map<String, Object?>) {
          continue;
        }
        final String given = _cleanInlineText(_asString(entry['given']));
        final String family = _cleanInlineText(_asString(entry['family']));
        final String literal = _cleanInlineText(_asString(entry['name']));
        String fullName = '';
        if (given.isNotEmpty && family.isNotEmpty) {
          if (_cjkCharPattern.hasMatch(family) &&
              _cjkCharPattern.hasMatch(given)) {
            fullName = '$family$given';
          } else {
            fullName = '$given $family';
          }
        } else if (literal.isNotEmpty) {
          fullName = literal;
        } else if (family.isNotEmpty) {
          fullName = family;
        } else if (given.isNotEmpty) {
          fullName = given;
        }
        if (fullName.isNotEmpty) {
          authors.add(fullName);
        }
      }
    }

    final int? year = _extractCrossrefYear(item['published-print']) ??
        _extractCrossrefYear(item['published-online']) ??
        _extractCrossrefYear(item['published']) ??
        _extractCrossrefYear(item['issued']) ??
        _extractCrossrefYear(item['created']);

    final String venue = _cleanInlineText(
      stripHtmlAndDecodeEntities(
        _firstStringFromList(item['container-title']).isNotEmpty
            ? _firstStringFromList(item['container-title'])
            : _firstStringFromList(item['short-container-title']),
      ),
    );

    final String rawUrl = _asString(item['URL']).trim();
    final String url = rawUrl.isNotEmpty
        ? rawUrl
        : (doi.isNotEmpty ? 'https://doi.org/$doi' : '');

    final String abstractText = _cleanInlineText(
      stripHtmlAndDecodeEntities(_asString(item['abstract'])),
    );

    final String id = buildDeterministicPaperId(
      doi: doi,
      title: title,
      year: year,
    );

    return PaperRecord(
      id: id,
      doi: doi,
      title: title,
      authors: List<String>.unmodifiable(authors),
      year: year,
      venue: venue,
      abstractText: abstractText,
      url: url,
      source: AcademicSource.crossref,
    );
  }

  static int? _extractCrossrefYear(Object? dateObj) {
    final Map<String, Object?>? map = _asMap(dateObj);
    if (map == null) {
      return null;
    }
    final Object? parts = map['date-parts'];
    if (parts is! List<Object?> || parts.isEmpty) {
      return null;
    }
    final Object? firstRow = parts.first;
    if (firstRow is! List<Object?> || firstRow.isEmpty) {
      return null;
    }
    return _asInt(firstRow.first);
  }

  // ---------------------------------------------------------------------------
  // arXiv (Atom XML)
  // ---------------------------------------------------------------------------

  Future<List<PaperRecord>> _searchArxiv(String query, int limit) async {
    final Uri uri = Uri.https(
      'export.arxiv.org',
      '/api/query',
      <String, String>{
        'search_query': 'all:$query',
        'max_results': '$limit',
      },
    );
    final http.Response response = await _get(uri);
    return parseArxivAtomXml(utf8.decode(response.bodyBytes));
  }

  /// Parses an arXiv Atom XML feed into [PaperRecord] entries without external XML packages.
  static List<PaperRecord> parseArxivAtomXml(String xml) {
    final List<PaperRecord> papers = <PaperRecord>[];
    for (final RegExpMatch match in _xmlEntryPattern.allMatches(xml)) {
      final String body = match.group(1) ?? '';
      final String rawId = decodeXmlEntities(_extractXmlTag(body, 'id')).trim();
      final String arxivId = normalizeArxivId(rawId);
      final String title = _cleanInlineText(
        decodeXmlEntities(_extractXmlTag(body, 'title')),
      );
      if (title.isEmpty) {
        continue;
      }

      final String summary = _cleanInlineText(
        decodeXmlEntities(_extractXmlTag(body, 'summary')),
      );
      final String published =
          decodeXmlEntities(_extractXmlTag(body, 'published')).trim();
      final RegExpMatch? yearMatch = _yearPrefixPattern.firstMatch(published);
      final int? year =
          yearMatch != null ? int.tryParse(yearMatch.group(1)!) : null;

      final List<String> authors = <String>[];
      for (final RegExpMatch authorMatch
          in _xmlAuthorBlockPattern.allMatches(body)) {
        final String authorBody = authorMatch.group(1) ?? '';
        final String name = _cleanInlineText(
          decodeXmlEntities(_extractXmlTag(authorBody, 'name')),
        );
        if (name.isNotEmpty) {
          authors.add(name);
        }
      }

      final String venue = _cleanInlineText(
        decodeXmlEntities(_extractXmlTag(body, 'arxiv:journal_ref')),
      );
      final String doi = normalizeDoi(
        decodeXmlEntities(_extractXmlTag(body, 'arxiv:doi')),
      );

      String pdfUrl = '';
      String altUrl = '';
      for (final RegExpMatch linkMatch in _xmlLinkTagPattern.allMatches(body)) {
        final String attrText = linkMatch.group(1) ?? '';
        final Map<String, String> attrs = _parseXmlAttributes(attrText);
        final String href = decodeXmlEntities(attrs['href'] ?? '').trim();
        if (href.isEmpty) {
          continue;
        }
        final String linkTitle = (attrs['title'] ?? '').toLowerCase();
        final String linkType = (attrs['type'] ?? '').toLowerCase();
        final String linkRel = (attrs['rel'] ?? '').toLowerCase();
        if (linkTitle == 'pdf' || linkType == 'application/pdf') {
          pdfUrl = href;
        } else if (linkRel == 'alternate' && altUrl.isEmpty) {
          altUrl = href;
        }
      }

      final String url = altUrl.isNotEmpty
          ? altUrl
          : (pdfUrl.isNotEmpty
              ? pdfUrl
              : (rawId.isNotEmpty
                  ? rawId
                  : (arxivId.isNotEmpty
                      ? 'https://arxiv.org/abs/$arxivId'
                      : '')));

      final String id = buildDeterministicPaperId(
        doi: doi,
        arxivId: arxivId,
        title: title,
        year: year,
      );

      papers.add(
        PaperRecord(
          id: id,
          doi: doi,
          arxivId: arxivId,
          title: title,
          authors: List<String>.unmodifiable(authors),
          year: year,
          venue: venue,
          abstractText: summary,
          url: url,
          source: AcademicSource.arxiv,
        ),
      );
    }
    return papers;
  }

  // ---------------------------------------------------------------------------
  // Cross-source deduplication & field merging
  // ---------------------------------------------------------------------------

  /// Deduplicates papers by normalized DOI -> normalized arXiv ID -> normalized title + year,
  /// merging missing metadata fields from duplicate hits.
  static List<PaperRecord> deduplicateAndMerge(List<PaperRecord> records) {
    final List<PaperRecord> merged = <PaperRecord>[];
    final Map<String, int> doiIndex = <String, int>{};
    final Map<String, int> arxivIndex = <String, int>{};
    final Map<String, int> titleYearIndex = <String, int>{};
    final Map<String, int> titleOnlyIndex = <String, int>{};

    for (final PaperRecord incoming in records) {
      final String normDoi = incoming.normalizedDoi;
      final String normArxiv = incoming.normalizedArxivId;
      final String normTitle = normalizePaperTitleForDedup(incoming.title);
      final String titleYearKey =
          normTitle.isNotEmpty && incoming.year != null
              ? '$normTitle::${incoming.year}'
              : '';

      int? existingIdx;
      if (normDoi.isNotEmpty && doiIndex.containsKey(normDoi)) {
        existingIdx = doiIndex[normDoi];
      } else if (normArxiv.isNotEmpty && arxivIndex.containsKey(normArxiv)) {
        existingIdx = arxivIndex[normArxiv];
      } else if (titleYearKey.isNotEmpty &&
          titleYearIndex.containsKey(titleYearKey)) {
        existingIdx = titleYearIndex[titleYearKey];
      } else if (normTitle.isNotEmpty &&
          incoming.year == null &&
          titleOnlyIndex.containsKey(normTitle)) {
        existingIdx = titleOnlyIndex[normTitle];
      } else if (normTitle.isNotEmpty &&
          titleOnlyIndex.containsKey(normTitle)) {
        final int candidateIdx = titleOnlyIndex[normTitle]!;
        if (merged[candidateIdx].year == null) {
          existingIdx = candidateIdx;
        }
      }

      if (existingIdx == null) {
        final int idx = merged.length;
        merged.add(incoming);
        _registerDedupKeys(
          incoming,
          idx,
          doiIndex,
          arxivIndex,
          titleYearIndex,
          titleOnlyIndex,
        );
      } else {
        final PaperRecord combined = _mergePaperFields(
          merged[existingIdx],
          incoming,
        );
        merged[existingIdx] = combined;
        _registerDedupKeys(
          combined,
          existingIdx,
          doiIndex,
          arxivIndex,
          titleYearIndex,
          titleOnlyIndex,
        );
      }
    }

    return merged;
  }

  static void _registerDedupKeys(
    PaperRecord paper,
    int index,
    Map<String, int> doiIndex,
    Map<String, int> arxivIndex,
    Map<String, int> titleYearIndex,
    Map<String, int> titleOnlyIndex,
  ) {
    final String normDoi = paper.normalizedDoi;
    if (normDoi.isNotEmpty) {
      doiIndex.putIfAbsent(normDoi, () => index);
    }
    final String normArxiv = paper.normalizedArxivId;
    if (normArxiv.isNotEmpty) {
      arxivIndex.putIfAbsent(normArxiv, () => index);
    }
    final String normTitle = normalizePaperTitleForDedup(paper.title);
    if (normTitle.isNotEmpty) {
      titleOnlyIndex.putIfAbsent(normTitle, () => index);
      if (paper.year != null) {
        titleYearIndex.putIfAbsent('$normTitle::${paper.year}', () => index);
      }
    }
  }

  static PaperRecord _mergePaperFields(
    PaperRecord primary,
    PaperRecord secondary,
  ) {
    final String doi = primary.normalizedDoi.isNotEmpty
        ? primary.normalizedDoi
        : secondary.normalizedDoi;
    final String arxivId = primary.normalizedArxivId.isNotEmpty
        ? primary.normalizedArxivId
        : secondary.normalizedArxivId;
    final String title =
        primary.title.trim().isNotEmpty ? primary.title : secondary.title;
    final List<String> authors =
        primary.authors.isNotEmpty ? primary.authors : secondary.authors;
    final int? year = primary.year ?? secondary.year;
    final String venue =
        primary.venue.trim().isNotEmpty ? primary.venue : secondary.venue;
    final String abstractText =
        primary.abstractText.trim().length >= secondary.abstractText.trim().length
            ? primary.abstractText
            : secondary.abstractText;
    final String url =
        primary.url.trim().isNotEmpty ? primary.url : secondary.url;
    final String localPath = primary.localPath.trim().isNotEmpty
        ? primary.localPath
        : secondary.localPath;

    final List<String> mergedTags = <String>[];
    final Set<String> seenTags = <String>{};
    for (final String t in <String>[...primary.tags, ...secondary.tags]) {
      final String cleaned = t.trim();
      if (cleaned.isNotEmpty && seenTags.add(cleaned.toLowerCase())) {
        mergedTags.add(cleaned);
      }
    }

    final String canonicalId = buildDeterministicPaperId(
      doi: doi,
      arxivId: arxivId,
      title: title,
      year: year,
    );

    return primary.copyWith(
      id: canonicalId,
      doi: doi,
      arxivId: arxivId,
      title: title,
      authors: List<String>.unmodifiable(authors),
      year: year,
      venue: venue,
      abstractText: abstractText,
      url: url,
      localPath: localPath,
      tags: List<String>.unmodifiable(mergedTags),
    );
  }

  // ---------------------------------------------------------------------------
  // Text / XML / JSON helpers
  // ---------------------------------------------------------------------------

  /// Strips HTML/JATS tags and decodes standard XML/HTML character entities.
  static String stripHtmlAndDecodeEntities(String raw) {
    if (raw.isEmpty) {
      return '';
    }
    return decodeXmlEntities(raw.replaceAll(_htmlTagPattern, ' '));
  }

  /// Decodes standard XML entities (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&#39;`, `&apos;`, numeric).
  static String decodeXmlEntities(String raw) {
    if (!raw.contains('&')) {
      return raw;
    }
    String result = raw
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&nbsp;', ' ');
    result = result.replaceAllMapped(_numericCharEntityPattern, (Match m) {
      final int? code = int.tryParse(m.group(1) ?? '');
      if (code == null || code <= 0 || code > 0x10FFFF) {
        return m.group(0) ?? '';
      }
      return String.fromCharCode(code);
    });
    result = result.replaceAllMapped(_hexCharEntityPattern, (Match m) {
      final int? code = int.tryParse(m.group(1) ?? '', radix: 16);
      if (code == null || code <= 0 || code > 0x10FFFF) {
        return m.group(0) ?? '';
      }
      return String.fromCharCode(code);
    });
    return result.replaceAll('&amp;', '&');
  }

  static String _extractXmlTag(String xml, String tagName) {
    final String escaped = RegExp.escape(tagName);
    final RegExp pattern = RegExp(
      '<$escaped\\b[^>]*>([\\s\\S]*?)</$escaped>',
      caseSensitive: false,
    );
    final RegExpMatch? match = pattern.firstMatch(xml);
    return match?.group(1) ?? '';
  }

  static Map<String, String> _parseXmlAttributes(String attrText) {
    final Map<String, String> attrs = <String, String>{};
    for (final RegExpMatch m in _xmlAttrPattern.allMatches(attrText)) {
      final String key = (m.group(1) ?? '').toLowerCase();
      final String value = m.group(2) ?? m.group(3) ?? '';
      if (key.isNotEmpty) {
        attrs[key] = value;
      }
    }
    return attrs;
  }

  static String _cleanInlineText(String raw) {
    return raw.replaceAll(_whitespaceCollapse, ' ').trim();
  }

  static String _asString(Object? value) {
    return value is String ? value : '';
  }

  static int? _asInt(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    if (value is String) {
      return int.tryParse(value.trim());
    }
    return null;
  }

  static Map<String, Object?>? _asMap(Object? value) {
    if (value is Map<String, Object?>) {
      return value;
    }
    if (value is Map<dynamic, dynamic>) {
      final Map<String, Object?> converted = <String, Object?>{};
      value.forEach((dynamic k, dynamic v) {
        if (k is String) {
          converted[k] = v as Object?;
        }
      });
      return converted;
    }
    return null;
  }

  static String _firstStringFromList(Object? value) {
    if (value is! List<Object?>) {
      return '';
    }
    for (final Object? item in value) {
      if (item is String && item.trim().isNotEmpty) {
        return item;
      }
    }
    return '';
  }
}
