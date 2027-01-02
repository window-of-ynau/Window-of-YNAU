import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/capabilities/reading/reading_file_importer.dart';
import 'package:yunong/src/capabilities/reading/reading_page.dart';
import 'package:yunong/src/capabilities/reading/reading_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/l10n/learning_strings.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/theme/themes.dart';

void main() {
  group('ReadingFileImporter.parsePickedFile unit tests', () {
    test('valid .md with # Heading extracts heading, strips trailing #, normalizes CRLF', () {
      const String raw = '\r\n\r\n# 植物生理学第 3 章 ##\r\n\r\n## 光反应\r**叶绿素**吸收光能。\r\n\r\n';
      final ReadingImportResult result = ReadingFileImporter.parsePickedFile(
        PickedReadingFile(
          name: 'C:\\courses\\notes.MD',
          bytes: Uint8List.fromList(utf8.encode(raw)),
        ),
      );

      expect(result.title, '植物生理学第 3 章');
      expect(result.body, '# 植物生理学第 3 章 ##\n\n## 光反应\n**叶绿素**吸收光能。');
      expect(result.hadMalformedUtf8, isFalse);
    });

    test('valid .txt without heading uses filename stem and strips UTF-8 BOM', () {
      const String text = '第一段：土壤有机质是微生物能量的主要来源。\n第二段：碳氮比影响矿化速率。';
      final List<int> withBom = <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(text)];
      final ReadingImportResult result = ReadingFileImporter.parsePickedFile(
        PickedReadingFile(
          name: '土壤学复习提纲.txt',
          bytes: Uint8List.fromList(withBom),
        ),
      );

      expect(result.title, '土壤学复习提纲');
      expect(result.body, text);
      expect(result.hadMalformedUtf8, isFalse);
    });

    test('valid .markdown without H1 and empty stem falls back to untitledDocument', () {
      final ReadingImportResult result = ReadingFileImporter.parsePickedFile(
        PickedReadingFile(
          name: '.markdown',
          bytes: Uint8List.fromList(utf8.encode('## 仅二级标题\n正文内容')),
        ),
      );

      expect(result.title, ReadingS.untitledDocument);
      expect(result.body, '## 仅二级标题\n正文内容');
      expect(result.hadMalformedUtf8, isFalse);
    });

    test('ignores # heading inside fenced code block when extracting title', () {
      const String md = '```bash\n# shell comment\n```\n# 真正的标题\n内容';
      final ReadingImportResult result = ReadingFileImporter.parsePickedFile(
        PickedReadingFile(
          name: 'fallback.md',
          bytes: Uint8List.fromList(utf8.encode(md)),
        ),
      );

      expect(result.title, '真正的标题');
    });

    test('rejects oversized file by bytes or declared sizeBytes with fileTooLarge', () {
      expect(
        () => ReadingFileImporter.parsePickedFile(
          PickedReadingFile(
            name: 'big.md',
            bytes: Uint8List.fromList(List<int>.filled(64, 0x61)),
          ),
          maxBytes: 32,
        ),
        throwsA(
          isA<ReadingImportException>().having(
            (ReadingImportException e) => e.reason,
            'reason',
            ReadingImportReason.fileTooLarge,
          ),
        ),
      );

      expect(
        () => ReadingFileImporter.parsePickedFile(
          PickedReadingFile(
            name: 'big_declared.txt',
            bytes: Uint8List.fromList(utf8.encode('hello')),
            sizeBytes: kMaxReadingImportBytes + 1,
          ),
        ),
        throwsA(
          isA<ReadingImportException>().having(
            (ReadingImportException e) => e.reason,
            'reason',
            ReadingImportReason.fileTooLarge,
          ),
        ),
      );
    });

    test('rejects unsupported extensions (.pdf, .exe, none) with unsupportedExtension', () {
      for (final String name in <String>['slides.pdf', 'tool.exe', 'README']) {
        expect(
          () => ReadingFileImporter.parsePickedFile(
            PickedReadingFile(
              name: name,
              bytes: Uint8List.fromList(utf8.encode('content')),
            ),
          ),
          throwsA(
            isA<ReadingImportException>().having(
              (ReadingImportException e) => e.reason,
              'reason',
              ReadingImportReason.unsupportedExtension,
            ),
          ),
        );
      }
    });

    test('rejects binary file containing NUL byte 0x00 with binaryOrUnreadable', () {
      expect(
        () => ReadingFileImporter.parsePickedFile(
          PickedReadingFile(
            name: 'corrupt.txt',
            bytes: Uint8List.fromList(<int>[0x41, 0x42, 0x00, 0x43]),
          ),
        ),
        throwsA(
          isA<ReadingImportException>().having(
            (ReadingImportException e) => e.reason,
            'reason',
            ReadingImportReason.binaryOrUnreadable,
          ),
        ),
      );
    });

    test('tolerates malformed UTF-8 bytes via lossy fallback with hadMalformedUtf8 == true', () {
      final List<int> mixedBytes = <int>[
        ...utf8.encode('# 乱码容错测试\n'),
        0xFF,
        0xFE,
        ...utf8.encode('\n后续正常正文'),
      ];
      final ReadingImportResult result = ReadingFileImporter.parsePickedFile(
        PickedReadingFile(
          name: 'legacy.md',
          bytes: Uint8List.fromList(mixedBytes),
        ),
      );

      expect(result.title, '乱码容错测试');
      expect(result.hadMalformedUtf8, isTrue);
      expect(result.body, contains('\uFFFD'));
      expect(result.body, contains('后续正常正文'));
    });

    test('rejects empty, whitespace-only, and BOM-only files with emptyFile', () {
      final List<Uint8List> payloads = <Uint8List>[
        Uint8List(0),
        Uint8List.fromList(<int>[0xEF, 0xBB, 0xBF]),
        Uint8List.fromList(utf8.encode('  \r\n\t\n  ')),
      ];
      for (final Uint8List bytes in payloads) {
        expect(
          () => ReadingFileImporter.parsePickedFile(
            PickedReadingFile(name: 'empty.md', bytes: bytes),
          ),
          throwsA(
            isA<ReadingImportException>().having(
              (ReadingImportException e) => e.reason,
              'reason',
              ReadingImportReason.emptyFile,
            ),
          ),
        );
      }
    });
  });

  group('ReadingPage local file import widget tests (real SQLite)', () {
    late Directory tempDir;
    late String dbPath;
    late PersonalDatabase db;
    late ReadingService service;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('yunong_reading_import_');
      dbPath = '${tempDir.path}${Platform.pathSeparator}personal.db';
      db = PersonalDatabase.open(dbPath);
      service = ReadingService(db);
    });

    tearDown(() {
      db.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    testWidgets(
      'imports .md file via reading-import-file-btn, persists to personal.db, and survives DB reload',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        const String mdContent =
            '# 农业气象学导论\r\n\r\n## 第一节 太阳辐射\r\n**光合有效辐射**：植物光合作用可利用的波段。\r\n\r\n## 第二节 积温\r\n活动积温：高于生物学下限温度的日均温总和。';

        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(AppThemeId.minimalBlack, Brightness.light),
            home: ReadingPage(
              service: service,
              isDesktop: true,
              filePicker: () async => PickedReadingFile(
                name: 'agrometeorology.md',
                bytes: Uint8List.fromList(utf8.encode(mdContent)),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('reading-import-file-btn')), findsOneWidget);
        expect(find.byKey(const Key('reading-empty-import-file')), findsOneWidget);

        await tester.tap(find.byKey(const Key('reading-import-file-btn')));
        await tester.pumpAndSettle();

        // Success SnackBar & reader content shown
        expect(
          find.text(ReadingS.importFileSuccess('农业气象学导论')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('reading-desktop-split')), findsOneWidget);
        expect(find.text('农业气象学导论'), findsWidgets);
        expect(find.text('第一节 太阳辐射'), findsWidgets);
        expect(find.text('光合有效辐射'), findsWidgets);

        // Verify persisted in SQLite across DB close & reopen
        final List<ReadingDocument> beforeClose = service.listDocuments();
        expect(beforeClose, hasLength(1));
        expect(beforeClose.first.title, '农业气象学导论');
        expect(beforeClose.first.sections.length, 3);

        // Unmount widget, close DB, reopen fresh DB + ReadingPage
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        db.close();

        db = PersonalDatabase.open(dbPath);
        service = ReadingService(db);
        expect(service.listDocuments(), hasLength(1));

        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(AppThemeId.minimalBlack, Brightness.light),
            home: ReadingPage(
              service: service,
              isDesktop: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('reading-desktop-split')), findsOneWidget);
        expect(find.text('农业气象学导论'), findsWidgets);
        expect(find.text('第二节 积温'), findsWidgets);
      },
    );

    testWidgets('oversized file shows error SnackBar and does not insert into DB', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.minimalBlack, Brightness.light),
          home: ReadingPage(
            service: service,
            isDesktop: true,
            filePicker: () async => PickedReadingFile(
              name: 'huge.md',
              bytes: Uint8List.fromList(utf8.encode('# Huge')),
              sizeBytes: kMaxReadingImportBytes + 128,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('reading-import-file-btn')));
      await tester.pumpAndSettle();

      expect(find.text(ReadingS.importErrorFileTooLarge), findsOneWidget);
      expect(service.listDocuments(), isEmpty);
      expect(find.byKey(const Key('reading-empty-import-file')), findsOneWidget);
    });

    testWidgets('malformed UTF-8 file persists decoded content and shows warning SnackBar', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final List<int> badUtf8 = <int>[
        ...utf8.encode('# 编码容错讲义\n'),
        0xC3,
        0x28,
        ...utf8.encode('\n正常段落'),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.minimalBlack, Brightness.light),
          home: ReadingPage(
            service: service,
            isDesktop: true,
            filePicker: () async => PickedReadingFile(
              name: 'legacy_gbk.txt',
              bytes: Uint8List.fromList(badUtf8),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('reading-import-file-btn')));
      await tester.pumpAndSettle();

      expect(
        find.text(ReadingS.importFileUtf8Warning('编码容错讲义')),
        findsOneWidget,
      );
      final List<ReadingDocument> docs = service.listDocuments();
      expect(docs, hasLength(1));
      expect(docs.first.title, '编码容错讲义');
      expect(docs.first.body, contains('\uFFFD'));
      expect(docs.first.body, contains('正常段落'));
    });

    testWidgets('cancelled picker (null) is a clean no-op', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.minimalBlack, Brightness.light),
          home: ReadingPage(
            service: service,
            isDesktop: true,
            filePicker: () async => null,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('reading-import-file-btn')));
      await tester.pumpAndSettle();

      expect(service.listDocuments(), isEmpty);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.byKey(const Key('reading-empty-import-file')), findsOneWidget);
    });

    testWidgets('prevents duplicate concurrent imports while picker is active and opens mobile reader', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      int pickerCalls = 0;
      final Completer<PickedReadingFile?> completer =
          Completer<PickedReadingFile?>();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.minimalBlack, Brightness.dark),
          home: ReadingPage(
            service: service,
            isDesktop: false,
            filePicker: () {
              pickerCalls++;
              return completer.future;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('reading-import-file-btn')));
      await tester.pump();
      // Second tap while in-flight should be ignored
      await tester.tap(find.byKey(const Key('reading-import-file-btn')));
      await tester.pump();

      expect(pickerCalls, 1);

      completer.complete(
        PickedReadingFile(
          name: 'mobile_note.txt',
          bytes: Uint8List.fromList(utf8.encode('移动端导入正文内容')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reading-mobile-reader')), findsOneWidget);
      expect(find.text('mobile_note'), findsWidgets);
      expect(
        find.text(ReadingS.importFileSuccess('mobile_note')),
        findsOneWidget,
      );
    });
  });
}
