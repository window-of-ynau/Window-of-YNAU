import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/kb/kb_crypto.dart';
import 'package:yunong/src/core/kb/kb_engine.dart';
import 'package:yunong/src/core/kb/kb_models.dart';
import 'package:yunong/src/core/memory/learner_memory_engine.dart';
import 'package:yunong/src/core/memory_service.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';
import 'package:yunong/src/core/turn/context_compactor.dart';
import 'package:yunong/src/core/turn/tool_registry.dart';
import 'package:yunong/src/core/turn/turn_engine.dart';
import 'package:yunong/src/l10n/memory_kb_strings.dart';
import 'package:yunong/src/memory/kb_pack_panel.dart';
import 'package:yunong/src/memory/memory_page.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/theme/themes.dart';

class _InMemoryFakeMemoryApi implements MemoryApi {
  final List<Map<String, dynamic>> rows = <Map<String, dynamic>>[];
  int _nextId = 1;

  @override
  List<Map<String, dynamic>> list({
    String kind = '',
    int limit = 200,
    required String dbPath,
  }) {
    return rows
        .where((Map<String, dynamic> r) => kind.isEmpty || r['kind'] == kind)
        .take(limit)
        .toList();
  }

  @override
  Map<String, dynamic> upsert({
    required String kind,
    required String title,
    required String content,
    required String source,
    required String idOrEmpty,
    required String dbPath,
  }) {
    final int id = _nextId++;
    rows.add(<String, dynamic>{
      'id': id,
      'kind': kind,
      'title': title,
      'content': content,
      'source': source,
      'updated_at': 1700000000 + id,
      'expires_at': null,
    });
    return <String, dynamic>{
      'ok': true,
      'data': <String, dynamic>{'id': id, 'evicted': 0},
    };
  }

  @override
  Map<String, dynamic> delete({required String id, required String dbPath}) {
    rows.removeWhere((Map<String, dynamic> r) => '${r['id']}' == id);
    return <String, dynamic>{
      'ok': true,
      'data': <String, dynamic>{'deleted': true},
    };
  }
}

Future<List<ChatEvent>> _collectTurnEvents(
  DartChatBackend backend,
  Map<String, dynamic> requestBody,
) async {
  final Completer<List<ChatEvent>> done = Completer<List<ChatEvent>>();
  final List<ChatEvent> events = <ChatEvent>[];
  backend.start(jsonEncode(requestBody), (String chunkJson) {
    final ChatEvent ev = ChatEvent.fromJsonString(chunkJson);
    events.add(ev);
    if (ev.isTerminal && !done.isCompleted) {
      done.complete(events);
    }
    return true;
  });
  return done.future.timeout(const Duration(seconds: 15));
}

Future<void> _writeOpenAiSse(
  HttpResponse res,
  List<Map<String, dynamic>> chunks,
) async {
  res.statusCode = 200;
  res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
  for (final Map<String, dynamic> chunk in chunks) {
    res.write('data: ${jsonEncode(chunk)}\n\n');
  }
  res.write('data: [DONE]\n\n');
  await res.close();
}

void main() {
  group('TurnEngine DSH-DCP compaction, memory_restore & learner prompt injection', () {
    late Directory tempDir;
    late String dbPath;
    HttpOverrides? savedHttpOverrides;

    setUp(() {
      savedHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      PersonalDatabasePool.closeAll();
      tempDir = Directory.systemTemp.createTempSync('ynau_w3_b1_turn_');
      dbPath = '${tempDir.path}${Platform.pathSeparator}personal.db';
    });

    tearDown(() {
      HttpOverrides.global = savedHttpOverrides;
      PersonalDatabasePool.closeAll();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('triggers deterministic 0-LLM DCP compaction on pressure and lets model invoke memory_restore to recover pruned verbatim text', () async {
      final List<Map<String, dynamic>> capturedBodies = <Map<String, dynamic>>[];
      final RegExp blobRefRe = RegExp(r'memory://(dcp_[0-9a-f]{12})');
      int serverRound = 0;

      final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      server.listen((HttpRequest req) async {
        final String raw = await utf8.decoder.bind(req).join();
        final Map<String, dynamic> body =
            jsonDecode(raw) as Map<String, dynamic>;
        capturedBodies.add(body);
        serverRound += 1;

        if (serverRound == 1) {
          // Find the memory://dcp_... handle inside the compacted checkpoint.
          final List<dynamic> msgs = body['messages'] as List<dynamic>;
          String? foundRef;
          for (final dynamic m in msgs) {
            final String content = ((m as Map<String, dynamic>)['content'] as String?) ?? '';
            final RegExpMatch? match = blobRefRe.firstMatch(content);
            if (match != null) {
              foundRef = match.group(0);
              break;
            }
          }
          expect(foundRef, isNotNull, reason: 'DCP checkpoint must expose memory://dcp_<12hex>');

          await _writeOpenAiSse(req.response, <Map<String, dynamic>>[
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{
                    'tool_calls': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'index': 0,
                        'id': 'call_restore_1',
                        'type': 'function',
                        'function': <String, dynamic>{
                          'name': 'memory_restore',
                          'arguments': jsonEncode(<String, dynamic>{
                            'ref': foundRef,
                            'offset': 0,
                            'max_chars': 4000,
                          }),
                        },
                      },
                    ],
                  },
                  'finish_reason': null,
                },
              ],
            },
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': const <String, dynamic>{},
                  'finish_reason': 'tool_calls',
                },
              ],
            },
          ]);
        } else {
          await _writeOpenAiSse(req.response, <Map<String, dynamic>>[
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': const <String, dynamic>{
                    'content': 'Restored marker verified: UNIQUE-LAB-SEED-MARKER-987654321',
                  },
                  'finish_reason': null,
                },
              ],
            },
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': const <String, dynamic>{},
                  'finish_reason': 'stop',
                },
              ],
            },
          ]);
        }
      });

      final DartChatBackend backend = DartChatBackend(
        toolRegistry: ToolRegistry.withBuiltins(),
        dcpConfig: const DcpConfig(
          contextWindowTokens: 300,
          thresholdRatio: 0.5,
          headroomTokens: 20,
          keepTailMessages: 2,
          maxToolOutputChars: 120,
        ),
      );

      final List<Map<String, dynamic>> longHistory = <Map<String, dynamic>>[
        <String, dynamic>{'role': 'system', 'content': 'You are Yunong AI assistant.'},
        <String, dynamic>{
          'role': 'user',
          'content': 'Early experimental record: UNIQUE-LAB-SEED-MARKER-987654321. '
              'Please remember all soil nitrogen measurements from plot A through plot Z. '
              '${'detail-row-alpha-beta-gamma ' * 16}',
        },
        <String, dynamic>{
          'role': 'assistant',
          'content': 'Noted plot A-Z soil measurements. ${'analysis-summary-text ' * 14}',
        },
        <String, dynamic>{
          'role': 'user',
          'content': 'Second question about rice blast resistance genes. ${'gene-locus-notes ' * 12}',
        },
        <String, dynamic>{
          'role': 'assistant',
          'content': 'Summarized Pi-ta and Pi9 resistance genes. ${'gene-discussion ' * 12}',
        },
        <String, dynamic>{
          'role': 'user',
          'content': 'What was the exact unique marker from my earliest experimental record?',
        },
      ];

      final List<ChatEvent> events = await _collectTurnEvents(
        backend,
        <String, dynamic>{
          'channel': 'byok',
          'protocol': 'openai_completions',
          'base_url': 'http://${server.address.address}:${server.port}/v1',
          'api_key': 'sk-test-dcp-integration',
          'model': 'deepseek-chat',
          'db_path': dbPath,
          'messages': longHistory,
        },
      );

      expect(events.first.kind, ChatEventKind.meta);
      expect(events.first.tools, contains('memory_restore'));
      expect(events.last.kind, ChatEventKind.done);

      // Verify tool_call & tool_result events for memory_restore succeeded.
      final ChatEvent restoreCall = events.firstWhere(
        (ChatEvent e) => e.kind == ChatEventKind.toolCall && e.toolName == 'memory_restore',
      );
      expect(restoreCall.toolCallId, 'call_restore_1');
      final ChatEvent restoreResult = events.firstWhere(
        (ChatEvent e) => e.kind == ChatEventKind.toolResult && e.toolCallId == 'call_restore_1',
      );
      expect(restoreResult.toolOk, isTrue);

      // Round 1 outbound request had deterministic DCP checkpoint instead of raw 6 messages.
      expect(capturedBodies, hasLength(2));
      final List<dynamic> round1Msgs = capturedBodies[0]['messages'] as List<dynamic>;
      expect(round1Msgs.length, lessThan(longHistory.length));
      final String round1Joined = round1Msgs
          .map((dynamic m) => ((m as Map<String, dynamic>)['content'] as String?) ?? '')
          .join('\n');
      expect(round1Joined, contains(kDcpCheckpointHeader));
      expect(round1Joined, contains('memory://dcp_'));

      // Round 2 outbound request included the restored verbatim pruned text in tool message.
      final List<dynamic> round2Msgs = capturedBodies[1]['messages'] as List<dynamic>;
      final Map<String, dynamic> toolReply = round2Msgs
          .cast<Map<String, dynamic>>()
          .firstWhere((Map<String, dynamic> m) => m['role'] == 'tool');
      expect(toolReply['tool_call_id'], 'call_restore_1');
      expect(toolReply['content'] as String, contains('UNIQUE-LAB-SEED-MARKER-987654321'));

      // Blob persisted in personal.db memory_blobs table.
      final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
      expect(db.listMemoryBlobIds(), isNotEmpty);
    });

    test('prunes oversized older tool outputs across multi-round tool calls and stores verbatim payload in personal.db', () async {
      final List<Map<String, dynamic>> capturedBodies = <Map<String, dynamic>>[];
      int round = 0;

      final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      server.listen((HttpRequest req) async {
        final String raw = await utf8.decoder.bind(req).join();
        capturedBodies.add(jsonDecode(raw) as Map<String, dynamic>);
        round += 1;
        if (round == 1) {
          await _writeOpenAiSse(req.response, <Map<String, dynamic>>[
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{
                    'tool_calls': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'index': 0,
                        'id': 'call_big_1',
                        'type': 'function',
                        'function': <String, dynamic>{
                          'name': 'memory_search',
                          'arguments': '{"query":"soil"}',
                        },
                      },
                    ],
                  },
                },
              ],
            },
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{'index': 0, 'delta': const <String, dynamic>{}, 'finish_reason': 'tool_calls'},
              ],
            },
          ]);
        } else if (round == 2) {
          await _writeOpenAiSse(req.response, <Map<String, dynamic>>[
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': <String, dynamic>{
                    'tool_calls': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'index': 0,
                        'id': 'call_small_2',
                        'type': 'function',
                        'function': <String, dynamic>{
                          'name': 'timetable_query',
                          'arguments': '{}',
                        },
                      },
                    ],
                  },
                },
              ],
            },
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{'index': 0, 'delta': const <String, dynamic>{}, 'finish_reason': 'tool_calls'},
              ],
            },
          ]);
        } else {
          await _writeOpenAiSse(req.response, <Map<String, dynamic>>[
            <String, dynamic>{
              'choices': <Map<String, dynamic>>[
                <String, dynamic>{
                  'index': 0,
                  'delta': const <String, dynamic>{'content': 'All done.'},
                  'finish_reason': 'stop',
                },
              ],
            },
          ]);
        }
      });

      final String hugeToolOutput = 'SOIL-RECORD-ENTRY-' * 40; // 720 chars > 120
      final DartChatBackend backend = DartChatBackend(
        dcpConfig: const DcpConfig(
          contextWindowTokens: 32768,
          maxToolOutputChars: 120,
        ),
        toolExecutor: (String name, Map<String, dynamic> args, ToolExecutionContext ctx) async {
          if (name == 'memory_search') {
            return ToolExecutionResult.success(
              summary: 'found soil log',
              data: hugeToolOutput,
            );
          }
          return const ToolExecutionResult.success(summary: 'Monday 08:00');
        },
      );

      final List<ChatEvent> events = await _collectTurnEvents(
        backend,
        <String, dynamic>{
          'channel': 'byok',
          'protocol': 'openai_completions',
          'base_url': 'http://${server.address.address}:${server.port}/v1',
          'api_key': 'sk-test-tool-prune',
          'model': 'deepseek-chat',
          'db_path': dbPath,
          'messages': const <Map<String, dynamic>>[
            <String, dynamic>{'role': 'user', 'content': 'Check soil log then timetable'},
          ],
        },
      );

      expect(events.last.kind, ChatEventKind.done);
      expect(capturedBodies, hasLength(3));

      // On Round 2, call_big_1 is still the live trailing tool output -> kept verbatim.
      final List<Map<String, dynamic>> r2Msgs =
          (capturedBodies[1]['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      final Map<String, dynamic> r2BigTool =
          r2Msgs.firstWhere((Map<String, dynamic> m) => m['tool_call_id'] == 'call_big_1');
      expect(r2BigTool['content'], hugeToolOutput);

      // On Round 3, call_big_1 is now an older tool output -> pruned to memory://dcp_<12hex>.
      final List<Map<String, dynamic>> r3Msgs =
          (capturedBodies[2]['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      final Map<String, dynamic> r3BigTool =
          r3Msgs.firstWhere((Map<String, dynamic> m) => m['tool_call_id'] == 'call_big_1');
      final String prunedContent = r3BigTool['content'] as String;
      expect(prunedContent, startsWith(kDcpPrunedToolPrefix));
      final String expectedId = computeDcpBlobId(hugeToolOutput);
      expect(prunedContent, contains('memory://$expectedId'));

      // Verbatim payload is stored in PersonalDatabase.
      final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
      expect(db.getMemoryBlob(expectedId), hugeToolOutput);
    });

    test('injects L3 learner profile and L2 weakness into outbound system prompt when DB has learner memory', () async {
      // Seed personal.db with L3 profile and L2 weakness.
      final PersonalDatabase db = PersonalDatabasePool.open(dbPath);
      final LearnerMemoryEngine learner = LearnerMemoryEngine(db);
      learner.setProfileField(LearnerProfileKeys.major, '作物遗传育种');
      learner.setProfileField(LearnerProfileKeys.studyStyle, '先公式推导后例题');
      learner.recordWeakness('数量遗传学方差分解', '容易漏掉显性方差项');
      learner.consolidateProfile();

      final List<Map<String, dynamic>> capturedBodies = <Map<String, dynamic>>[];
      final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      server.listen((HttpRequest req) async {
        final String raw = await utf8.decoder.bind(req).join();
        capturedBodies.add(jsonDecode(raw) as Map<String, dynamic>);
        await _writeOpenAiSse(req.response, <Map<String, dynamic>>[
          <String, dynamic>{
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'delta': const <String, dynamic>{'content': '好的，我们从方差分解公式开始。'},
                'finish_reason': 'stop',
              },
            ],
          },
        ]);
      });

      final DartChatBackend backendEnabled = DartChatBackend();
      final List<ChatEvent> evEnabled = await _collectTurnEvents(
        backendEnabled,
        <String, dynamic>{
          'channel': 'byok',
          'protocol': 'openai_completions',
          'base_url': 'http://${server.address.address}:${server.port}/v1',
          'api_key': 'sk-test-learner-ctx',
          'model': 'deepseek-chat',
          'db_path': dbPath,
          'messages': const <Map<String, dynamic>>[
            <String, dynamic>{'role': 'system', 'content': 'Base tutor prompt.'},
            <String, dynamic>{'role': 'user', 'content': '帮我复习数量遗传学'},
          ],
        },
      );
      expect(evEnabled.last.kind, ChatEventKind.done);

      final List<Map<String, dynamic>> sentEnabled =
          (capturedBodies[0]['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(sentEnabled.first['role'], 'system');
      final String sysContent = sentEnabled.first['content'] as String;
      expect(sysContent, contains('Base tutor prompt.'));
      expect(sysContent, contains('[Learner Profile]'));
      expect(sysContent, contains('major: 作物遗传育种'));
      expect(sysContent, contains('weak_topics: 数量遗传学方差分解'));
      expect(sysContent, contains('[Learner Memory]'));

      // When disabled, learner context is NOT injected.
      final DartChatBackend backendDisabled = DartChatBackend(
        enableLearnerMemoryContext: false,
      );
      final List<ChatEvent> evDisabled = await _collectTurnEvents(
        backendDisabled,
        <String, dynamic>{
          'channel': 'byok',
          'protocol': 'openai_completions',
          'base_url': 'http://${server.address.address}:${server.port}/v1',
          'api_key': 'sk-test-learner-ctx',
          'model': 'deepseek-chat',
          'db_path': dbPath,
          'messages': const <Map<String, dynamic>>[
            <String, dynamic>{'role': 'system', 'content': 'Base tutor prompt.'},
            <String, dynamic>{'role': 'user', 'content': '帮我复习数量遗传学'},
          ],
        },
      );
      expect(evDisabled.last.kind, ChatEventKind.done);

      final List<Map<String, dynamic>> sentDisabled =
          (capturedBodies[1]['messages'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(sentDisabled.first['content'], 'Base tutor prompt.');
    });
  });

  group('3-tab MemoryPage Hub', () {
    testWidgets('switches cleanly between Memory Items, Learner Profile, and KB Packs while preserving Tab 0 behavior and embedded mode', (WidgetTester tester) async {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      final Directory kbTempDir = Directory.systemTemp.createTempSync('ynau_mem_hub_kb_');
      addTearDown(() {
        if (kbTempDir.existsSync()) {
          kbTempDir.deleteSync(recursive: true);
        }
      });

      final LearnerMemoryEngine learnerEngine = LearnerMemoryEngine(
        db,
        clock: () => DateTime.utc(2026, 9, 10, 12, 0, 0),
      );
      learnerEngine.setProfileField(LearnerProfileKeys.major, '茶学');
      learnerEngine.recordWeakness('茶树病虫害识别', '小绿叶蝉与茶尺蠖症状区分');

      final KbCrypto crypto = KbCrypto();
      final KbPackEngine kbEngine = KbPackEngine(
        personalDb: db,
        secureStorage: InMemorySecureStorageClient(),
        kbDir: kbTempDir.path,
        clock: () => DateTime.utc(2026, 9, 10, 12, 0, 0),
        crypto: crypto,
      );
      addTearDown(kbEngine.dispose);

      await tester.runAsync(() async {
        final SimpleKeyPair pair =
            await crypto.generateTestKeyPair(seed: List<int>.filled(32, 21));
        final Uint8List dek =
            Uint8List.fromList(List<int>.generate(32, (int i) => (i + 3) & 0xff));
        final KbDiffPayload diff = await crypto.signDiffForTest(
          keyPair: pair,
          packId: 'ynau-tea',
          fromVersion: 0,
          latestVersion: 1,
          keyVersion: 1,
          entries: const <KbEntry>[
            KbEntry(
              entryId: 'tea-1',
              version: 1,
              category: 'course',
              title: '普洱茶渥堆发酵',
              content: '湿热与微生物协同作用形成熟茶独特风味。',
              sourceRef: 'tea-ch5',
              tags: '普洱,发酵',
              deleted: false,
              updatedAt: '2026-09-01T00:00:00Z',
            ),
          ],
        );
        await kbEngine.applySignedDiff(
          diff,
          lease: KbLease(
            packId: 'ynau-tea',
            keyVersion: 1,
            dekB64: base64Encode(dek),
            leaseExpiresAt: DateTime.utc(2026, 9, 12, 12, 0, 0),
            ttlHours: 48,
          ),
          packTitle: '云南茶学精讲包',
        );
      });

      final KbPackController kbController = KbPackController(
        engine: kbEngine,
        clock: () => DateTime.utc(2026, 9, 10, 12, 0, 0),
      );
      addTearDown(kbController.dispose);

      final _InMemoryFakeMemoryApi fakeMemoryApi = _InMemoryFakeMemoryApi();
      final MemoryService memoryService =
          MemoryService(api: fakeMemoryApi, dbPath: '/tmp/unused.db');
      await memoryService.save(
        kind: MemoryKind.note,
        title: '实验课提醒',
        content: '周五带白大褂去农学楼 302',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppThemeId.minimalBlack, Brightness.light),
          home: MemoryPage(
            service: memoryService,
            learnerEngine: learnerEngine,
            kbController: kbController,
            embedded: true,
            statusTrailing: const Icon(Icons.verified_outlined, key: Key('hub_trailing')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tab 0 (default): existing Memory list + FAB + statusTrailing + no back button.
      expect(find.byKey(const Key('hub_trailing')), findsOneWidget);
      expect(find.text('实验课提醒'), findsOneWidget);
      expect(find.text('新增'), findsOneWidget);
      expect(find.byTooltip('Back'), findsNothing);

      // Switch to Tab 1: Learner Profile Panel.
      await tester.tap(find.byKey(const Key('memory_tab_profile')));
      await tester.pumpAndSettle();

      expect(find.text(LearnerMemoryS.sectionProfileTitle), findsOneWidget);
      expect(find.text('茶学'), findsOneWidget);
      expect(find.text('新增'), findsNothing);

      // Switch to Tab 2: Commercial Encrypted KB Pack Panel.
      await tester.tap(find.byKey(const Key('memory_tab_kb')));
      await tester.pumpAndSettle();

      expect(find.text(KbPackS.sectionPacksTitle), findsOneWidget);
      expect(find.text('云南茶学精讲包'), findsOneWidget);
      expect(find.text(KbPackS.statusUnlocked), findsOneWidget);

      // Switch back to Tab 0: Memory items still intact.
      await tester.tap(find.byKey(const Key('memory_tab_items')));
      await tester.pumpAndSettle();

      expect(find.text('实验课提醒'), findsOneWidget);
      expect(find.text('新增'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
