import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/turn/context_compactor.dart';

void main() {
  group('estimateTokens', () {
    test('returns 0 for empty string and >= 1 for non-empty text', () {
      expect(estimateTokens(''), 0);
      expect(estimateTokens('', cjkAware: false), 0);
      expect(estimateTokens('a'), 1);
      expect(estimateTokens('农'), 1);
    });

    test('uses CJK density (~2 chars/token) when cjkAware is true vs ~4 chars/token when false', () {
      const String zh = '云南农业大学植物保护学院'; // 12 CJK runes
      // cjkAware: 12 * 0.5 = 6 tokens
      expect(estimateTokens(zh, cjkAware: true), 6);
      // ascii-only: ceil(12 / 4) = 3 tokens
      expect(estimateTokens(zh, cjkAware: false), 3);

      const String mixed = '遗传学 Genetics 2026！';
      // 3 CJK ('遗传学') + 1 fullwidth ('！') = 4 CJK/fullwidth -> 2.0 tokens
      // 14 other runes (' Genetics 2026') -> 3.5 tokens -> ceil(5.5) = 6
      expect(estimateTokens(mixed, cjkAware: true), 6);
      expect(estimateTokens(mixed, cjkAware: false), (mixed.length + 3) ~/ 4);
    });
  });

  group('DcpMessage wire round-trip', () {
    test('serializes and deserializes all fields cleanly', () {
      const DcpMessage original = DcpMessage(
        role: 'assistant',
        content: 'Calling local search',
        toolCallId: 'call_1',
        toolName: 'local_search',
        toolCalls: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'call_1',
            'type': 'function',
            'function': <String, dynamic>{
              'name': 'local_search',
              'arguments': '{"q":"genetics"}',
            },
          },
        ],
        isError: true,
        turnId: 'turn-42',
      );

      final Map<String, dynamic> wire = original.toWireMap();
      final DcpMessage restored = DcpMessage.fromWireMap(wire);

      expect(restored.role, 'assistant');
      expect(restored.content, 'Calling local search');
      expect(restored.toolCallId, 'call_1');
      expect(restored.toolName, 'local_search');
      expect(restored.toolCalls, hasLength(1));
      expect(restored.toolCalls.first['id'], 'call_1');
      expect(restored.isError, isTrue);
      expect(restored.turnId, 'turn-42');
    });
  });

  group('DcpContextCompactor triggers & tool pruning', () {
    test('shouldCompactByPressure respects thresholdRatio and headroomTokens', () {
      const DcpConfig cfg = DcpConfig(
        contextWindowTokens: 1000,
        thresholdRatio: 0.70,
        headroomTokens: 400, // 1000 - 400 = 600 < 700 -> limit is 600
      );
      expect(cfg.pressureLimitTokens, 600);

      final DcpContextCompactor compactor = DcpContextCompactor(config: cfg);
      final List<DcpMessage> small = <DcpMessage>[
        const DcpMessage(role: 'user', content: 'Hello world'),
      ];
      expect(compactor.shouldCompactByPressure(small), isFalse);

      final List<DcpMessage> large = <DcpMessage>[
        DcpMessage(role: 'user', content: 'A' * 2600), // ~650 tokens > 600
      ];
      expect(compactor.shouldCompactByPressure(large), isTrue);
    });

    test('shouldCompactByRound honors roundInterval and 0 disables', () {
      final DcpContextCompactor enabled = DcpContextCompactor(
        config: const DcpConfig(roundInterval: 10),
      );
      expect(enabled.shouldCompactByRound(9), isFalse);
      expect(enabled.shouldCompactByRound(10), isTrue);
      expect(enabled.shouldCompactByRound(15), isTrue);

      final DcpContextCompactor disabled = DcpContextCompactor(
        config: const DcpConfig(roundInterval: 0),
      );
      expect(disabled.shouldCompactByRound(100), isFalse);
    });

    test('pruneOversizedToolOutputs persists older tool outputs with deterministic SHA-256 ID and preserves live tail tool output', () {
      final InMemoryBlobStore store = InMemoryBlobStore();
      final DcpContextCompactor compactor = DcpContextCompactor(
        config: const DcpConfig(maxToolOutputChars: 200),
        blobStore: store,
      );

      final String olderPayload = 'RESULT-LINE-' * 80; // 960 chars > 200
      final String liveTailPayload = 'LIVE-TAIL-' * 80; // 800 chars > 200
      final String expectedBlobId = computeDcpBlobId(olderPayload);
      expect(expectedBlobId, matches(RegExp(r'^dcp_[0-9a-f]{12}$')));

      final List<DcpMessage> messages = <DcpMessage>[
        const DcpMessage(role: 'user', content: 'Search local docs'),
        const DcpMessage(
          role: 'assistant',
          content: '',
          toolCalls: <Map<String, dynamic>>[
            <String, dynamic>{'id': 'c1', 'name': 'local_search'},
          ],
        ),
        DcpMessage(
          role: 'tool',
          toolCallId: 'c1',
          toolName: 'local_search',
          content: olderPayload,
        ),
        const DcpMessage(role: 'assistant', content: 'Let me check another tool.'),
        const DcpMessage(
          role: 'assistant',
          content: '',
          toolCalls: <Map<String, dynamic>>[
            <String, dynamic>{'id': 'c2', 'name': 'kb_search'},
          ],
        ),
        DcpMessage(
          role: 'tool',
          toolCallId: 'c2',
          toolName: 'kb_search',
          content: liveTailPayload,
        ),
      ];

      final DcpCompactionResult res = compactor.pruneOversizedToolOutputs(
        messages,
        turnId: 'turn-1',
      );

      expect(res.compacted, isTrue);
      expect(res.triggerReason, 'tool_prune');
      expect(res.prunedMessageCount, 1);
      expect(res.storedBlobIds, <String>[expectedBlobId]);
      expect(res.savedTokens, greaterThan(0));
      expect(res.messages[2].content, contains('memory://$expectedBlobId'));
      expect(res.messages[2].content.length, lessThan(olderPayload.length));
      // Live trailing tool output is untouched so the model can read it first.
      expect(res.messages[5].content, liveTailPayload);
      expect(store.get(expectedBlobId), olderPayload);

      // Re-running on already pruned messages is a no-op.
      final DcpCompactionResult secondPass =
          compactor.pruneOversizedToolOutputs(res.messages);
      expect(secondPass.compacted, isFalse);
      expect(secondPass.triggerReason, 'none');
    });
  });

  group('DcpContextCompactor deterministic compaction', () {
    test('preserves leading system prompts, never splits tool_call/tool_result pairs, and is 100% deterministic', () {
      final List<DcpMessage> history = <DcpMessage>[
        const DcpMessage(role: 'system', content: 'You are Yunong AI tutor.'),
        const DcpMessage(role: 'system', content: 'Always cite sources.'),
        const DcpMessage(
          role: 'user',
          content: '请帮我整理 app/lib/src/core/kb/kb_engine.dart 和 DOI 10.1038/s41586-024-00001-x 的要点，涉及课程 AGRI-201 与知识包 ynau-agri。',
        ),
        const DcpMessage(
          role: 'assistant',
          content: 'Fetching notes from https://example.edu/ynau/guide',
          toolCalls: <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'call_a',
              'function': <String, dynamic>{
                'name': 'kb_search',
                'arguments': '{"q":"AGRI-201"}',
              },
            },
          ],
        ),
        DcpMessage(
          role: 'tool',
          toolCallId: 'call_a',
          toolName: 'kb_search',
          content: 'Long KB result payload ' * 60,
        ),
        const DcpMessage(
          role: 'assistant',
          content: 'Retry search after timeout',
          toolCalls: <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'call_b',
              'function': <String, dynamic>{
                'name': 'kb_search',
                'arguments': '{"q":"AGRI-201"}',
              },
            },
          ],
        ),
        const DcpMessage(
          role: 'tool',
          toolCallId: 'call_b',
          toolName: 'kb_search',
          content: 'KbException: LEASE_EXPIRED',
          isError: true,
        ),
        const DcpMessage(
          role: 'tool',
          toolCallId: 'call_b_dup',
          toolName: 'kb_search',
          content: 'KbException: LEASE_EXPIRED',
          isError: true,
        ),
        const DcpMessage(
          role: 'assistant',
          content: 'TODO: verify citation format\n待办：补充水稻遗传学实验数据',
        ),
        // Tool pair that straddles the keepTailMessages=3 boundary:
        const DcpMessage(
          role: 'assistant',
          content: 'Running final verification',
          toolCalls: <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'call_tail_1',
              'function': <String, dynamic>{
                'name': 'local_search',
                'arguments': '{"q":"rice"}',
              },
            },
            <String, dynamic>{
              'id': 'call_tail_2',
              'function': <String, dynamic>{
                'name': 'timetable_query',
                'arguments': '{"day":1}',
              },
            },
          ],
        ),
        const DcpMessage(
          role: 'tool',
          toolCallId: 'call_tail_1',
          toolName: 'local_search',
          content: 'Found 3 local notes.',
        ),
        const DcpMessage(
          role: 'tool',
          toolCallId: 'call_tail_2',
          toolName: 'timetable_query',
          content: 'Monday 08:00 Genetics.',
        ),
        const DcpMessage(
          role: 'user',
          content: 'Great, now summarize.',
        ),
      ];

      final InMemoryBlobStore store1 = InMemoryBlobStore();
      final InMemoryBlobStore store2 = InMemoryBlobStore();
      const DcpConfig cfg = DcpConfig(
        keepTailMessages: 3,
        maxToolOutputChars: 200,
        maxSummaryTokens: 1024,
      );

      final DcpCompactionResult r1 = DcpContextCompactor(
        config: cfg,
        blobStore: store1,
      ).compact(history, force: true, turnId: 't-100', triggerReason: 'manual');

      final DcpCompactionResult r2 = DcpContextCompactor(
        config: cfg,
        blobStore: store2,
      ).compact(history, force: true, turnId: 't-100', triggerReason: 'manual');

      // 100% deterministic output (0 LLM calls).
      expect(r1.compacted, isTrue);
      expect(r1.triggerReason, 'manual');
      expect(r1.checkpointMarkdown, r2.checkpointMarkdown);
      expect(r1.storedBlobIds, r2.storedBlobIds);
      expect(r1.messages.length, r2.messages.length);
      expect(r1.tokensBefore, r2.tokensBefore);
      expect(r1.tokensAfter, r2.tokensAfter);

      // Leading system messages preserved untouched.
      expect(r1.messages[0].role, 'system');
      expect(r1.messages[0].content, 'You are Yunong AI tutor.');
      expect(r1.messages[1].role, 'system');
      expect(r1.messages[1].content, 'Always cite sources.');
      // Checkpoint message placed right after leading system messages.
      expect(r1.messages[2].isCheckpoint, isTrue);

      // Tail starts at assistant(call_tail_1, call_tail_2) — NEVER at a tool message.
      final List<DcpMessage> keptTail = r1.messages.sublist(3);
      expect(keptTail.first.role, 'assistant');
      expect(keptTail.first.toolCalls, hasLength(2));
      expect(keptTail[1].role, 'tool');
      expect(keptTail[1].toolCallId, 'call_tail_1');
      expect(keptTail[2].role, 'tool');
      expect(keptTail[2].toolCallId, 'call_tail_2');
      expect(keptTail[3].role, 'user');
      expect(keptTail[3].content, 'Great, now summarize.');

      // Verify all 7 structured checkpoint sections.
      final String md = r1.checkpointMarkdown;
      expect(md, contains('## Primary Request and Intent'));
      expect(md, contains('请帮我整理'));
      expect(md, contains('## Key References & Identifiers'));
      expect(md, contains('app/lib/src/core/kb/kb_engine.dart'));
      expect(md, contains('10.1038/s41586-024-00001-x'));
      expect(md, contains('https://example.edu/ynau/guide'));
      expect(md, contains('ynau-agri'));
      expect(md, contains('AGRI-201'));
      expect(md, contains('## Tool Activity'));
      expect(md, contains('x2 (1 duplicate collapsed)'));
      expect(md, contains('## Errors and Fixes'));
      expect(md, contains('[collapsed x2]'));
      expect(md, contains('## Pending Items'));
      expect(md, contains('TODO: verify citation format'));
      expect(md, contains('待办：补充水稻遗传学实验数据'));
      expect(md, contains('## Restorable Blobs'));
      expect(md, contains('memory://dcp_'));
      expect(md, contains('## Critical Context'));
      expect(md, contains('0 LLM calls'));
      expect(r1.storedBlobIds.length, greaterThanOrEqualTo(2));
    });

    test('strictly enforces maxSummaryTokens budget even on small caps', () {
      final List<DcpMessage> messages = <DcpMessage>[
        for (int i = 0; i < 16; i++)
          DcpMessage(
            role: i.isEven ? 'user' : 'assistant',
            content:
                '第 $i 轮讨论：关于农业生态学与土壤微生物群落结构分析 https://example.edu/paper/$i TODO: check section $i',
          ),
      ];

      const DcpConfig tightCfg = DcpConfig(
        keepTailMessages: 2,
        maxSummaryTokens: 90,
        cjkAware: true,
      );
      final DcpCompactionResult res = DcpContextCompactor(config: tightCfg)
          .compact(messages, force: true, triggerReason: 'pressure');

      expect(res.compacted, isTrue);
      expect(
        estimateTokens(res.checkpointMarkdown, cjkAware: true),
        lessThanOrEqualTo(tightCfg.maxSummaryTokens),
      );
    });

    test('re-compaction rolls previous checkpoint forward without stacking duplicate checkpoints', () {
      final InMemoryBlobStore store = InMemoryBlobStore();
      final DcpContextCompactor compactor = DcpContextCompactor(
        config: const DcpConfig(keepTailMessages: 2),
        blobStore: store,
      );

      final List<DcpMessage> round1 = <DcpMessage>[
        const DcpMessage(role: 'system', content: 'Base system instruction'),
        for (int i = 1; i <= 6; i++)
          DcpMessage(
            role: i.isOdd ? 'user' : 'assistant',
            content: 'Message $i about ynau-core',
          ),
      ];
      final DcpCompactionResult c1 =
          compactor.compact(round1, force: true, triggerReason: 'round');
      expect(c1.compacted, isTrue);

      final List<DcpMessage> round2 = <DcpMessage>[
        ...c1.messages,
        const DcpMessage(role: 'user', content: 'Follow-up 1'),
        const DcpMessage(role: 'assistant', content: 'Answer 1'),
        const DcpMessage(role: 'user', content: 'Follow-up 2'),
        const DcpMessage(role: 'assistant', content: 'Answer 2'),
      ];
      final DcpCompactionResult c2 =
          compactor.compact(round2, force: true, triggerReason: 'round');
      expect(c2.compacted, isTrue);

      final int checkpointCount =
          c2.messages.where((DcpMessage m) => m.isCheckpoint).length;
      expect(checkpointCount, 1);
      expect(c2.messages.first.content, 'Base system instruction');
    });
  });

  group('PersonalDbBlobStore & MemoryRestoreHandler', () {
    test('persists blobs in PersonalDatabase and restores paginated chunks via memory:// or bare id', () {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);

      final PersonalDbBlobStore store = PersonalDbBlobStore(db);
      final DcpContextCompactor compactor = DcpContextCompactor(
        config: const DcpConfig(maxToolOutputChars: 100),
        blobStore: store,
      );

      final String hugeOutput = List<String>.generate(
        50,
        (int i) => 'Line-${i.toString().padLeft(2, '0')}: 作物遗传育种实验记录;',
      ).join('\n');

      final DcpCompactionResult pruned = compactor.pruneOversizedToolOutputs(
        <DcpMessage>[
          const DcpMessage(role: 'user', content: 'Read lab log'),
          DcpMessage(
            role: 'tool',
            toolName: 'read_note',
            content: hugeOutput,
          ),
          const DcpMessage(role: 'assistant', content: 'Done reading.'),
        ],
        turnId: 'turn-db-1',
      );

      expect(pruned.compacted, isTrue);
      final String blobId = pruned.storedBlobIds.single;
      expect(store.listIds(turnId: 'turn-db-1'), contains(blobId));

      final MemoryRestoreHandler handler = MemoryRestoreHandler(store);

      // Restore using memory://<blob_id> in pages of 300 chars.
      final StringBuffer reassembled = StringBuffer();
      int offset = 0;
      int pages = 0;
      while (true) {
        final MemoryRestoreResult page = handler.restore(
          pages.isEven ? 'memory://$blobId' : blobId,
          offset: offset,
          maxChars: 300,
        );
        expect(page.found, isTrue);
        expect(page.blobId, blobId);
        expect(page.totalChars, hugeOutput.length);
        reassembled.write(page.content);
        pages += 1;
        if (!page.truncated) {
          expect(page.nextOffset, isNull);
          break;
        }
        expect(page.nextOffset, isNotNull);
        offset = page.nextOffset!;
      }

      expect(pages, greaterThan(1));
      expect(reassembled.toString(), hugeOutput);

      // Missing blob returns found == false cleanly.
      final MemoryRestoreResult missing =
          handler.restore('memory://dcp_000000000000');
      expect(missing.found, isFalse);
      expect(missing.content, isEmpty);
      expect(missing.totalChars, 0);
      expect(missing.truncated, isFalse);

      // Delete removes blob from DB.
      expect(store.delete(blobId), isTrue);
      expect(handler.restore(blobId).found, isFalse);
    });
  });
}
