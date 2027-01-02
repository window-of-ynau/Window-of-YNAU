import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/capabilities/paper/citation_engine.dart';
import 'package:yunong/src/capabilities/paper/docx_exporter.dart';
import 'package:yunong/src/capabilities/paper/paper_models.dart';

void main() {
  const PaperRecord zhPaper = PaperRecord(
    id: 'paper-zh-1',
    doi: 'https://doi.org/10.11975/j.issn.1002-6819.2024.01',
    title: '基于深度学习的云南高原作物病害识别',
    authors: <String>['张三', '李四'],
    year: 2024,
    venue: '农业工程学报',
  );

  const PaperRecord zhManyAuthorsPaper = PaperRecord(
    id: 'paper-zh-2',
    title: '智慧农业多模态知识图谱构建方法',
    authors: <String>['王五', '赵六', '钱七', '孙八'],
    year: 2025,
    venue: '中国农业科学',
  );

  const PaperRecord enArxivPaper = PaperRecord(
    id: 'paper-en-1',
    arxivId: '2401.12345v2',
    title: 'Cross-Lingual Retrieval for Agronomy Benchmarks',
    authors: <String>[
      'Alice Marie Smith',
      'Bob Jones',
      'Carol Lee',
      'David Kim',
    ],
    year: 2024,
    url: 'https://arxiv.org/abs/2401.12345',
  );

  const PaperRecord enJournalPaper = PaperRecord(
    id: 'paper-en-2',
    doi: '10.1016/j.compag.2023.108001',
    title: 'Multispectral Sensing in Precision Agriculture',
    authors: <String>['Jean-Luc Picard', 'Grace Hopper'],
    year: 2023,
    venue: 'Computers and Electronics in Agriculture',
  );

  group('CitationFormatter', () {
    test('formats GB/T 7714-2015 for Chinese, English, >3 authors, and arXiv preprints', () {
      expect(
        CitationFormatter.formatGbT7714(zhPaper, index: 1),
        '[1] 张三, 李四. 基于深度学习的云南高原作物病害识别[J]. 农业工程学报, 2024. DOI: 10.11975/j.issn.1002-6819.2024.01.',
      );

      expect(
        CitationFormatter.formatGbT7714(zhManyAuthorsPaper, index: 2),
        '[2] 王五, 赵六, 钱七, 等. 智慧农业多模态知识图谱构建方法[J]. 中国农业科学, 2025.',
      );

      expect(
        CitationFormatter.formatGbT7714(enArxivPaper, index: 3),
        '[3] Alice Marie Smith, Bob Jones, Carol Lee, et al. Cross-Lingual Retrieval for Agronomy Benchmarks[EB/OL]. 2024. arXiv:2401.12345.',
      );

      // Missing optional fields never emit double dots.
      const PaperRecord minimal = PaperRecord(
        id: 'min',
        title: 'Minimal Report.',
        authors: <String>['Solo Author'],
      );
      final String formattedMinimal = CitationFormatter.formatGbT7714(minimal);
      expect(formattedMinimal, 'Solo Author. Minimal Report[J].');
      expect(formattedMinimal.contains('..'), isFalse);
    });

    test('formats APA 7th for English initials, CJK names, n.d., and >20 authors', () {
      expect(
        CitationFormatter.formatApa7(enJournalPaper),
        'Picard, J.-L., & Hopper, G. (2023). Multispectral Sensing in Precision Agriculture. Computers and Electronics in Agriculture. https://doi.org/10.1016/j.compag.2023.108001',
      );

      expect(
        CitationFormatter.formatApa7(zhPaper),
        '张三, & 李四. (2024). 基于深度学习的云南高原作物病害识别. 农业工程学报. https://doi.org/10.11975/j.issn.1002-6819.2024.01',
      );

      const PaperRecord noYearPaper = PaperRecord(
        id: 'nd',
        title: 'Undated Field Notes',
        authors: <String>['Ada Lovelace'],
        venue: 'Agronomy Archive',
      );
      expect(
        CitationFormatter.formatApa7(noYearPaper),
        'Lovelace, A. (n.d.). Undated Field Notes. Agronomy Archive.',
      );

      // >20 authors uses APA 7th ellipsis rule (first 19 + "... " + last).
      final List<String> twentyTwoAuthors = List<String>.generate(
        22,
        (int i) => 'First${i + 1} Last${i + 1}',
      );
      final PaperRecord megaPaper = PaperRecord(
        id: 'mega',
        title: 'Global Crop Genome Consortium',
        authors: twentyTwoAuthors,
        year: 2025,
        venue: 'Nature',
      );
      final String megaApa = CitationFormatter.formatApa7(megaPaper);
      expect(megaApa, contains('Last19, F., ... Last22, F.'));
      expect(megaApa.contains('Last20'), isFalse);
      expect(megaApa.contains('Last21'), isFalse);
    });
  });

  group('CitationValidator (Anti-Hallucination)', () {
    final Map<String, PaperRecord> library = <String, PaperRecord>{
      zhPaper.id: zhPaper,
      enJournalPaper.id: enJournalPaper,
      enArxivPaper.id: enArxivPaper,
    };

    final List<WritingCitationRecord> bindings = <WritingCitationRecord>[
      const WritingCitationRecord(
        projectId: 'proj-1',
        paperId: 'paper-zh-1',
        citeKey: 'zhang2024',
        createdAt: '2025-01-01T00:00:00Z',
      ),
      const WritingCitationRecord(
        projectId: 'proj-1',
        paperId: 'paper-en-2',
        citeKey: 'picard2023',
        createdAt: '2025-01-01T00:00:01Z',
      ),
      const WritingCitationRecord(
        projectId: 'proj-1',
        paperId: 'paper-en-1',
        citeKey: 'smith2024',
        createdAt: '2025-01-01T00:00:02Z',
      ),
    ];

    test('validates single and multi-key citations and renders GB/T 7714 & APA 7th markdown', () {
      const String draft = '''
# 1. 引言

近年来多光谱感知 [详见链接](https://example.org) 与深度学习在高原农业得到广泛应用 [@picard2023; @zhang2024]。
进一步研究表明病害识别精度可持续提升 [@zhang2024]。
''';

      final CitationValidationReport report = CitationValidator.validate(
        draftMd: draft,
        papersById: library,
        citations: bindings,
        style: CitationStyle.gbT7714,
      );

      expect(report.valid, isTrue);
      expect(report.citedKeys, <String>['picard2023', 'zhang2024']);
      expect(report.unboundKeys, isEmpty);
      expect(report.missingPaperIds, isEmpty);
      expect(report.unusedKeys, <String>['smith2024']);
      expect(report.orderedReferences.length, 2);
      expect(report.orderedReferences[0].citeKey, 'picard2023');
      expect(report.orderedReferences[0].index, 1);
      expect(report.orderedReferences[1].citeKey, 'zhang2024');
      expect(report.orderedReferences[1].index, 2);

      // GB/T 7714 rendering
      const WritingProjectRecord gbProject = WritingProjectRecord(
        id: 'proj-1',
        title: '高原智慧农业研究',
        citationStyle: CitationStyle.gbT7714,
        draftMd: draft,
        createdAt: '2025-01-01T00:00:00Z',
        updatedAt: '2025-01-01T00:00:00Z',
      );
      final String gbMd = CitationValidator.renderVerifiedMarkdown(
        gbProject,
        library,
        bindings,
      );
      expect(gbMd, contains('# 高原智慧农业研究'));
      expect(gbMd, contains('[1, 2]'));
      expect(gbMd, contains('提升 [2]'));
      expect(gbMd, contains('[详见链接](https://example.org)'));
      expect(gbMd, contains('## 参考文献'));
      expect(
        gbMd,
        contains('[1] Jean-Luc Picard, Grace Hopper. Multispectral Sensing in Precision Agriculture[J].'),
      );
      expect(
        gbMd,
        contains('[2] 张三, 李四. 基于深度学习的云南高原作物病害识别[J].'),
      );

      // APA 7th rendering
      final WritingProjectRecord apaProject = gbProject.copyWith(
        citationStyle: CitationStyle.apa7,
      );
      final String apaMd = CitationValidator.renderVerifiedMarkdown(
        apaProject,
        library,
        bindings,
      );
      expect(apaMd, contains('(Picard & Hopper, 2023; 张三 & 李四, 2024)'));
      expect(apaMd, contains('(张三 & 李四, 2024)'));
      expect(apaMd, contains('## References'));
    });

    test('blocks unbound hallucinated citation keys and missing local paper records', () {
      const WritingProjectRecord hallucinatedProject = WritingProjectRecord(
        id: 'proj-bad',
        title: 'Test Hallucination Guard',
        citationStyle: CitationStyle.gbT7714,
        draftMd: 'Claim supported by real [@zhang2024] and fake [@ghost2099].',
        createdAt: '2025-01-01T00:00:00Z',
        updatedAt: '2025-01-01T00:00:00Z',
      );

      final CitationValidationReport unboundReport = CitationValidator.validate(
        draftMd: hallucinatedProject.draftMd,
        papersById: library,
        citations: bindings,
      );
      expect(unboundReport.valid, isFalse);
      expect(unboundReport.unboundKeys, <String>['ghost2099']);

      expect(
        () => CitationValidator.renderVerifiedMarkdown(
          hallucinatedProject,
          library,
          bindings,
          strict: true,
        ),
        throwsA(isA<UnverifiedCitationException>()),
      );

      // Broken binding pointing to a paperId deleted from the local map.
      final Map<String, PaperRecord> incompleteLibrary = <String, PaperRecord>{
        enJournalPaper.id: enJournalPaper,
      };
      const WritingProjectRecord danglingProject = WritingProjectRecord(
        id: 'proj-dangling',
        title: 'Dangling Reference',
        citationStyle: CitationStyle.gbT7714,
        draftMd: 'Using removed paper [@zhang2024].',
        createdAt: '2025-01-01T00:00:00Z',
        updatedAt: '2025-01-01T00:00:00Z',
      );
      final CitationValidationReport missingReport = CitationValidator.validate(
        draftMd: danglingProject.draftMd,
        papersById: incompleteLibrary,
        citations: bindings,
      );
      expect(missingReport.valid, isFalse);
      expect(missingReport.missingPaperIds, contains('paper-zh-1'));
      expect(
        () => CitationValidator.renderVerifiedMarkdown(
          danglingProject,
          incompleteLibrary,
          bindings,
          strict: true,
        ),
        throwsA(isA<UnverifiedCitationException>()),
      );
    });
  });

  group('ZipArchiveBuilder & DocxExporter', () {
    test('computes standard IEEE 802.3 CRC-32 and round-trips STORE + DEFLATE entries', () {
      final int checkVector = ZipArchiveBuilder.crc32(
        Uint8List.fromList(utf8.encode('123456789')),
      );
      expect(checkVector, 0xCBF43926);

      final ZipArchiveBuilder builder = ZipArchiveBuilder();
      builder.addText('tiny.txt', 'hi');
      builder.addText(
        'compressible.txt',
        List<String>.filled(80, '云南农业大学 Academic Paper Export ').join(),
      );
      final Uint8List zipBytes = builder.build();
      final Map<String, Uint8List> extracted =
          ZipArchiveReader.extractAll(zipBytes);

      expect(extracted.keys, containsAll(<String>['tiny.txt', 'compressible.txt']));
      expect(utf8.decode(extracted['tiny.txt']!), 'hi');
      expect(
        utf8.decode(extracted['compressible.txt']!),
        contains('云南农业大学 Academic Paper Export'),
      );
    });

    test('exports valid OOXML .docx package with Chinese/English content, XML escaping, and verified citations', () async {
      final Map<String, PaperRecord> library = <String, PaperRecord>{
        zhPaper.id: zhPaper,
        enJournalPaper.id: enJournalPaper,
      };
      const List<WritingCitationRecord> citations = <WritingCitationRecord>[
        WritingCitationRecord(
          projectId: 'p-docx',
          paperId: 'paper-zh-1',
          citeKey: 'zhang2024',
          createdAt: '2025-01-01T00:00:00Z',
        ),
        WritingCitationRecord(
          projectId: 'p-docx',
          paperId: 'paper-en-2',
          citeKey: 'picard2023',
          createdAt: '2025-01-01T00:00:01Z',
        ),
      ];

      const WritingProjectRecord project = WritingProjectRecord(
        id: 'p-docx',
        title: '云农之窗：高原农业AI综述 & 评测',
        citationStyle: CitationStyle.gbT7714,
        draftMd: '''
# 1. 研究背景

本文对比了**多光谱成像**与深度学习在病害检测中的表现 [@zhang2024; @picard2023]。
同时验证 XML 特殊字符转义：<tag> & "quotes" 'ok'。

## 1.1 主要贡献

- 构建了防幻觉引用校验链路 [@zhang2024]
- 支持 **GB/T 7714-2015** 与 *APA 7th* 导出

### 1.1.1 细节说明

实验结果可复现。
''',
        createdAt: '2025-01-01T00:00:00Z',
        updatedAt: '2025-01-01T00:00:00Z',
      );

      final Uint8List docxBytes = DocxExporter.exportDocxBytes(
        project: project,
        papersById: library,
        citations: citations,
      );

      // Verify ZIP magic bytes PK\x03\x04.
      expect(docxBytes[0], 0x50);
      expect(docxBytes[1], 0x4B);
      expect(docxBytes[2], 0x03);
      expect(docxBytes[3], 0x04);

      final Map<String, Uint8List> parts = ZipArchiveReader.extractAll(docxBytes);
      expect(
        parts.keys,
        containsAll(<String>[
          '[Content_Types].xml',
          '_rels/.rels',
          'word/_rels/document.xml.rels',
          'word/styles.xml',
          'word/document.xml',
        ]),
      );

      final String stylesXml = utf8.decode(parts['word/styles.xml']!);
      expect(stylesXml, contains('SimSun'));
      expect(stylesXml, contains('Calibri'));
      expect(stylesXml, contains('styleId="Heading1"'));
      expect(stylesXml, contains('styleId="Title"'));

      final String docXml = utf8.decode(parts['word/document.xml']!);
      // Title & headings & list bullet & bold run
      expect(docXml, contains('云农之窗：高原农业AI综述 &amp; 评测'));
      expect(docXml, contains('<w:pStyle w:val="Title"/>'));
      expect(docXml, contains('<w:pStyle w:val="Heading1"/>'));
      expect(docXml, contains('<w:pStyle w:val="Heading2"/>'));
      expect(docXml, contains('<w:pStyle w:val="Heading3"/>'));
      expect(docXml, contains('<w:pStyle w:val="ListBullet"/>'));
      expect(docXml, contains('<w:b/>'));
      expect(docXml, contains('多光谱成像'));
      // XML escaping verified
      expect(docXml, contains('&lt;tag&gt; &amp; &quot;quotes&quot; &apos;ok&apos;'));
      // Verified inline citations & bibliography
      expect(docXml, contains('[1, 2]'));
      expect(docXml, contains('参考文献'));
      expect(docXml, contains('[1] 张三, 李四. 基于深度学习的云南高原作物病害识别[J].'));
      expect(
        docXml,
        contains('[2] Jean-Luc Picard, Grace Hopper. Multispectral Sensing in Precision Agriculture[J].'),
      );

      // Strict mode blocks exporting a draft with unverified citations.
      final WritingProjectRecord badProject = project.copyWith(
        draftMd: 'Unverified claim [@madeup2026].',
      );
      expect(
        () => DocxExporter.exportDocxBytes(
          project: badProject,
          papersById: library,
          citations: citations,
          strictCitations: true,
        ),
        throwsA(isA<UnverifiedCitationException>()),
      );

      // File export round-trip
      final Directory tempDir =
          await Directory.systemTemp.createTemp('yunong_docx_test_');
      addTearDown(() => tempDir.delete(recursive: true));

      final File docxFile = await DocxExporter.exportDocxFile(
        File('${tempDir.path}${Platform.pathSeparator}out.docx'),
        project: project,
        papersById: library,
        citations: citations,
      );
      expect(docxFile.existsSync(), isTrue);
      expect(docxFile.lengthSync(), docxBytes.length);

      final File mdFile = await DocxExporter.exportMarkdownFile(
        File('${tempDir.path}${Platform.pathSeparator}out.md'),
        project: project,
        papersById: library,
        citations: citations,
      );
      expect(mdFile.existsSync(), isTrue);
      expect(mdFile.readAsStringSync(), contains('## 参考文献'));
    });
  });
}
