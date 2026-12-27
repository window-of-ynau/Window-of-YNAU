// Stage B2 UI P0/P1 回归测试：
// 1. 共享持久化 ProviderStore + provider_<id> Key 贯通 ChatPage 请求（含持久化重载与 legacy 回退）；
// 2. ChatPage 工具调用后的流式回复（tool_call → tool_result → delta → done）在组件树中同时可见；
// 3. ChatPage 在流式输出中点击清空对话不会因迟到帧抛 StateError，且正确调用 cancel；
// 4. GlassPanel 在有效 blurSigma <= 0 时跳过 BackdropFilter（避免多余 GPU saveLayer）。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/chat/chat_page.dart';
import 'package:yunong/src/chat/tool_call_card.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/provider_store.dart';
import 'package:yunong/src/core/secret_service.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';
import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/theme/glass_panel.dart';
import 'package:yunong/src/theme/glass_performance.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/theme/themes.dart';

class _CapturingChatBackend implements ChatBackend {
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  final List<int> cancelledHandles = <int>[];
  bool Function(String chunkJson)? lastCallback;
  int _nextHandle = 1;
  bool autoEmitToolAndReply = false;

  @override
  int start(String requestJson, bool Function(String chunkJson) onChunk) {
    final int handle = _nextHandle++;
    requests.add(jsonDecode(requestJson) as Map<String, dynamic>);
    lastCallback = onChunk;

    if (autoEmitToolAndReply) {
      onChunk(jsonEncode(<String, dynamic>{
        'type': 'meta',
        'request_id': 'req_tool',
        'model': 'deepseek-flash',
        'channel': 'byok',
        'tools_enabled': true,
        'tools': <String>['timetable_query'],
      }));
      onChunk(jsonEncode(<String, dynamic>{
        'type': 'tool_call',
        'call_id': 'call_tt_1',
        'index': 0,
        'name': 'timetable_query',
        'args': <String, dynamic>{'weekday': 3},
      }));
      onChunk(jsonEncode(<String, dynamic>{
        'type': 'tool_result',
        'call_id': 'call_tt_1',
        'ok': true,
        'summary': '找到 1 门课',
      }));
      onChunk(jsonEncode(<String, dynamic>{
        'type': 'delta',
        'text': '周三上午有高等数学',
      }));
      onChunk(jsonEncode(<String, dynamic>{
        'type': 'done',
        'finish': 'stop',
      }));
    }
    return handle;
  }

  @override
  void cancel(int handle) {
    cancelledHandles.add(handle);
  }
}

void main() {
  group('P0-1：共享持久化 ProviderStore + provider_<id> Key 贯通 ChatPage', () {
    testWidgets(
      '更新活跃供应商与 provider_<id> Key 后立即流入 ChatPage 请求，且可持久化重载',
      (WidgetTester tester) async {
        final MemorySettingsStore sharedSettings = MemorySettingsStore();
        final SecretService secrets = SecretService(
          backend: MemorySecretBackend(),
          dbPath: '/tmp/v2-ui-p0.db',
        );
        final ProviderStore providers = ProviderStore(
          store: sharedSettings,
          secrets: secrets,
        );
        final _CapturingChatBackend backend = _CapturingChatBackend();

        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: ChatPage(
              service: ChatService(backend: backend),
              secretService: secrets,
              providerStore: providers,
              dbPath: '/tmp/v2-ui-p0.db',
            ),
          ),
        ));
        await tester.pumpAndSettle();

        // 模拟设置页添加自定义 Anthropic 兼容供应商并把 Key 存到 `provider_<id>`（完全不碰 byok_api_key）
        const ProviderConfig customProvider = ProviderConfig(
          id: 'custom_ant',
          name: 'DeepSeek Anthropic',
          baseUrl: 'https://api.deepseek.com/anthropic',
          models: <String>['deepseek-v4-pro'],
        );
        await secrets.save(customProvider.secretKeyName, 'sk-ant-provider-key-9999');
        await providers.add(customProvider);
        await tester.pumpAndSettle();

        // 在 ChatPage 发送一条消息，验证 baseUrl / secret_key / model / protocol 全链路贯通
        await tester.enterText(find.byKey(const Key('composer-input')), '测试供应商贯通');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pump(const Duration(milliseconds: 300));

        expect(backend.requests, hasLength(1));
        final Map<String, dynamic> sent = backend.requests.single;
        expect(sent['base_url'], 'https://api.deepseek.com/anthropic');
        expect(sent['secret_key'], 'provider_custom_ant');
        expect(sent['model'], 'deepseek-v4-pro');
        expect(sent['protocol'], ChatProtocol.anthropic.wire);

        // 验证持久化：新建 ProviderStore 实例挂载同一 SettingsStore，load() 后状态一致
        final ProviderStore reloaded = ProviderStore(
          store: sharedSettings,
          secrets: secrets,
        );
        await reloaded.load();
        expect(reloaded.activeId, 'custom_ant');
        expect(reloaded.activeOrNull?.baseUrl, 'https://api.deepseek.com/anthropic');
        expect(reloaded.activeModels, <String>['deepseek-v4-pro']);
        reloaded.dispose();
        providers.dispose();
      },
    );

    testWidgets(
      '当 provider_<id> 未设 Key 时优雅回退到 legacy byok_api_key',
      (WidgetTester tester) async {
        final SecretService secrets = SecretService(
          backend: MemorySecretBackend(),
          dbPath: '/tmp/v2-ui-legacy.db',
        );
        await secrets.save(SecretService.byokKeyName, 'sk-legacy-fallback-1234');
        final ProviderStore providers = ProviderStore(
          store: MemorySettingsStore(),
          secrets: secrets,
        );
        await providers.add(const ProviderConfig(
          id: 'preset-deepseek',
          name: 'DeepSeek',
          baseUrl: 'https://api.deepseek.com',
          models: <String>['deepseek-flash'],
        ));
        final _CapturingChatBackend backend = _CapturingChatBackend();

        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: ChatPage(
              service: ChatService(backend: backend),
              secretService: secrets,
              providerStore: providers,
              dbPath: '/tmp/v2-ui-legacy.db',
            ),
          ),
        ));
        await tester.pumpAndSettle();

        await tester.enterText(find.byKey(const Key('composer-input')), '验证 legacy 回退');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pump(const Duration(milliseconds: 300));

        expect(backend.requests, hasLength(1));
        expect(backend.requests.single['secret_key'], SecretService.byokKeyName);
        expect(backend.requests.single['base_url'], 'https://api.deepseek.com');
        providers.dispose();
      },
    );
  });

  group('P0-2：工具调用后的流式助手回复必须可见', () {
    testWidgets(
      'tool_call → tool_result → delta("周三上午有高等数学") → done 同时渲染卡片与回复文本',
      (WidgetTester tester) async {
        final SecretService secrets = SecretService(
          backend: MemorySecretBackend(),
          dbPath: '/tmp/v2-ui-tool.db',
        );
        await secrets.save(SecretService.byokKeyName, 'sk-tool-visible-1234');
        final _CapturingChatBackend backend = _CapturingChatBackend()
          ..autoEmitToolAndReply = true;

        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: ChatPage(
              service: ChatService(backend: backend),
              secretService: secrets,
              dbPath: '/tmp/v2-ui-tool.db',
            ),
          ),
        ));
        await tester.pumpAndSettle();

        await tester.enterText(find.byKey(const Key('composer-input')), '周三上午有什么课');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pumpAndSettle();

        expect(find.byType(ToolCallCard), findsOneWidget);
        expect(find.textContaining('找到 1 门课'), findsOneWidget);
        expect(find.text('周三上午有高等数学'), findsOneWidget);
      },
    );
  });

  group('P0-3：流式输出中清空对话不崩溃且取消活跃流', () {
    testWidgets(
      'mid-stream 清空对话先 cancel 流，迟到 chunk 不抛 StateError 且列表保持空态',
      (WidgetTester tester) async {
        final SecretService secrets = SecretService(
          backend: MemorySecretBackend(),
          dbPath: '/tmp/v2-ui-clear.db',
        );
        await secrets.save(SecretService.byokKeyName, 'sk-clear-stream-1234');
        final _CapturingChatBackend backend = _CapturingChatBackend();

        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: ChatPage(
              service: ChatService(backend: backend),
              secretService: secrets,
              dbPath: '/tmp/v2-ui-clear.db',
            ),
          ),
        ));
        await tester.pumpAndSettle();

        // 发起流式对话，并先输出一个 delta，流保持活跃（未发送 done）
        await tester.enterText(find.byKey(const Key('composer-input')), '开始流式生成');
        await tester.tap(find.byKey(const Key('send-button')));
        await tester.pump();
        backend.lastCallback?.call(jsonEncode(<String, dynamic>{
          'type': 'delta',
          'text': '生成到一半…',
        }));
        await tester.pump();
        expect(find.text('生成到一半…'), findsOneWidget);

        // 通过顶栏更多菜单点击「清空当前对话」并确认（流式进行中顶栏状态点持续脉动，分两帧推进菜单动画）
        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text(ChatS.menuClear));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('清空'));
        await tester.pumpAndSettle();

        // 活跃流已被取消
        expect(backend.cancelledHandles, isNotEmpty);

        // 模拟迟到 chunk 在清空后才抵达：绝不能抛 StateError
        backend.lastCallback?.call(jsonEncode(<String, dynamic>{
          'type': 'delta',
          'text': '迟到的文本',
        }));
        backend.lastCallback?.call(jsonEncode(<String, dynamic>{
          'type': 'done',
          'finish': 'stop',
        }));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('生成到一半…'), findsNothing);
        expect(find.text('迟到的文本'), findsNothing);
      },
    );
  });

  group('P1：GlassPanel blurSigma <= 0 跳过 BackdropFilter', () {
    testWidgets(
      '深蓝玻璃主题下 blurSigma == 0 不构造 BackdropFilter',
      (WidgetTester tester) async {
        final GlassGovernor governor = GlassGovernor();
        addTearDown(governor.dispose);

        await tester.pumpWidget(
          GlassScope(
            governor: governor,
            child: MaterialApp(
              theme: buildTheme(AppThemeId.deepGlass, Brightness.dark),
              home: const Scaffold(
                body: GlassPanel(
                  role: GlassRole.appBar,
                  blurSigma: 0,
                  child: Text('无模糊玻璃面板'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('无模糊玻璃面板'), findsOneWidget);
        expect(find.byType(BackdropFilter), findsNothing);
      },
    );
  });
}
