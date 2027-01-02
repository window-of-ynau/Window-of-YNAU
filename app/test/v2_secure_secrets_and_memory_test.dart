import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/local_search_service.dart';
import 'package:yunong/src/core/memory/sqlite_memory_api.dart';
import 'package:yunong/src/core/memory_service.dart';
import 'package:yunong/src/core/secret_service.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';

const String _sampleSecret = 'sk-live-0123456789abcdef0123456789abcdef';

void main() {
  tearDown(() {
    PersonalDatabasePool.closeAll();
  });

  group('SecureStorageSecretBackend', () {
    test('async save / status / get / delete lifecycle without plaintext leakage', () async {
      final InMemorySecureStorageClient client = InMemorySecureStorageClient();
      final SecureStorageSecretBackend backend = SecureStorageSecretBackend(
        client: client,
        backendName: 'windows-dpapi',
      );

      final SecureSecretStatus initial = await backend.status('provider_openai');
      expect(initial.present, isFalse);
      expect(initial.set, isFalse);
      expect(initial.backend, 'windows-dpapi');

      final SecureSecretStatus saved =
          await backend.save('provider_openai', _sampleSecret);
      expect(saved.present, isTrue);
      expect(saved.set, isTrue);
      expect(saved.masked, 'sk-****cdef');
      expect(saved.backend, 'windows-dpapi');
      expect(saved.degraded, isFalse);
      expect(saved.broken, isFalse);
      expect(saved.toString(), isNot(contains(_sampleSecret)));
      expect(backend.toString(), isNot(contains(_sampleSecret)));

      expect(await backend.get('provider_openai'), _sampleSecret);

      final SecureSecretStatus queried = await backend.status('provider_openai');
      expect(queried.present, isTrue);
      expect(queried.masked, 'sk-****cdef');

      expect(await backend.delete('provider_openai'), isTrue);
      expect(await backend.delete('provider_openai'), isFalse);
      expect(await backend.get('provider_openai'), isNull);
      expect((await backend.status('provider_openai')).present, isFalse);
    });

    test('integrates with SecretService and persists across preload restart', () async {
      final InMemorySecureStorageClient sharedClient = InMemorySecureStorageClient();
      final SecureStorageSecretBackend firstRun = SecureStorageSecretBackend(
        client: sharedClient,
        backendName: 'android-keystore',
      );
      final SecretService service1 = SecretService(backend: firstRun);

      final SecretStatus saved =
          await service1.save(SecretService.byokKeyName, _sampleSecret);
      expect(saved.set, isTrue);
      expect(saved.masked, 'sk-****cdef');
      await firstRun.flush();

      // Simulate cold app restart using a fresh backend instance on the same keystore.
      final SecureStorageSecretBackend secondRun = SecureStorageSecretBackend(
        client: sharedClient,
        backendName: 'android-keystore',
      );
      await secondRun.preload();
      final SecretService service2 = SecretService(backend: secondRun);

      final SecretStatus restored = await service2.status(SecretService.byokKeyName);
      expect(restored.set, isTrue);
      expect(restored.usable, isTrue);
      expect(restored.masked, 'sk-****cdef');

      expect(await service2.delete(SecretService.byokKeyName), isTrue);
      await secondRun.flush();
      expect(sharedClient.rawEntries, isEmpty);
    });

    test('validates key names & value limits and never leaks plaintext in exceptions', () async {
      final SecureStorageSecretBackend backend = SecureStorageSecretBackend(
        client: InMemorySecureStorageClient(),
      );
      final SecretService service = SecretService(backend: backend);

      for (final String badKey in const <String>['', 'UPPER', 'bad key', '../escape']) {
        await expectLater(
          backend.save(badKey, _sampleSecret),
          throwsA(
            isA<SecretException>()
                .having((SecretException e) => e.code, 'code', 'BAD_INPUT')
                .having((SecretException e) => e.message, 'message', isNot(contains(_sampleSecret)))
                .having((SecretException e) => e.toString(), 'toString', isNot(contains(_sampleSecret))),
          ),
        );
        await expectLater(
          service.status(badKey),
          throwsA(isA<SecretException>().having((SecretException e) => e.code, 'code', 'BAD_INPUT')),
        );
      }

      await expectLater(
        backend.save('byok_api_key', '   '),
        throwsA(isA<SecretException>().having((SecretException e) => e.code, 'code', 'BAD_INPUT')),
      );
      await expectLater(
        backend.save('byok_api_key', 'x' * 4097),
        throwsA(isA<SecretException>().having((SecretException e) => e.code, 'code', 'BAD_INPUT')),
      );
    });

    test('handles degraded write failure and broken decrypt failure honestly', () async {
      final InMemorySecureStorageClient client =
          InMemorySecureStorageClient(failWrites: true);
      final SecureStorageSecretBackend backend = SecureStorageSecretBackend(
        client: client,
        backendName: 'flutter_secure_storage',
      );

      final SecureSecretStatus degradedStatus =
          await backend.save('byok_api_key', _sampleSecret);
      expect(degradedStatus.present, isTrue);
      expect(degradedStatus.degraded, isTrue);
      expect(degradedStatus.degradedHint, contains('仅内存生效'));
      expect(await backend.get('byok_api_key'), _sampleSecret);

      // Simulate broken persisted entry on a fresh backend where reads throw.
      final InMemorySecureStorageClient brokenClient = InMemorySecureStorageClient(
        initialValues: <String, String>{'byok_api_key': _sampleSecret},
        failReads: true,
      );
      final SecureStorageSecretBackend brokenBackend = SecureStorageSecretBackend(
        client: brokenClient,
        backendName: 'windows-dpapi',
      );
      final SecureSecretStatus brokenStatus = await brokenBackend.status('byok_api_key');
      expect(brokenStatus.present, isTrue);
      expect(brokenStatus.broken, isTrue);
      expect(brokenStatus.usable, isFalse);
      expect(brokenStatus.masked, '****');

      await expectLater(
        brokenBackend.get('byok_api_key'),
        throwsA(
          isA<SecretException>()
              .having((SecretException e) => e.code, 'code', 'STORAGE')
              .having((SecretException e) => e.message, 'message', isNot(contains(_sampleSecret))),
        ),
      );
    });
  });

  group('MemorySecretBackend', () {
    test('works deterministically for tests with both async and SecretService APIs', () async {
      final MemorySecretBackend backend = MemorySecretBackend(degraded: true);
      final SecretService service = SecretService(backend: backend);

      final SecretStatus saved = await service.save('provider_deepseek', _sampleSecret);
      expect(saved.set, isTrue);
      expect(saved.degraded, isTrue);
      expect(saved.masked, 'sk-****cdef');
      expect(await backend.get('provider_deepseek'), _sampleSecret);
      expect(backend.toString(), isNot(contains(_sampleSecret)));

      expect(await service.delete('provider_deepseek'), isTrue);
      expect((await service.status('provider_deepseek')).set, isFalse);
    });
  });

  group('SqliteMemoryApi & SqliteLocalSearchBackend', () {
    test('MemoryService CRUD works end-to-end against PersonalDatabase', () async {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      final MemoryService service = MemoryService(
        api: SqliteMemoryApi(database: db),
        dbPath: ':memory:',
      );

      final int id1 = await service.save(
        kind: MemoryKind.fact,
        title: '生活习惯',
        content: '雨伞是黑色的',
      );
      final int id2 = await service.save(
        kind: MemoryKind.note,
        title: '高数笔记',
        content: '高等数学第三章中值定理推导',
      );
      expect(id1, greaterThan(0));
      expect(id2, greaterThan(id1));

      final List<MemoryEntry> all = await service.list();
      expect(all, hasLength(2));

      final List<MemoryEntry> facts = await service.list(kind: MemoryKind.fact);
      expect(facts, hasLength(1));
      expect(facts.single.content, '雨伞是黑色的');

      // Update preserves ID and updates content
      final int updatedId = await service.save(
        entry: facts.single,
        kind: MemoryKind.fact,
        title: '生活习惯',
        content: '雨伞是深蓝色的',
      );
      expect(updatedId, id1);
      expect((await service.list(kind: MemoryKind.fact)).single.content, '雨伞是深蓝色的');

      // Updating a non-existent ID throws BAD_INPUT (never silently inserts)
      await expectLater(
        service.save(
          entry: const MemoryEntry(
            id: 99999,
            kind: MemoryKind.note,
            title: 'x',
            content: 'y',
          ),
          kind: MemoryKind.note,
          title: 'x',
          content: 'z',
        ),
        throwsA(isA<MemoryException>().having((MemoryException e) => e.code, 'code', 'BAD_INPUT')),
      );

      // Empty content rejected with BAD_INPUT
      await expectLater(
        service.save(kind: MemoryKind.note, title: '空', content: '   '),
        throwsA(isA<MemoryException>().having((MemoryException e) => e.code, 'code', 'BAD_INPUT')),
      );

      // Delete removes entry
      expect(await service.delete(facts.single), isTrue);
      expect(await service.list(), hasLength(1));
    });

    test('LocalSearchService searches both memories and courses with CJK fallback and 512-rune guard', () async {
      final Directory tempDir = Directory.systemTemp.createTempSync('yn_search_');
      addTearDown(() {
        PersonalDatabasePool.closeAll();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final String dbPath = '${tempDir.path}${Platform.pathSeparator}personal.db';
      final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
      db.insertMemoryItem(
        kind: 'fact',
        title: '日常物品',
        content: '雨伞是黑色的',
      );
      db.replaceCoursesForTerm(
        term: '2025-2026-2',
        courses: const <CourseDraft>[
          CourseDraft(
            name: '高等数学',
            teacher: '陈教授',
            room: '主楼201',
            weekday: 1,
            startSection: 1,
            endSection: 2,
            weeks: <int>[1, 2, 3, 4],
            rawWeeks: '1-4周',
          ),
        ],
      );

      // Resolve via PersonalDatabasePool using dbPath (no injected DB).
      final SqliteLocalSearchBackend backend = SqliteLocalSearchBackend();
      final LocalSearchService searchService =
          LocalSearchService(backend: backend, dbPath: dbPath);

      final List<LocalSearchHit> umbrellaHits = await searchService.search('雨伞');
      expect(umbrellaHits, hasLength(1));
      expect(umbrellaHits.single.title, '日常物品');
      expect(umbrellaHits.single.citation, contains('【本地资料·日常物品】'));

      final List<LocalSearchHit> courseHits = await searchService.search('高数');
      expect(courseHits, hasLength(1));
      expect(courseHits.single.title, '高等数学');
      expect(courseHits.single.snippet, contains('主楼201'));

      expect(await searchService.search('   '), isEmpty);

      // Exact 512 runes allowed; 513 runes throws SearchQueryTooLong both directly & via service.
      final String tooLong = '字' * 513;
      expect(
        () => backend.search(query: tooLong, limit: 8, dbPath: dbPath),
        throwsA(isA<SearchQueryTooLong>()),
      );
      await expectLater(
        searchService.search(tooLong),
        throwsA(isA<SearchQueryTooLong>()),
      );
    });
  });

  group('FlutterSecureStorageClient (native MethodChannel)', () {
    test('roundtrips write / read / readAll / delete with isolated secretsDir and no plaintext on disk', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const MethodChannel channel = MethodChannel('yunong/secure_storage_test');
      final Map<String, String> mockAndroidPrefs = <String, String>{};
      final Directory tempDir = Directory.systemTemp.createTempSync('yn_dpapi_');
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        final Map<Object?, Object?> args =
            (call.arguments as Map<Object?, Object?>?) ?? <Object?, Object?>{};
        switch (call.method) {
          case 'protect':
          case 'unprotect':
            final Uint8List bytes = args['bytes']! as Uint8List;
            return Uint8List.fromList(bytes.map((int b) => b ^ 0x5A).toList());
          case 'write':
            mockAndroidPrefs[args['key']! as String] = args['value']! as String;
            return null;
          case 'read':
            return mockAndroidPrefs[args['key']! as String];
          case 'delete':
            mockAndroidPrefs.remove(args['key']! as String);
            return null;
          case 'readAll':
            return Map<String, String>.from(mockAndroidPrefs);
          default:
            throw MissingPluginException();
        }
      });

      final FlutterSecureStorageClient client = FlutterSecureStorageClient(
        channel: channel,
        keyPrefix: 'yunong.secret.',
        secretsDirProvider: () => tempDir.path,
      );

      await client.write(key: 'provider_deepseek', value: _sampleSecret);
      expect(await client.read(key: 'provider_deepseek'), _sampleSecret);

      // Verify on Windows that disk files never contain raw plaintext secret.
      if (Platform.isWindows) {
        final List<File> dpapiFiles = tempDir
            .listSync()
            .whereType<File>()
            .where((File f) => f.path.endsWith('.dpapi'))
            .toList();
        expect(dpapiFiles, hasLength(1));
        final String rawDisk = String.fromCharCodes(dpapiFiles.single.readAsBytesSync());
        expect(rawDisk.contains(_sampleSecret), isFalse);
      }

      final Map<String, String> all = await client.readAll();
      expect(all, <String, String>{'provider_deepseek': _sampleSecret});

      await client.delete(key: 'provider_deepseek');
      expect(await client.read(key: 'provider_deepseek'), isNull);
      expect(await client.readAll(), isEmpty);
    });
  });
}
