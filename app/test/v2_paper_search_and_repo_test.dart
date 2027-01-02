import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:yunong/src/capabilities/paper/academic_search_client.dart';
import 'package:yunong/src/capabilities/paper/docx_exporter.dart';
import 'package:yunong/src/capabilities/paper/paper_models.dart';
import 'package:yunong/src/capabilities/paper/paper_repository.dart';
import 'package:yunong/src/capabilities/paper/paper_workbench_page.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/l10n/paper_strings.dart';

const String _sampleOpenAlexJson = '''
{
  "results": [
    {
      "id": "https://openalex.org/W10001",
      "doi": "https://doi.org/10.1000/AgriVision.2024.01",
      "display_name": "Deep Learning for Crop Disease Detection",
      "publication_year": 2024,
      "primary_location": {
        "landing_page_url": "https://journal.example.org/agri-2024",
        "source": {
          "display_name": "Computers and Electronics in Agriculture"
        }
      },
      "authorships": [
        { "author": { "display_name": "Alice Smith" } },
        { "author": { "display_name": "Wei Wang" } }
      ],
      "abstract_inverted_index": {
        "Crop": [0],
        "disease": [1],
        "detection": [2],
        "improves": [3],
        "yield.": [4]
      }
    },
    {
      "id": "https://openalex.org/W10002",
      "display_name": "基于深度学习的水稻病害识别",
      "publication_year": 2025,
      "primary_location": {
        "source": { "display_name": "农业工程学报" }
      },
      "authorships": [
        { "author": { "display_name": "张三" } },
        { "author": { "display_name": "李四" } }
      ],
      "abstract_inverted_index": {
        "本文提出": [0],
        "轻量化识别模型。": [1]
      }
    }
  ]
}
''';

const String _sampleCrossrefJson = '''
{
  "message": {
    "items": [
      {
        "DOI": "10.1000/agrivision.2024.01",
        "title": ["Deep Learning for Crop Disease Detection"],
        "author": [
          { "given": "Alice", "family": "Smith" },
          { "given": "Wei", "family": "Wang" }
        ],
        "published-print": { "date-parts": [[2024, 5, 1]] },
        "container-title": ["Computers and Electronics in Agriculture"],
        "URL": "https://doi.org/10.1000/agrivision.2024.01",
        "abstract": "<jats:p>Comprehensive crop disease &amp; pest benchmark with 98% accuracy.</jats:p>"
      },
      {
        "DOI": "10.11975/j.issn.1002-6819.2025.02",
        "title": ["基于深度学习的水稻病害识别"],
        "author": [
          { "given": "三", "family": "张" },
          { "name": "李四" }
        ],
        "issued": { "date-parts": [[2025]] },
        "container-title": ["农业工程学报"],
        "URL": "https://doi.org/10.11975/j.issn.1002-6819.2025.02"
      }
    ]
  }
}
''';

const String _sampleArxivXml = '''
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:arxiv="http://arxiv.org/schemas/atom">
  <entry>
    <id>http://arxiv.org/abs/2401.12345v2</id>
    <published>2024-01-18T12:00:00Z</published>
    <title>Multimodal &amp; Cross-Lingual Retrieval for &lt;Agronomy&gt;</title>
    <summary>We evaluate &quot;zero-shot&quot; retrieval with F1 &gt; 0.91 &amp; farmer&#39;s notes.</summary>
    <author><name>Bob Jones</name></author>
    <author><name>Carol Lee</name></author>
    <link rel="alternate" type="text/html" href="https://arxiv.org/abs/2401.12345v2"/>
    <link title="pdf" type="application/pdf" href="https://arxiv.org/pdf/2401.12345v2.pdf"/>
  </entry>
</feed>
''';

void main() {
  group('AcademicSearchClient', () {
    test('parses OpenAlex, Crossref, and arXiv and deduplicates with field merge', () async {
      final MockClient mockHttp = MockClient((http.Request req) async {
        if (req.url.host == 'api.openalex.org') {
          return http.Response.bytes(
            utf8.encode(_sampleOpenAlexJson),
            200,
            headers: const <String, String>{
              'content-type': 'application/json; charset=utf-8',
            },
          );
        }
        if (req.url.host == 'api.crossref.org') {
          return http.Response.bytes(
            utf8.encode(_sampleCrossrefJson),
            200,
            headers: const <String, String>{
              'content-type': 'application/json; charset=utf-8',
            },
          );
        }
        if (req.url.host == 'export.arxiv.org') {
          return http.Response.bytes(
            utf8.encode(_sampleArxivXml),
            200,
            headers: const <String, String>{
              'content-type': 'application/atom+xml; charset=utf-8',
            },
          );
        }
        return http.Response('Not Found', 404);
      });

      final AcademicSearchClient client = AcademicSearchClient(
        httpClient: mockHttp,
      );
      final PaperSearchResult result = await client.search('crop disease');

      expect(result.sourceErrors, isEmpty);
      // 2 OpenAlex + 2 Crossref (both dedup against OpenAlex!) + 1 arXiv = 3 unique hits.
      expect(result.hits.length, 3);

      // Hit 1: OpenAlex + Crossref merged by DOI, keeping the longer Crossref abstract with decoded entities.
      final PaperRecord cropHit = result.hits.firstWhere(
        (PaperRecord p) => p.normalizedDoi == '10.1000/agrivision.2024.01',
      );
      expect(cropHit.title, 'Deep Learning for Crop Disease Detection');
      expect(cropHit.authors, <String>['Alice Smith', 'Wei Wang']);
      expect(cropHit.year, 2024);
      expect(cropHit.venue, 'Computers and Electronics in Agriculture');
      expect(
        cropHit.abstractText,
        'Comprehensive crop disease & pest benchmark with 98% accuracy.',
      );

      // Hit 2: Chinese title+year deduplicated across OpenAlex and Crossref, inheriting DOI from Crossref!
      final PaperRecord zhHit = result.hits.firstWhere(
        (PaperRecord p) => p.title == '基于深度学习的水稻病害识别',
      );
      expect(zhHit.normalizedDoi, '10.11975/j.issn.1002-6819.2025.02');
      expect(zhHit.authors, <String>['张三', '李四']);
      expect(zhHit.abstractText, '本文提出 轻量化识别模型。');

      // Hit 3: arXiv Atom XML parsed with entity decoding and version-stripped arxivId.
      final PaperRecord arxivHit = result.hits.firstWhere(
        (PaperRecord p) => p.normalizedArxivId == '2401.12345',
      );
      expect(arxivHit.title, 'Multimodal & Cross-Lingual Retrieval for <Agronomy>');
      expect(
        arxivHit.abstractText,
        'We evaluate "zero-shot" retrieval with F1 > 0.91 & farmer\'s notes.',
      );
      expect(arxivHit.authors, <String>['Bob Jones', 'Carol Lee']);
      expect(arxivHit.year, 2024);
      expect(arxivHit.source, AcademicSource.arxiv);
    });

    test('deduplicates arXiv versions v1 vs v3 and reconstructs inverted index', () {
      final String reconstructed = AcademicSearchClient.reconstructOpenAlexAbstract(
        <String, Object?>{
          'world': <Object?>[2],
          'Hello': <Object?>[0],
          'academic': <Object?>[1],
        },
      );
      expect(reconstructed, 'Hello academic world');

      final List<PaperRecord> merged = AcademicSearchClient.deduplicateAndMerge(
        <PaperRecord>[
          const PaperRecord(
            id: 'a',
            arxivId: '2405.00001v1',
            title: 'Soil Sensing Survey',
            authors: <String>['Lin Chen'],
            year: 2024,
          ),
          const PaperRecord(
            id: 'b',
            arxivId: 'https://arxiv.org/abs/2405.00001v3',
            title: 'Soil Sensing Survey',
            venue: 'Sensors',
            abstractText: 'Detailed abstract from v3.',
          ),
        ],
      );
      expect(merged.length, 1);
      expect(merged.first.normalizedArxivId, '2405.00001');
      expect(merged.first.venue, 'Sensors');
      expect(merged.first.abstractText, 'Detailed abstract from v3.');
    });

    test('isolates failing sources and still returns hits from healthy sources', () async {
      final MockClient mockHttp = MockClient((http.Request req) async {
        if (req.url.host == 'api.openalex.org') {
          return http.Response('Service Unavailable', 503);
        }
        if (req.url.host == 'api.crossref.org') {
          throw const SocketException('Simulated network reset');
        }
        return http.Response.bytes(utf8.encode(_sampleArxivXml), 200);
      });

      final AcademicSearchClient client = AcademicSearchClient(
        httpClient: mockHttp,
      );
      final PaperSearchResult result = await client.search('agronomy');

      expect(result.hits.length, 1);
      expect(result.hits.first.normalizedArxivId, '2401.12345');
      expect(result.sourceErrors.keys, containsAll(<AcademicSource>[
        AcademicSource.openAlex,
        AcademicSource.crossref,
      ]));
      expect(result.sourceErrors.containsKey(AcademicSource.arxiv), isFalse);
    });
  });

  group('PaperRepository', () {
    late PersonalDatabase db;
    late PaperRepository repo;
    int tick = 0;

    setUp(() {
      db = PersonalDatabase.openInMemory();
      tick = 0;
      repo = PaperRepository(
        db,
        clock: () {
          tick += 1;
          return DateTime.utc(2025, 1, 1, 0, 0, tick);
        },
      );
    });

    tearDown(() {
      db.close();
    });

    test('supports Paper CRUD, DOI/arXiv lookup, tags filter, and FTS5 sync', () {
      final PaperRecord saved = repo.upsertPaper(
        const PaperRecord(
          id: '',
          doi: 'https://doi.org/10.1000/XYZ.2024',
          arxivId: '2403.99999v2',
          title: '云南高原咖啡叶片病害多光谱检测',
          authors: <String>['张明', '李华'],
          year: 2024,
          venue: '农业机械学报',
          abstractText: '采用多光谱图像与轻量化注意力网络识别咖啡锈病。',
          tags: <String>['coffee', 'cv'],
        ),
      );

      expect(saved.id, isNotEmpty);
      expect(saved.doi, '10.1000/xyz.2024');
      expect(saved.arxivId, '2403.99999');
      expect(repo.getPaper(saved.id)?.title, saved.title);
      expect(repo.findByDoi('DOI: 10.1000/xyz.2024')?.id, saved.id);
      expect(repo.findByArxivId('2403.99999v1')?.id, saved.id);

      // FTS5 search matches Chinese content synced into personal_fts.
      final List<PersonalSearchHit> ftsHits = db.searchPersonalFts(
        '咖啡锈病',
        sourceTypes: const <String>{'paper'},
      );
      expect(ftsHits.map((PersonalSearchHit h) => h.sourceId), contains(saved.id));

      // Tag & query filters work.
      expect(repo.listPapers(tag: 'CV').length, 1);
      expect(repo.listPapers(tag: 'nonexistent'), isEmpty);
      expect(repo.listPapers(query: '高原咖啡').length, 1);

      // Add reading note and verify FTS5 sync + cleanup on paper deletion.
      final PaperNoteRecord note = repo.addNote(
        saved.id,
        section: '实验结论',
        pageRef: 'p.14',
        content: '在滇西测试集上召回率达到96.4%。',
      );
      expect(repo.listNotes(saved.id).length, 1);

      final List<PersonalSearchHit> noteFtsBefore = db.searchPersonalFts(
        '滇西测试集',
        sourceTypes: const <String>{'paper_note'},
      );
      expect(noteFtsBefore.length, 1);

      final PaperNoteRecord editedNote = repo.updateNote(
        noteId: note.id,
        content: '在滇西测试集上F1分数达到97.1%。',
      );
      expect(editedNote.content, contains('97.1%'));
      expect(repo.listNotes(saved.id).first.content, contains('97.1%'));

      // Deleting paper cascades notes AND removes both paper & note from personal_fts.
      expect(repo.deletePaper(saved.id), isTrue);
      expect(repo.getPaper(saved.id), isNull);
      expect(repo.listNotes(saved.id), isEmpty);
      expect(
        db.searchPersonalFts('咖啡锈病', sourceTypes: const <String>{'paper'}),
        isEmpty,
      );
      expect(
        db.searchPersonalFts('滇西测试集', sourceTypes: const <String>{'paper_note'}),
        isEmpty,
      );
    });

    test('manages writing projects and enforces verified citation bindings', () {
      final PaperRecord p1 = repo.upsertPaper(
        const PaperRecord(
          id: 'p1',
          title: 'Attention in Plant Phenotyping',
          authors: <String>['Alice Smith'],
          year: 2024,
        ),
      );
      final PaperRecord p2 = repo.upsertPaper(
        const PaperRecord(
          id: 'p2',
          title: 'Second Paper by Same Surname',
          authors: <String>['Bob Smith'],
          year: 2024,
        ),
      );

      final WritingProjectRecord proj = repo.createProject(
        title: '智慧农业综述',
        citationStyle: CitationStyle.gbT7714,
        outlineMd: '# 1. 引言',
        draftMd: '初稿内容',
      );
      expect(repo.getProject(proj.id)?.title, '智慧农业综述');
      expect(repo.listProjects().length, 1);

      // Reject binding non-existent paperId (anti-hallucination guardrail).
      expect(
        () => repo.bindCitation(
          projectId: proj.id,
          paperId: 'ghost_paper_id',
        ),
        throwsStateError,
      );

      // Auto-generates unique citeKeys (`smith2024`, then `smith2024b`).
      final WritingCitationRecord c1 = repo.bindCitation(
        projectId: proj.id,
        paperId: p1.id,
      );
      final WritingCitationRecord c2 = repo.bindCitation(
        projectId: proj.id,
        paperId: p2.id,
      );
      expect(c1.citeKey, 'smith2024');
      expect(c2.citeKey, 'smith2024b');

      // Rejects duplicate explicit citeKey for a different paper.
      expect(
        () => repo.bindCitation(
          projectId: proj.id,
          paperId: p2.id,
          citeKey: 'smith2024',
        ),
        throwsArgumentError,
      );

      expect(repo.listProjectCitations(proj.id).length, 2);
      expect(repo.unbindCitation(proj.id, p2.id), isTrue);
      expect(repo.listProjectCitations(proj.id).length, 1);

      final WritingProjectRecord updated = repo.updateProject(
        proj.copyWith(
          citationStyle: CitationStyle.apa7,
          draftMd: 'Updated [@smith2024].',
        ),
      );
      expect(updated.citationStyle, CitationStyle.apa7);
      expect(repo.getProject(proj.id)?.draftMd, 'Updated [@smith2024].');

      expect(repo.deleteProject(proj.id), isTrue);
      expect(repo.listProjects(), isEmpty);
    });
  });

  group('PaperWorkbenchPage widget integration', () {
    testWidgets('search -> save -> notes -> writing validator -> docx export flow', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);
      final PaperRepository repo = PaperRepository(db);

      final MockClient mockHttp = MockClient((http.Request req) async {
        if (req.url.host == 'api.openalex.org') {
          return http.Response.bytes(utf8.encode(_sampleOpenAlexJson), 200);
        }
        return http.Response('{"message":{"items":[]}}', 200);
      });
      final AcademicSearchClient client = AcademicSearchClient(
        httpClient: mockHttp,
      );

      final Directory tempDir =
          Directory.systemTemp.createTempSync('yunong_paper_ui_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });
      final String docxTargetPath =
          '${tempDir.path}${Platform.pathSeparator}verified_output.docx';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PaperWorkbenchPage(
              repository: repo,
              searchClient: client,
              pickExportPath: (String defaultFilename, String ext) async {
                return ext == 'docx'
                    ? docxTargetPath
                    : '${tempDir.path}${Platform.pathSeparator}$defaultFilename';
              },
            ),
          ),
        ),
      );

      // 1. Search and save first hit to local library.
      await tester.enterText(
        find.byKey(const Key('paper-search-input')),
        'crop disease',
      );
      await tester.tap(find.byKey(const Key('paper-search-submit')));
      await tester.pumpAndSettle();

      expect(
        find.text('Deep Learning for Crop Disease Detection'),
        findsOneWidget,
      );

      final Finder saveBtn = find.text(PaperS.saveToLibrary).first;
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      expect(find.text(PaperS.savedInLibrary), findsOneWidget);
      expect(repo.listPapers().length, 1);

      // 2. Switch to Library & Notes tab and add a reading note.
      await tester.tap(find.byKey(const Key('paper-tab-library')));
      await tester.pumpAndSettle();

      expect(find.text(PaperS.citationStyleGbT7714), findsOneWidget);
      expect(find.text(PaperS.citationStyleApa7), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('paper-note-section-input')),
        'Method',
      );
      await tester.enterText(
        find.byKey(const Key('paper-note-content-input')),
        'Uses ResNet backbone with 98% accuracy.',
      );
      await tester.tap(find.byKey(const Key('paper-note-add-btn')));
      await tester.pumpAndSettle();

      expect(
        find.text('Uses ResNet backbone with 98% accuracy.'),
        findsOneWidget,
      );

      // 3. Switch to Writing & Citations tab, create project, bind paper, verify anti-hallucination chip, export .docx.
      await tester.tap(find.byKey(const Key('paper-tab-writing')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('paper-new-project-btn')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('paper-new-project-title')),
        'Crop Vision Survey',
      );
      await tester.tap(find.byKey(const Key('paper-create-project-confirm')));
      await tester.pumpAndSettle();

      // Bind paper from library via dialog.
      await tester.tap(find.byKey(const Key('paper-bind-citation-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Deep Learning for Crop Disease Detection').last);
      await tester.pumpAndSettle();

      expect(find.text('[@smith2024]'), findsOneWidget);

      // Type unverified citation -> validator chip flags 1 unverified citation.
      await tester.enterText(
        find.byKey(const Key('paper-draft-editor')),
        'Bad claim [@fake9999].',
      );
      await tester.pumpAndSettle();
      expect(find.text(PaperS.validatorUnverified(1)), findsOneWidget);

      // Replace with valid bound citation via insert button.
      await tester.enterText(
        find.byKey(const Key('paper-draft-editor')),
        'Verified claim ',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('paper-insert-cite-smith2024')));
      await tester.pumpAndSettle();
      expect(find.text(PaperS.validatorVerified(1)), findsOneWidget);

      // Export valid .docx file and wait for async flush/close + toast confirmation.
      await tester.tap(find.byKey(const Key('paper-export-docx-btn')));
      final File exported = File(docxTargetPath);
      final Finder successToast = find.text(PaperS.exportSuccess(docxTargetPath));
      for (int i = 0; i < 100 && successToast.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(exported.existsSync(), isTrue);
      expect(exported.lengthSync(), greaterThan(100));
      final Map<String, List<int>> zipEntries =
          ZipArchiveReader.extractAll(exported.readAsBytesSync());
      final String docXml = utf8.decode(zipEntries['word/document.xml']!);
      expect(docXml, contains('Crop Vision Survey'));
      expect(docXml, contains('Verified claim [1]'));
      expect(docXml, contains('Deep Learning for Crop Disease Detection'));
    });
  });
}
