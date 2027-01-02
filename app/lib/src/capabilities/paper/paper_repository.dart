// SQLite-backed local literature, notes, writing project, and citation repository.
// Directly uses PersonalDatabase tables (`papers`, `paper_notes`, `writing_projects`,
// `writing_citations`) and keeps `personal_fts` synchronized for local search.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../core/db/personal_database.dart';
import 'paper_models.dart';

final RegExp _citeKeyDisallowed = RegExp(r'[^a-z0-9_\-\u4e00-\u9fff]');
final RegExp _latinSurnameWord = RegExp(r'[A-Za-z]+');
final RegExp _cjkRunPattern = RegExp(r'[\u4e00-\u9fff]+');

/// Local literature, reading notes, writing projects, and bound citations repository.
class PaperRepository {
  PaperRepository(
    this.db, {
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final PersonalDatabase db;
  final DateTime Function() _clock;

  static const String ftsSourcePaper = 'paper';
  static const String ftsSourcePaperNote = 'paper_note';

  String _nowIso() => _clock().toUtc().toIso8601String();

  // ---------------------------------------------------------------------------
  // Papers CRUD
  // ---------------------------------------------------------------------------

  /// Inserts or updates a paper and synchronizes its FTS5 document (`sourceType: 'paper'`).
  PaperRecord upsertPaper(PaperRecord paper) {
    final String cleanTitle = paper.title.trim();
    if (cleanTitle.isEmpty) {
      throw ArgumentError.value(paper.title, 'title', 'title must not be empty');
    }
    final String normDoi = normalizeDoi(paper.doi);
    final String normArxiv = normalizeArxivId(paper.arxivId);
    final List<String> cleanAuthors = paper.authors
        .map((String a) => a.trim())
        .where((String a) => a.isNotEmpty)
        .toList(growable: false);
    final List<String> cleanTags = parsePaperTags(paper.tags.join(','));

    return db.transaction<PaperRecord>(() {
      String resolvedId = paper.id.trim();
      if (resolvedId.isEmpty) {
        final PaperRecord? existingByIdKey = (normDoi.isNotEmpty
                ? findByDoi(normDoi)
                : null) ??
            (normArxiv.isNotEmpty ? findByArxivId(normArxiv) : null);
        resolvedId = existingByIdKey?.id ??
            buildDeterministicPaperId(
              doi: normDoi,
              arxivId: normArxiv,
              title: cleanTitle,
              year: paper.year,
            );
      }

      final PaperRecord? existing = getPaper(resolvedId);
      final String now = _nowIso();
      final String createdAt =
          existing != null && existing.createdAt.isNotEmpty
              ? existing.createdAt
              : (paper.createdAt.trim().isNotEmpty ? paper.createdAt.trim() : now);

      final PaperRecord persisted = PaperRecord(
        id: resolvedId,
        doi: normDoi,
        arxivId: normArxiv,
        title: cleanTitle,
        authors: List<String>.unmodifiable(cleanAuthors),
        year: paper.year,
        venue: paper.venue.trim(),
        abstractText: paper.abstractText.trim(),
        url: paper.url.trim(),
        localPath: paper.localPath.trim(),
        tags: List<String>.unmodifiable(cleanTags),
        createdAt: createdAt,
        updatedAt: now,
        source: paper.source,
      );

      db.rawDatabase.execute(
        '''
INSERT INTO papers (
  id, doi, arxiv_id, title, authors_json, year, venue,
  abstract, url, local_path, tags, created_at, updated_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  doi = excluded.doi,
  arxiv_id = excluded.arxiv_id,
  title = excluded.title,
  authors_json = excluded.authors_json,
  year = excluded.year,
  venue = excluded.venue,
  abstract = excluded.abstract,
  url = excluded.url,
  local_path = excluded.local_path,
  tags = excluded.tags,
  updated_at = excluded.updated_at;
''',
        <Object?>[
          persisted.id,
          persisted.doi,
          persisted.arxivId,
          persisted.title,
          jsonEncode(persisted.authors),
          persisted.year,
          persisted.venue,
          persisted.abstractText,
          persisted.url,
          persisted.localPath,
          persisted.tagsCsv,
          persisted.createdAt,
          persisted.updatedAt,
        ],
      );

      db.upsertFtsDocument(
        sourceType: ftsSourcePaper,
        sourceId: persisted.id,
        title: persisted.title,
        content: _buildPaperFtsContent(persisted),
      );

      return persisted;
    });
  }

  PaperRecord? getPaper(String id) {
    final String cleanId = id.trim();
    if (cleanId.isEmpty) {
      return null;
    }
    final ResultSet rs = db.rawDatabase.select(
      'SELECT * FROM papers WHERE id = ? LIMIT 1;',
      <Object?>[cleanId],
    );
    if (rs.isEmpty) {
      return null;
    }
    return _rowToPaper(rs.first);
  }

  PaperRecord? findByDoi(String doi) {
    final String norm = normalizeDoi(doi);
    if (norm.isEmpty) {
      return null;
    }
    final ResultSet rs = db.rawDatabase.select(
      'SELECT * FROM papers WHERE LOWER(doi) = ? LIMIT 1;',
      <Object?>[norm],
    );
    if (rs.isEmpty) {
      return null;
    }
    return _rowToPaper(rs.first);
  }

  PaperRecord? findByArxivId(String arxivId) {
    final String norm = normalizeArxivId(arxivId);
    if (norm.isEmpty) {
      return null;
    }
    final ResultSet rs = db.rawDatabase.select(
      'SELECT * FROM papers WHERE LOWER(arxiv_id) = ? LIMIT 1;',
      <Object?>[norm],
    );
    if (rs.isEmpty) {
      return null;
    }
    return _rowToPaper(rs.first);
  }

  /// Lists local papers, optionally filtered by full-text/metadata [query] and/or [tag].
  List<PaperRecord> listPapers({
    String? query,
    String? tag,
    int limit = 200,
  }) {
    if (limit <= 0) {
      return const <PaperRecord>[];
    }
    final String cleanQuery = (query ?? '').trim();
    final String cleanTag = (tag ?? '').trim().toLowerCase();

    List<PaperRecord> candidates;
    if (cleanQuery.isEmpty) {
      final ResultSet rs = db.rawDatabase.select(
        'SELECT * FROM papers ORDER BY updated_at DESC, id ASC LIMIT ?;',
        <Object?>[cleanTag.isEmpty ? limit : limit * 4],
      );
      candidates = rs.map(_rowToPaper).toList(growable: false);
    } else {
      final Set<String> matchedPaperIds = <String>{};
      final List<String> orderedIds = <String>[];

      void addPaperId(String paperId) {
        if (matchedPaperIds.add(paperId)) {
          orderedIds.add(paperId);
        }
      }

      // 1. FTS5 search over papers and paper notes.
      final List<PersonalSearchHit> hits = db.searchPersonalFts(
        cleanQuery,
        limit: limit * 2,
        sourceTypes: const <String>{ftsSourcePaper, ftsSourcePaperNote},
      );
      for (final PersonalSearchHit hit in hits) {
        if (hit.sourceType == ftsSourcePaper) {
          addPaperId(hit.sourceId);
        } else if (hit.sourceType == ftsSourcePaperNote) {
          final int? noteId = int.tryParse(hit.sourceId);
          if (noteId != null) {
            final ResultSet noteRs = db.rawDatabase.select(
              'SELECT paper_id FROM paper_notes WHERE id = ? LIMIT 1;',
              <Object?>[noteId],
            );
            if (noteRs.isNotEmpty) {
              addPaperId(noteRs.first['paper_id'] as String);
            }
          }
        }
      }

      // 2. Direct metadata LIKE match (handles DOI / arXiv ID / author / venue / tags).
      final String likePattern = '%${cleanQuery.toLowerCase()}%';
      final ResultSet likeRs = db.rawDatabase.select(
        '''
SELECT id FROM papers
WHERE LOWER(title) LIKE ?
   OR LOWER(authors_json) LIKE ?
   OR LOWER(venue) LIKE ?
   OR LOWER(doi) LIKE ?
   OR LOWER(arxiv_id) LIKE ?
   OR LOWER(tags) LIKE ?
   OR LOWER(abstract) LIKE ?
ORDER BY updated_at DESC, id ASC
LIMIT ?;
''',
        <Object?>[
          likePattern,
          likePattern,
          likePattern,
          likePattern,
          likePattern,
          likePattern,
          likePattern,
          limit * 2,
        ],
      );
      for (final Row row in likeRs) {
        addPaperId(row['id'] as String);
      }

      candidates = <PaperRecord>[];
      for (final String paperId in orderedIds) {
        final PaperRecord? p = getPaper(paperId);
        if (p != null) {
          candidates.add(p);
        }
      }
    }

    if (cleanTag.isNotEmpty) {
      candidates = candidates
          .where(
            (PaperRecord p) => p.tags.any(
              (String t) => t.trim().toLowerCase() == cleanTag,
            ),
          )
          .toList(growable: false);
    }

    if (candidates.length > limit) {
      return List<PaperRecord>.unmodifiable(candidates.take(limit));
    }
    return List<PaperRecord>.unmodifiable(candidates);
  }

  /// Loads a map of `paperId -> PaperRecord` for the given IDs (or all papers if omitted).
  Map<String, PaperRecord> getPapersMap([Iterable<String>? paperIds]) {
    if (paperIds == null) {
      final ResultSet rs = db.rawDatabase.select('SELECT * FROM papers;');
      final Map<String, PaperRecord> result = <String, PaperRecord>{};
      for (final Row row in rs) {
        final PaperRecord paper = _rowToPaper(row);
        result[paper.id] = paper;
      }
      return result;
    }
    final Map<String, PaperRecord> result = <String, PaperRecord>{};
    for (final String id in paperIds) {
      final PaperRecord? paper = getPaper(id);
      if (paper != null) {
        result[paper.id] = paper;
      }
    }
    return result;
  }

  /// Deletes a paper and cleans up FTS entries for both the paper and its cascaded notes.
  bool deletePaper(String id) {
    final String cleanId = id.trim();
    if (cleanId.isEmpty) {
      return false;
    }
    return db.transaction<bool>(() {
      final ResultSet noteRs = db.rawDatabase.select(
        'SELECT id FROM paper_notes WHERE paper_id = ?;',
        <Object?>[cleanId],
      );
      final List<int> noteIds =
          noteRs.map((Row r) => r['id'] as int).toList(growable: false);

      db.rawDatabase.execute(
        'DELETE FROM papers WHERE id = ?;',
        <Object?>[cleanId],
      );
      final bool deleted = db.rawDatabase.updatedRows > 0;

      db.deleteFtsDocument(sourceType: ftsSourcePaper, sourceId: cleanId);
      for (final int noteId in noteIds) {
        db.deleteFtsDocument(
          sourceType: ftsSourcePaperNote,
          sourceId: '$noteId',
        );
      }
      return deleted;
    });
  }

  // ---------------------------------------------------------------------------
  // Paper Notes CRUD
  // ---------------------------------------------------------------------------

  /// Adds a reading note to an existing paper and syncs `personal_fts` (`sourceType: 'paper_note'`).
  PaperNoteRecord addNote(
    String paperId, {
    String section = '',
    required String content,
    String pageRef = '',
  }) {
    final String cleanPaperId = paperId.trim();
    final String cleanContent = content.trim();
    if (cleanContent.isEmpty) {
      throw ArgumentError.value(content, 'content', 'content must not be empty');
    }
    return db.transaction<PaperNoteRecord>(() {
      final PaperRecord? paper = getPaper(cleanPaperId);
      if (paper == null) {
        throw StateError('Paper "$cleanPaperId" does not exist');
      }
      final String now = _nowIso();
      final String cleanSection = section.trim();
      final String cleanPageRef = pageRef.trim();

      db.rawDatabase.execute(
        '''
INSERT INTO paper_notes (
  paper_id, section, content, page_ref, created_at, updated_at
) VALUES (?, ?, ?, ?, ?, ?);
''',
        <Object?>[
          cleanPaperId,
          cleanSection,
          cleanContent,
          cleanPageRef,
          now,
          now,
        ],
      );
      final int noteId = db.rawDatabase.lastInsertRowId;

      final PaperNoteRecord note = PaperNoteRecord(
        id: noteId,
        paperId: cleanPaperId,
        section: cleanSection,
        content: cleanContent,
        pageRef: cleanPageRef,
        createdAt: now,
        updatedAt: now,
      );

      db.upsertFtsDocument(
        sourceType: ftsSourcePaperNote,
        sourceId: '$noteId',
        title: _buildNoteFtsTitle(paper.title, note.section),
        content: _buildNoteFtsContent(note),
      );
      return note;
    });
  }

  List<PaperNoteRecord> listNotes(String paperId) {
    final String cleanPaperId = paperId.trim();
    if (cleanPaperId.isEmpty) {
      return const <PaperNoteRecord>[];
    }
    final ResultSet rs = db.rawDatabase.select(
      '''
SELECT * FROM paper_notes
WHERE paper_id = ?
ORDER BY created_at ASC, id ASC;
''',
      <Object?>[cleanPaperId],
    );
    return List<PaperNoteRecord>.unmodifiable(rs.map(_rowToNote));
  }

  PaperNoteRecord updateNote({
    required int noteId,
    String? section,
    String? content,
    String? pageRef,
  }) {
    return db.transaction<PaperNoteRecord>(() {
      final ResultSet rs = db.rawDatabase.select(
        'SELECT * FROM paper_notes WHERE id = ? LIMIT 1;',
        <Object?>[noteId],
      );
      if (rs.isEmpty) {
        throw StateError('Paper note $noteId does not exist');
      }
      final PaperNoteRecord existing = _rowToNote(rs.first);
      final String nextSection =
          section != null ? section.trim() : existing.section;
      final String nextContent =
          content != null ? content.trim() : existing.content;
      final String nextPageRef =
          pageRef != null ? pageRef.trim() : existing.pageRef;
      if (nextContent.isEmpty) {
        throw ArgumentError.value(content, 'content', 'content must not be empty');
      }
      final String now = _nowIso();

      db.rawDatabase.execute(
        '''
UPDATE paper_notes
SET section = ?, content = ?, page_ref = ?, updated_at = ?
WHERE id = ?;
''',
        <Object?>[nextSection, nextContent, nextPageRef, now, noteId],
      );

      final PaperNoteRecord updated = existing.copyWith(
        section: nextSection,
        content: nextContent,
        pageRef: nextPageRef,
        updatedAt: now,
      );
      final PaperRecord? paper = getPaper(updated.paperId);
      db.upsertFtsDocument(
        sourceType: ftsSourcePaperNote,
        sourceId: '$noteId',
        title: _buildNoteFtsTitle(paper?.title ?? updated.paperId, updated.section),
        content: _buildNoteFtsContent(updated),
      );
      return updated;
    });
  }

  bool deleteNote(int noteId) {
    return db.transaction<bool>(() {
      db.rawDatabase.execute(
        'DELETE FROM paper_notes WHERE id = ?;',
        <Object?>[noteId],
      );
      final bool deleted = db.rawDatabase.updatedRows > 0;
      db.deleteFtsDocument(sourceType: ftsSourcePaperNote, sourceId: '$noteId');
      return deleted;
    });
  }

  // ---------------------------------------------------------------------------
  // Writing Projects CRUD
  // ---------------------------------------------------------------------------

  WritingProjectRecord createProject({
    String? id,
    required String title,
    CitationStyle citationStyle = CitationStyle.gbT7714,
    String outlineMd = '',
    String draftMd = '',
  }) {
    final String cleanTitle = title.trim();
    if (cleanTitle.isEmpty) {
      throw ArgumentError.value(title, 'title', 'title must not be empty');
    }
    return db.transaction<WritingProjectRecord>(() {
      final String now = _nowIso();
      final String projectId = (id ?? '').trim().isNotEmpty
          ? id!.trim()
          : _generateProjectId(cleanTitle, now);

      final WritingProjectRecord project = WritingProjectRecord(
        id: projectId,
        title: cleanTitle,
        citationStyle: citationStyle,
        outlineMd: outlineMd,
        draftMd: draftMd,
        createdAt: now,
        updatedAt: now,
      );

      db.rawDatabase.execute(
        '''
INSERT INTO writing_projects (
  id, title, citation_style, outline_md, draft_md, created_at, updated_at
) VALUES (?, ?, ?, ?, ?, ?, ?);
''',
        <Object?>[
          project.id,
          project.title,
          project.citationStyle.wireValue,
          project.outlineMd,
          project.draftMd,
          project.createdAt,
          project.updatedAt,
        ],
      );
      return project;
    });
  }

  WritingProjectRecord? getProject(String id) {
    final String cleanId = id.trim();
    if (cleanId.isEmpty) {
      return null;
    }
    final ResultSet rs = db.rawDatabase.select(
      'SELECT * FROM writing_projects WHERE id = ? LIMIT 1;',
      <Object?>[cleanId],
    );
    if (rs.isEmpty) {
      return null;
    }
    return _rowToProject(rs.first);
  }

  List<WritingProjectRecord> listProjects() {
    final ResultSet rs = db.rawDatabase.select(
      'SELECT * FROM writing_projects ORDER BY updated_at DESC, id ASC;',
    );
    return List<WritingProjectRecord>.unmodifiable(rs.map(_rowToProject));
  }

  WritingProjectRecord updateProject(WritingProjectRecord project) {
    final String cleanTitle = project.title.trim();
    if (cleanTitle.isEmpty) {
      throw ArgumentError.value(
        project.title,
        'title',
        'title must not be empty',
      );
    }
    return db.transaction<WritingProjectRecord>(() {
      final WritingProjectRecord? existing = getProject(project.id);
      if (existing == null) {
        throw StateError('Writing project "${project.id}" does not exist');
      }
      final String now = _nowIso();
      final WritingProjectRecord updated = existing.copyWith(
        title: cleanTitle,
        citationStyle: project.citationStyle,
        outlineMd: project.outlineMd,
        draftMd: project.draftMd,
        updatedAt: now,
      );

      db.rawDatabase.execute(
        '''
UPDATE writing_projects
SET title = ?, citation_style = ?, outline_md = ?, draft_md = ?, updated_at = ?
WHERE id = ?;
''',
        <Object?>[
          updated.title,
          updated.citationStyle.wireValue,
          updated.outlineMd,
          updated.draftMd,
          updated.updatedAt,
          updated.id,
        ],
      );
      return updated;
    });
  }

  bool deleteProject(String id) {
    final String cleanId = id.trim();
    if (cleanId.isEmpty) {
      return false;
    }
    return db.transaction<bool>(() {
      db.rawDatabase.execute(
        'DELETE FROM writing_projects WHERE id = ?;',
        <Object?>[cleanId],
      );
      return db.rawDatabase.updatedRows > 0;
    });
  }

  // ---------------------------------------------------------------------------
  // Writing Citations Binding (Anti-Hallucination Grounding)
  // ---------------------------------------------------------------------------

  /// Binds a verified local paper to a writing project.
  /// Rejects binding non-existent [paperId] or [projectId], and ensures unique [citeKey] per project.
  WritingCitationRecord bindCitation({
    required String projectId,
    required String paperId,
    String? citeKey,
    String note = '',
  }) {
    final String cleanProjectId = projectId.trim();
    final String cleanPaperId = paperId.trim();
    return db.transaction<WritingCitationRecord>(() {
      final WritingProjectRecord? project = getProject(cleanProjectId);
      if (project == null) {
        throw StateError('Writing project "$cleanProjectId" does not exist');
      }
      final PaperRecord? paper = getPaper(cleanPaperId);
      if (paper == null) {
        throw StateError(
          'Cannot bind citation: paper "$cleanPaperId" does not exist in local library',
        );
      }

      final List<WritingCitationRecord> existingBindings =
          listProjectCitations(cleanProjectId);
      final Map<String, WritingCitationRecord> byKey =
          <String, WritingCitationRecord>{
        for (final WritingCitationRecord c in existingBindings) c.citeKey: c,
      };
      WritingCitationRecord? existingForPaper;
      for (final WritingCitationRecord c in existingBindings) {
        if (c.paperId == cleanPaperId) {
          existingForPaper = c;
          break;
        }
      }

      String resolvedKey;
      final String requestedKey = (citeKey ?? '').trim();
      if (requestedKey.isNotEmpty) {
        resolvedKey = _sanitizeCiteKey(requestedKey);
        if (resolvedKey.isEmpty) {
          throw ArgumentError.value(
            citeKey,
            'citeKey',
            'citeKey must contain valid alphanumeric or CJK characters',
          );
        }
        final WritingCitationRecord? owner = byKey[resolvedKey];
        if (owner != null && owner.paperId != cleanPaperId) {
          throw ArgumentError.value(
            citeKey,
            'citeKey',
            'citeKey "$resolvedKey" is already bound to another paper in project "$cleanProjectId"',
          );
        }
      } else if (existingForPaper != null) {
        resolvedKey = existingForPaper.citeKey;
      } else {
        resolvedKey = _generateUniqueCiteKey(
          paper: paper,
          usedKeys: byKey.keys.toSet(),
        );
      }

      final String now = _nowIso();
      final String createdAt = existingForPaper?.createdAt ?? now;
      final String cleanNote = note.trim();

      db.rawDatabase.execute(
        '''
INSERT INTO writing_citations (
  project_id, paper_id, cite_key, note, created_at
) VALUES (?, ?, ?, ?, ?)
ON CONFLICT(project_id, paper_id) DO UPDATE SET
  cite_key = excluded.cite_key,
  note = excluded.note;
''',
        <Object?>[
          cleanProjectId,
          cleanPaperId,
          resolvedKey,
          cleanNote,
          createdAt,
        ],
      );

      return WritingCitationRecord(
        projectId: cleanProjectId,
        paperId: cleanPaperId,
        citeKey: resolvedKey,
        note: cleanNote,
        createdAt: createdAt,
      );
    });
  }

  bool unbindCitation(String projectId, String paperId) {
    return db.transaction<bool>(() {
      db.rawDatabase.execute(
        'DELETE FROM writing_citations WHERE project_id = ? AND paper_id = ?;',
        <Object?>[projectId.trim(), paperId.trim()],
      );
      return db.rawDatabase.updatedRows > 0;
    });
  }

  List<WritingCitationRecord> listProjectCitations(String projectId) {
    final String cleanProjectId = projectId.trim();
    if (cleanProjectId.isEmpty) {
      return const <WritingCitationRecord>[];
    }
    final ResultSet rs = db.rawDatabase.select(
      '''
SELECT * FROM writing_citations
WHERE project_id = ?
ORDER BY created_at ASC, cite_key ASC;
''',
      <Object?>[cleanProjectId],
    );
    return List<WritingCitationRecord>.unmodifiable(rs.map(_rowToCitation));
  }

  // ---------------------------------------------------------------------------
  // Row mapping & key helpers
  // ---------------------------------------------------------------------------

  PaperRecord _rowToPaper(Row row) {
    final List<String> authors = <String>[];
    final String authorsJson = (row['authors_json'] as String?) ?? '[]';
    try {
      final Object? decoded = jsonDecode(authorsJson);
      if (decoded is List<Object?>) {
        for (final Object? item in decoded) {
          if (item is String && item.trim().isNotEmpty) {
            authors.add(item.trim());
          }
        }
      }
    } catch (_) {
      // Malformed JSON degrades gracefully to an empty author list.
    }

    return PaperRecord(
      id: row['id'] as String,
      doi: (row['doi'] as String?) ?? '',
      arxivId: (row['arxiv_id'] as String?) ?? '',
      title: row['title'] as String,
      authors: List<String>.unmodifiable(authors),
      year: row['year'] as int?,
      venue: (row['venue'] as String?) ?? '',
      abstractText: (row['abstract'] as String?) ?? '',
      url: (row['url'] as String?) ?? '',
      localPath: (row['local_path'] as String?) ?? '',
      tags: parsePaperTags((row['tags'] as String?) ?? ''),
      createdAt: (row['created_at'] as String?) ?? '',
      updatedAt: (row['updated_at'] as String?) ?? '',
    );
  }

  PaperNoteRecord _rowToNote(Row row) {
    return PaperNoteRecord(
      id: row['id'] as int,
      paperId: row['paper_id'] as String,
      section: (row['section'] as String?) ?? '',
      content: row['content'] as String,
      pageRef: (row['page_ref'] as String?) ?? '',
      createdAt: (row['created_at'] as String?) ?? '',
      updatedAt: (row['updated_at'] as String?) ?? '',
    );
  }

  WritingProjectRecord _rowToProject(Row row) {
    return WritingProjectRecord(
      id: row['id'] as String,
      title: row['title'] as String,
      citationStyle: CitationStyle.fromWireValue(
        row['citation_style'] as String?,
      ),
      outlineMd: (row['outline_md'] as String?) ?? '',
      draftMd: (row['draft_md'] as String?) ?? '',
      createdAt: (row['created_at'] as String?) ?? '',
      updatedAt: (row['updated_at'] as String?) ?? '',
    );
  }

  WritingCitationRecord _rowToCitation(Row row) {
    return WritingCitationRecord(
      projectId: row['project_id'] as String,
      paperId: row['paper_id'] as String,
      citeKey: row['cite_key'] as String,
      note: (row['note'] as String?) ?? '',
      createdAt: (row['created_at'] as String?) ?? '',
    );
  }

  String _buildPaperFtsContent(PaperRecord paper) {
    final List<String> parts = <String>[
      if (paper.authors.isNotEmpty) paper.authors.join(' '),
      if (paper.venue.isNotEmpty) paper.venue,
      if (paper.year != null) '${paper.year}',
      if (paper.doi.isNotEmpty) paper.doi,
      if (paper.arxivId.isNotEmpty) paper.arxivId,
      if (paper.tags.isNotEmpty) paper.tags.join(' '),
      if (paper.abstractText.isNotEmpty) paper.abstractText,
    ];
    return parts.join('\n');
  }

  String _buildNoteFtsTitle(String paperTitle, String section) {
    if (section.isEmpty) {
      return paperTitle;
    }
    return '$paperTitle · $section';
  }

  String _buildNoteFtsContent(PaperNoteRecord note) {
    final List<String> parts = <String>[
      if (note.section.isNotEmpty) note.section,
      if (note.pageRef.isNotEmpty) note.pageRef,
      note.content,
    ];
    return parts.join('\n');
  }

  int _projectSeq = 0;

  String _generateProjectId(String title, String nowIso) {
    _projectSeq += 1;
    final String digest = sha256
        .convert(utf8.encode('$title|$nowIso|$_projectSeq'))
        .toString()
        .substring(0, 14);
    return 'proj_$digest';
  }

  static String _sanitizeCiteKey(String raw) {
    return raw.trim().toLowerCase().replaceAll(_citeKeyDisallowed, '');
  }

  static String _generateUniqueCiteKey({
    required PaperRecord paper,
    required Set<String> usedKeys,
  }) {
    final String baseAuthor = _extractCiteKeyAuthorStem(paper);
    final String yearPart = paper.year != null ? '${paper.year}' : '';
    final String base = '$baseAuthor$yearPart'.isEmpty
        ? 'ref'
        : '$baseAuthor$yearPart';

    if (!usedKeys.contains(base)) {
      return base;
    }
    const String suffixes = 'bcdefghijklmnopqrstuvwxyz';
    for (int i = 0; i < suffixes.length; i++) {
      final String candidate = '$base${suffixes[i]}';
      if (!usedKeys.contains(candidate)) {
        return candidate;
      }
    }
    int n = 2;
    while (usedKeys.contains('${base}_$n')) {
      n += 1;
    }
    return '${base}_$n';
  }

  static String _extractCiteKeyAuthorStem(PaperRecord paper) {
    if (paper.authors.isNotEmpty) {
      final String first = paper.authors.first.trim();
      final RegExpMatch? cjkMatch = _cjkRunPattern.firstMatch(first);
      if (cjkMatch != null) {
        return cjkMatch.group(0)!;
      }
      if (first.contains(',')) {
        final String surnamePart = first.split(',').first.trim();
        final String stem = _sanitizeCiteKey(surnamePart);
        if (stem.isNotEmpty) {
          return stem;
        }
      }
      final List<String> words = _latinSurnameWord
          .allMatches(first)
          .map((RegExpMatch m) => m.group(0)!)
          .toList(growable: false);
      if (words.isNotEmpty) {
        return words.last.toLowerCase();
      }
    }
    final RegExpMatch? titleLatin = _latinSurnameWord.firstMatch(paper.title);
    if (titleLatin != null) {
      return titleLatin.group(0)!.toLowerCase();
    }
    final RegExpMatch? titleCjk = _cjkRunPattern.firstMatch(paper.title);
    if (titleCjk != null) {
      final String run = titleCjk.group(0)!;
      return run.length > 4 ? run.substring(0, 4) : run;
    }
    return 'ref';
  }
}
