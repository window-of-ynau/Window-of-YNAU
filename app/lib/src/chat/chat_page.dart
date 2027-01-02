// 会话页（中性样式；视觉留待 designer 选型后换皮）。
//
// 结构刻意保持"可换皮"：只依赖 `Theme.of(context)` 的语义色，不写死配色/圆角；
// 消息列表与输入区拆成独立 widget，后续整体换主题不需要改逻辑。

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/glass_panel.dart';
import '../theme/yunong_tokens.dart';
import '../ui/account_auth_dialog.dart';
import '../ui/markdown_view.dart';
import '../ui/motion.dart';
import '../ui/workbench_chrome.dart';

import '../core/app_paths.dart';
import '../core/auth_service.dart';
import '../core/chat_service.dart';
import '../core/chat_session_store.dart';
import '../core/db/personal_database.dart';
import '../core/kb/kb_engine.dart';
import '../core/local_search_service.dart';
import '../core/memory_service.dart';
import '../core/model/protocol_adapter.dart';
import '../core/search_service.dart';
import '../core/secret_service.dart';
import '../core/provider_store.dart';
import '../memory/memory_page.dart';
import '../core/build_info.dart';
import 'chat_settings_section.dart';
import 'model_selector.dart';
import 'tool_call_card.dart';

// `ChatSettings` 已随设置面板搬到 `chat_settings_section.dart`；这里 re-export，
// 保持既有调用方/测试的 `import chat_page.dart` 不变（纯搬迁，行为不变）。
export 'chat_settings_section.dart' show ChatSettings;
export '../core/provider_store.dart' show isOpenAiOnlyUpstream;
import 'chat_top_bar.dart';
import '../l10n/strings.dart';

/// 会话设置（MVP：密钥只在内存里，进程退出即失效）。
///
/// 下一步（t34 之后）：接 Rust keystore 的 `yunong_set/get_secret`，
/// 让 Key 落到系统安全存储、永不回显。本轮的 UI 已经按"不回显"设计。
/// 一条气泡。
class ChatBubble {
  ChatBubble({
    required this.fromUser,
    required String text,
    this.animateEntrance = true,
  })  : textNotifier = ValueNotifier<String>(text),
        isTool = false,
        toolName = null,
        toolArgs = null,
        toolStatus = ToolCallStatus.ok,
        toolSummary = null,
        toolError = null,
        toolCallId = null;

  /// 工具调用气泡（t102）：不显示为聊天气泡，而显示为卡片。
  ChatBubble.tool({
    required String this.toolName,
    this.toolArgs,
    this.toolCallId,
    this.toolStatus = ToolCallStatus.running,
    this.toolSummary,
    this.toolError,
    this.animateEntrance = true,
  })  : fromUser = false,
        textNotifier = ValueNotifier<String>(''),
        isTool = true;

  final bool fromUser;
  final bool animateEntrance;
  final ValueNotifier<String> textNotifier;
  String get text => textNotifier.value;
  set text(String v) => textNotifier.value = v;
  final bool isTool;
  final String? toolName;
  final String? toolArgs;
  final String? toolCallId;
  ToolCallStatus toolStatus;
  String? toolSummary;
  String? toolError;

  void dispose() => textNotifier.dispose();
}

/// 会话页。
class ChatPage extends StatefulWidget {
  const ChatPage({
    super.key,
    this.service,
    this.settings,
    this.chatSettings,
    this.secretService,
    this.searchService,
    this.localSearchService,
    this.memoryService,
    this.keyValidator,
    this.authService,
    this.dbPath = '',
    this.providerStore,
    this.sessionStore,
    this.newChatSignal,
    this.statusLeading,
    this.statusTrailing,
    this.externalPromptNotifier,
    this.onExternalPromptConsumed,
    this.kbEngineProvider,
  });

  final ChatService? service;
  final ChatSettings? settings;

  /// 共享状态源（与设置页同一个实例）：设置页改完这里立即生效
  final ChatSettingsController? chatSettings;
  final SecretService? secretService;
  final SearchService? searchService;
  final LocalSearchService? localSearchService;
  final MemoryService? memoryService;

  /// 保存前的 Key 轻校验（默认真的请求上游 `/models`；测试可注入）。
  /// 返回 null = 可用；否则返回可读错误文案。
  final Future<String?> Function(String apiKey)? keyValidator;

  final AuthService? authService;
  final String dbPath;

  /// t172：测试可注入（默认自己建一个）。
  final ProviderStore? providerStore;

  /// 多会话持久化仓库（默认按 dbPath 懒打开，测试可直接注入）。
  final ChatSessionStore? sessionStore;

  /// 外部触发新建对话信号（值递增时清空当前会话并开启新草稿）。
  final ValueListenable<int>? newChatSignal;

  /// t25 F4/F6：手机档并入 ChatTopBar 的汉堡/设置按钮（由 HomeShell 注入）。
  final Widget? statusLeading;
  final Widget? statusTrailing;

  /// Optional external prompt handoff from learning workbenches (Reading/Tutor).
  final ValueListenable<String?>? externalPromptNotifier;
  final VoidCallback? onExternalPromptConsumed;
  final KbPackEngine? Function()? kbEngineProvider;

  @override
  State<ChatPage> createState() => ChatPageState();
}

/// 公开（而非 `_`）只为 `@visibleForTesting` 的 getter 能被测试读取。
class ChatPageState extends State<ChatPage> {
  late final SecretService _secrets =
      widget.secretService ?? SecretService(dbPath: widget.dbPath);
  late final ChatService _service = widget.service ??
      ChatService(
        secrets: _secrets,
        defaultDbPath: widget.dbPath,
        kbEngineProvider: widget.kbEngineProvider,
      );
  late final ChatSettings _settings =
      widget.settings ?? widget.chatSettings?.settings ?? ChatSettings();
  SecretStatus _keyStatus = const SecretStatus(set: false, masked: '');
  String _resolvedSecretKeyName = SecretService.byokKeyName;
  /// 最近一次「取 Key 状态」失败的原因（诊断可观测；为空 = 没失败过）。
  String? _keyStatusError;

  /// 测试用：当前 Key 状态文案（`未设置` / 打码串）。
  ///
  /// 不走 Tooltip 断言——前三次失败都是读错了 Tooltip（另一个控件或 offstage 文案）。
  @visibleForTesting
  String get keyStatusLabel => _keyStatus.display;

  /// 测试用：最近一次取 Key 状态失败的原因（正常时应为空）。
  @visibleForTesting
  String? get keyStatusError => _keyStatusError;

  /// 测试用：通道就绪判定（含协议不支持的提前拦截）。
  @visibleForTesting
  ({bool ready, String reason, String code}) get channelStateForTest => _channelState;
  late final AuthService _auth = widget.authService ?? AuthService();
  late final SearchService _search =
      widget.searchService ?? SearchService(dbPath: widget.dbPath);
  SearchStatus _searchStatus = const SearchStatus.unknown();
  late final LocalSearchService _localSearch =
      widget.localSearchService ?? LocalSearchService(dbPath: widget.dbPath);
  late final MemoryService _memory =
      widget.memoryService ?? MemoryService(dbPath: widget.dbPath);
  bool _localPanelOpen = false;

  /// t122：对话内模型（与 `ModelSelector` 同源，请求就用它，避免“显示 A 发 B”）。
  /// t125：默认模型取自文档（`deepseek-flash`），旧名在初始化时静默迁移。
  String _model = DeepSeekPreset.defaultModel;
  String? _modelMigrationNote;

  /// t123：推理等级（模型选择器弹层里选）。
  String _effort = 'auto';

  /// t123：供应商列表（与设置页共用同一份存储；对话里可直接切换）。
  late final ProviderStore _providers = widget.providerStore ?? ProviderStore();
  /// t146：预设 + 自定义**按名字去重、预设优先**。
  /// 旧实现是直接拼接 → 同名模型出现两次、两处都打勾（`option.value == current` 命中两条）。
  /// 【t168】模型候选 = 当前 provider 自己的模型（预设已各自带 modelId）。
  ///
  /// 以前是「DeepSeek 预设 + 当前 provider 的模型」拼一起，于是同一个模型出现两次；
  /// 现在只取当前 provider 的列表，并且 `mergeModelNames` 仍然按名字去重兜底。
  List<String> get _models {
    final List<String> own = _providers.activeModels;
    if (own.isEmpty) {
      return const <String>[];
    }
    return DeepSeekPreset.mergeModelNames(presets: own, custom: const <String>[]);
  }

  /// t122：强制工具调用（诊断弹窗可切）。开启后请求带 `tool_choice=required`。
  bool _toolChoiceRequired = false;

  /// t122：meta 帧回报的工具状态（诊断里显示，区分“没挂工具”与“模型不调用”）。
  bool? _toolsEnabled;
  List<String>? _tools;
  bool _localBusy = false;
  String? _localError;
  List<LocalSearchHit> _localHits = const <LocalSearchHit>[];
  final TextEditingController _localQuery = TextEditingController();
  final TextEditingController _input = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ValueNotifier<bool> _inputFocused = ValueNotifier<bool>(false);
  final ScrollController _scroll = ScrollController();
  final ValueNotifier<bool> _showScrollToBottom = ValueNotifier<bool>(false);

  final List<ChatBubble> _bubbles = <ChatBubble>[];
  ChatSessionStore? _sessionStore;
  bool _ownsSessionStore = false;
  bool _persistedCurrentReply = false;
  final StringBuffer _pendingDelta = StringBuffer();
  Timer? _deltaFlushTimer;
  ChatStream? _stream;
  StreamSubscription<ChatEvent>? _streamSub;
  Timer? _watchdogTimer;
  int _streamGen = 0;
  bool _streaming = false;
  String? _error;
  /// 首字慢的非致命提示（不取消流）
  String? _slowHint;

  /// 最近一轮对话的诊断（3 秒无事件时显示横幅 + 可复制）。
  ChatDiagnostics? _diagnostics;
  int? _promptTokens;
  int? _completionTokens;
  String _channel = 'byok';

  @override
  void initState() {
    super.initState();
    _channel = _settings.channel;
    _sessionStore = _resolveSessionStore();
    _syncModelWithActiveProvider(notify: false);
    // 共享设置源变化（例如在设置页保存了 Key）→ 立即刷新本页状态
    widget.chatSettings?.addListener(_onSharedSettingsChanged);
    _providers.addListener(_onProviderStoreChanged);
    _auth.addListener(_onAuthChanged);
    widget.newChatSignal?.addListener(_onNewChatSignal);
    widget.externalPromptNotifier?.addListener(_onExternalPromptChanged);
    _inputFocus.addListener(_onInputFocusChanged);
    _scroll.addListener(_onScrollChanged);
    _consumeExternalPromptIfPresent(notify: false);
    unawaited(_refreshKeyStatus());
    // t123：供应商列表（与设置页同一份存储）；未加载过时触发一次加载
    if (widget.providerStore == null) {
      unawaited(_providers.load());
    }
    _migrateLegacyModel();
    unawaited(_refreshSearchStatus());
  }

  ChatSessionStore? _resolveSessionStore() {
    if (widget.sessionStore != null) {
      return widget.sessionStore;
    }
    final String path = widget.dbPath.trim();
    if (path.isEmpty) {
      return null;
    }
    try {
      final PersonalDatabase db = PersonalDatabasePool.open(path);
      _ownsSessionStore = true;
      return ChatSessionStore(database: db);
    } on Object {
      return null;
    }
  }

  @override
  void didUpdateWidget(covariant ChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.externalPromptNotifier != widget.externalPromptNotifier) {
      oldWidget.externalPromptNotifier?.removeListener(_onExternalPromptChanged);
      widget.externalPromptNotifier?.addListener(_onExternalPromptChanged);
      _consumeExternalPromptIfPresent(notify: false);
    }
    if (oldWidget.newChatSignal != widget.newChatSignal) {
      oldWidget.newChatSignal?.removeListener(_onNewChatSignal);
      widget.newChatSignal?.addListener(_onNewChatSignal);
    }
    if (oldWidget.sessionStore != widget.sessionStore) {
      if (_ownsSessionStore) {
        _sessionStore?.dispose();
        _ownsSessionStore = false;
      }
      _sessionStore = _resolveSessionStore();
    }
  }

  void _onAuthChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _onNewChatSignal() {
    _startNewConversation();
  }

  void _onInputFocusChanged() {
    if (_inputFocused.value != _inputFocus.hasFocus) {
      _inputFocused.value = _inputFocus.hasFocus;
    }
  }

  void _onScrollChanged() {
    if (!_scroll.hasClients) {
      return;
    }
    final ScrollPosition pos = _scroll.position;
    final bool away = (pos.maxScrollExtent - pos.pixels) > 120;
    if (_showScrollToBottom.value != away) {
      _showScrollToBottom.value = away;
    }
  }

  bool get _isNearBottom {
    if (!_scroll.hasClients) {
      return true;
    }
    final ScrollPosition pos = _scroll.position;
    return (pos.maxScrollExtent - pos.pixels) <= 120;
  }

  void _autoScrollIfNearBottom() {
    if (!_isNearBottom) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) {
        return;
      }
      if (_isNearBottom) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  void _disposeBubbles() {
    for (final ChatBubble bubble in _bubbles) {
      bubble.dispose();
    }
    _bubbles.clear();
  }

  void _flushPendingDelta() {
    _deltaFlushTimer?.cancel();
    _deltaFlushTimer = null;
    if (_pendingDelta.isEmpty) {
      return;
    }
    final String chunk = _pendingDelta.toString();
    _pendingDelta.clear();
    if (!mounted) {
      return;
    }
    if (_bubbles.isEmpty || _bubbles.last.fromUser || _bubbles.last.isTool) {
      setState(() {
        _bubbles.add(ChatBubble(fromUser: false, text: chunk));
      });
    } else {
      // 只通知尾条气泡的 ValueListenableBuilder，零整页 setState 重建。
      _bubbles.last.text += chunk;
    }
    _autoScrollIfNearBottom();
  }

  void _onExternalPromptChanged() {
    _consumeExternalPromptIfPresent(notify: true);
  }

  void _consumeExternalPromptIfPresent({required bool notify}) {
    final String? prompt = widget.externalPromptNotifier?.value;
    if (prompt == null || prompt.trim().isEmpty) {
      return;
    }
    final String text = prompt.trim();
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    widget.onExternalPromptConsumed?.call();
  }

  @override
  void dispose() {
    _cancelActiveStream(flushPending: false);
    _disposeBubbles();
    widget.chatSettings?.removeListener(_onSharedSettingsChanged);
    _providers.removeListener(_onProviderStoreChanged);
    _auth.removeListener(_onAuthChanged);
    widget.newChatSignal?.removeListener(_onNewChatSignal);
    widget.externalPromptNotifier?.removeListener(_onExternalPromptChanged);
    _inputFocus.removeListener(_onInputFocusChanged);
    _scroll.removeListener(_onScrollChanged);
    if (widget.providerStore == null) {
      _providers.dispose();
    }
    if (widget.authService == null) {
      _auth.dispose();
    }
    if (_ownsSessionStore) {
      _sessionStore?.dispose();
    }
    _localQuery.dispose();
    _input.dispose();
    _inputFocus.dispose();
    _inputFocused.dispose();
    _scroll.dispose();
    _showScrollToBottom.dispose();
    super.dispose();
  }

  void _cancelActiveStream({bool flushPending = false}) {
    if (flushPending) {
      _flushPendingDelta();
    } else {
      _deltaFlushTimer?.cancel();
      _deltaFlushTimer = null;
      _pendingDelta.clear();
    }
    _streamGen += 1;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    final StreamSubscription<ChatEvent>? sub = _streamSub;
    _streamSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
    final ChatStream? active = _stream;
    _stream = null;
    active?.cancel();
  }

  void _syncModelWithActiveProvider({bool notify = true}) {
    final List<String> ownModels = _providers.activeModels;
    if (ownModels.isEmpty || ownModels.contains(_model)) {
      return;
    }
    if (notify && mounted) {
      setState(() => _model = ownModels.first);
    } else {
      _model = ownModels.first;
    }
  }

  void _onProviderStoreChanged() {
    _syncModelWithActiveProvider(notify: false);
    unawaited(_refreshKeyStatus());
    if (mounted) {
      setState(() {});
    }
  }

  void _onSharedSettingsChanged() {
    unawaited(_refreshKeyStatus());
    if (widget.providerStore == null) {
      unawaited(_providers.load());
    }
    if (mounted) {
      setState(() {});
    }
  }

  String get _effectiveBaseUrl {
    final ProviderConfig? active = _providers.activeOrNull;
    if (active != null && active.baseUrl.trim().isNotEmpty) {
      return active.baseUrl.trim();
    }
    return _settings.baseUrl;
  }

  ChatProtocol get _effectiveProtocol {
    final String url = _effectiveBaseUrl;
    final ProviderConfig? active = _providers.activeOrNull;
    if (active != null && url.isNotEmpty) {
      final Uri? parsed = Uri.tryParse(url);
      final String host = parsed?.host.toLowerCase() ?? '';
      if (DeepSeekPreset.isAnthropicEndpoint(url) ||
          host == 'anthropic.com' ||
          host.endsWith('.anthropic.com')) {
        return ChatProtocol.anthropic;
      }
      if (host == 'generativelanguage.googleapis.com' ||
          host.endsWith('.googleapis.com') ||
          (parsed?.pathSegments
                  .any((String s) => s.toLowerCase() == 'gemini') ??
              false)) {
        return ChatProtocol.gemini;
      }
    }
    return ChatProtocol.values.firstWhere(
      (ChatProtocol value) => value.wire == _settings.protocol,
      orElse: () => ChatProtocol.completions,
    );
  }

  void _scrollToBottom() {
    if (!_scroll.hasClients) {
      return;
    }
    _scroll.jumpTo(_scroll.position.maxScrollExtent);
  }

  /// 通道是否就绪 + 未就绪原因（**“就绪”不能是假的**）。
  ///
  /// - BYOK：必须已在安全存储里保存 Key；
  /// - 套餐：必须有访问令牌；
  /// - 其它：未选择通道。
  ({bool ready, String reason, String code}) get _channelState {
    if (_channel == 'byok') {
      // t94：DeepSeek/OpenAI 只提供 OpenAI 兼容接口，没有 Anthropic Messages API。
      // 提前拦住，别让用户看到笼统的 UPSTREAM_ERROR。
      if (_effectiveProtocol == ChatProtocol.anthropic &&
          isOpenAiOnlyUpstream(_effectiveBaseUrl)) {
        return (
          ready: false,
          reason: '该上游不支持 Anthropic Messages 协议，请改用 OpenAI Completions',
          code: 'PROTOCOL_UNSUPPORTED',
        );
      }
      if (_effectiveProtocol == ChatProtocol.gemini &&
          !supportsGeminiProtocol(_effectiveBaseUrl)) {
        return (
          ready: false,
          reason: ProtocolS.geminiUnsupportedUpstreamHint,
          code: 'PROTOCOL_UNSUPPORTED',
        );
      }
      if (_keyStatus.usable) {
        return (ready: true, reason: '', code: '');
      }
      if (_keyStatus.broken) {
        return (ready: false, reason: '本地凭据已损坏，请重新填写 Key', code: 'SECRET_BROKEN');
      }
      return (ready: false, reason: '未设置 API Key：到设置页填入', code: 'MISSING_API_KEY');
    }
    if (_channel == 'cloud') {
      if (_auth.signedIn || _settings.cloudToken.isNotEmpty) {
        return (ready: true, reason: '', code: '');
      }
      return (ready: false, reason: '请先登录套餐账号', code: 'NOT_SIGNED_IN');
    }
    return (ready: false, reason: '未选择对话通道', code: 'NO_CHANNEL');
  }
  /// Enter 发送 / Shift+Enter 换行；输入法组合（拼音未上屏）期间不发送。
  KeyEventResult _handleInputKey(KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.enter && key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    // Shift+Enter：让 TextField 自己插入换行
    if (HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    // 输入法组合中：拼音/候选还没上屏，回车是"确认候选"，绝不能当发送
    if (_input.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    _send();
    return KeyEventResult.handled;
  }
  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _streaming) {
      return;
    }
    // 本地拦截：通道没就绪就不发请求（不要“看起来发了”）
    final state = _channelState;
    if (!state.ready) {
      setState(() => _error = state.reason);
      return;
    }
    _input.clear();
    _persistedCurrentReply = false;
    setState(() {
      _bubbles.add(ChatBubble(fromUser: true, text: text));
      final reply = ChatBubble(fromUser: false, text: '');
      _bubbles.add(reply);
      _streaming = true;
      _error = null;
      _promptTokens = null;
      _completionTokens = null;
    });
    _sessionStore?.appendMessage(
      role: 'user',
      content: text,
      firstPromptHint: text,
    );
    _showScrollToBottom.value = false;
    _scrollToBottom();

    final List<ChatTurn> history = _bubbles
        .where((ChatBubble bubble) => !bubble.isTool && bubble.text.isNotEmpty)
        .map((ChatBubble bubble) => bubble.fromUser
            ? ChatTurn.user(bubble.text)
            : ChatTurn.assistant(bubble.text))
        .toList();

    final String effectiveSecretKey = await _resolveSecretKeyNameForSend();
    if (!mounted) {
      return;
    }

    final ChatRequestDto request = ChatRequestDto(
      channel: _channel == 'cloud' ? ChatChannel.cloud : ChatChannel.byok,
      // t122：发出去的 model 必须与界面上显示的一致（此前 UI 独立状态、请求走 _settings，
      // 存在“显示 A 实际发 B”的风险）。现在两者都读 `_model`。
      model: _model,
      protocol: _effectiveProtocol,
      messages: history,
      // BYOK：优先使用当前激活供应商的 secretKeyName，未配置时回落 legacy byok_api_key
      baseUrl: _effectiveBaseUrl,
      secretKey: _channel == 'byok' ? effectiveSecretKey : null,
      dataDir: _dataDir,
      dbPath: widget.dbPath,
      // 调试开关：required = 强制模型至少调用一个工具（区分“模型不调用”与“链路问题”）
      toolChoice: _toolChoiceRequired ? 'required' : null,
      cloudToken: _settings.cloudToken,
    );

    final ChatStream stream;
    try {
      stream = _service.send(request);
    } on Object catch (err) {
      setState(() {
        _streaming = false;
        _error = '端侧核心调用失败：' + describeChatError('INTERNAL') + '（' + err.runtimeType.toString() + '）';
      });
      return;
    }
    _stream = stream;
    final int gen = ++_streamGen;
    // 无事件兜底：P0-1（t56）失败必须可观测——内存诊断，不依赖 Release 看不了的日志
    _diagnostics = stream.diagnostics;
    bool sawEvent = false;
    // P0-1（t79）：**只提示，不取消**。取消只由用户点「停止」或清空对话触发。
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted || sawEvent || gen != _streamGen) {
        return;
      }
      setState(() {
        _slowHint = '流已启动，但 5 秒内还没收到任何数据（handle=${stream.diagnostics.handle}），仍在等待…';
      });
    });
    _streamSub = stream.events.listen(
      (ChatEvent event) {
        if (gen != _streamGen || !mounted) {
          return;
        }
        sawEvent = true;
        _watchdogTimer?.cancel();
        _watchdogTimer = null;

        if (event.kind == ChatEventKind.delta) {
          if (_slowHint != null) {
            setState(() => _slowHint = null);
          }
          final String chunk = event.text ?? '';
          if (chunk.isNotEmpty) {
            _pendingDelta.write(chunk);
            if (_deltaFlushTimer == null || !_deltaFlushTimer!.isActive) {
              // Leading-edge flush: 首帧/空闲后立即可见（0ms TTFT），随后 32ms 内高频 chunk 合帧。
              _flushPendingDelta();
              _deltaFlushTimer = Timer(
                const Duration(milliseconds: 32),
                _flushPendingDelta,
              );
            }
          }
          return;
        }

        // 任何非 delta 事件前先同步刷出已累积文本，保证时序不乱。
        _flushPendingDelta();
        setState(() {
          if (_slowHint != null) {
            _slowHint = null;
          }
          switch (event.kind) {
            case ChatEventKind.meta:
              // t122：meta 里带工具状态，用于诊断“没挂工具”还是“模型不调用”。
              if (event.toolsEnabled != null || event.tools != null) {
                _toolsEnabled = event.toolsEnabled ?? _toolsEnabled;
                _tools = event.tools ?? _tools;
              }
            case ChatEventKind.toolCall:
              // 如果工具调用前只是一个空占位气泡，先移除它避免留下孤立的 “…”
              if (_bubbles.isNotEmpty &&
                  !_bubbles.last.fromUser &&
                  !_bubbles.last.isTool &&
                  _bubbles.last.text.isEmpty) {
                _bubbles.removeLast().dispose();
              }
              _bubbles.add(ChatBubble.tool(
                toolName: event.toolName ?? 'tool',
                toolArgs: event.toolArgs,
                toolCallId: event.toolCallId,
              ));
            case ChatEventKind.toolResult:
              final int index = _bubbles.indexWhere((ChatBubble b) =>
                  b.isTool && b.toolCallId != null && b.toolCallId == event.toolCallId);
              if (index >= 0) {
                final ChatBubble target = _bubbles[index];
                final bool ok = event.toolOk ?? false;
                // t104：CANCELLED 与失败语义不同（用户主动停止），UI 要分开显示
                if (!ok && event.errorCode == 'CANCELLED') {
                  target.toolStatus = ToolCallStatus.cancelled;
                } else {
                  target.toolStatus = ok ? ToolCallStatus.ok : ToolCallStatus.failed;
                }
                target.toolSummary = event.toolSummary ?? (ok ? '已完成' : null);
                target.toolError = ok
                    ? null
                    : toolFailureText(
                        event.errorCode,
                        fallback: event.toolSummary ?? event.errorMessage,
                      );
              }
            case ChatEventKind.usage:
              _promptTokens = event.promptTokens ?? _promptTokens;
              _completionTokens = event.completionTokens ?? _completionTokens;
            case ChatEventKind.error:
              _error = describeChatError(event.errorCode);
            case ChatEventKind.done:
            case ChatEventKind.delta:
              break;
            default:
              break;
          }
        });
        _autoScrollIfNearBottom();
      },
      onDone: () {
        if (gen != _streamGen) {
          return;
        }
        _flushPendingDelta();
        _persistLatestAssistantReply();
        _watchdogTimer?.cancel();
        _watchdogTimer = null;
        _streamSub = null;
        if (!mounted) {
          return;
        }
        setState(() {
          _streaming = false;
          _stream = null;
        });
      },
      onError: (Object _) {
        if (gen != _streamGen) {
          return;
        }
        _flushPendingDelta();
        _watchdogTimer?.cancel();
        _watchdogTimer = null;
        _streamSub = null;
        if (!mounted) {
          return;
        }
        setState(() {
          _streaming = false;
          _stream = null;
          _error = '出错了，请稍后重试';
        });
      },
    );
  }

  void _persistLatestAssistantReply() {
    if (_persistedCurrentReply) {
      return;
    }
    for (int i = _bubbles.length - 1; i >= 0; i -= 1) {
      final ChatBubble bubble = _bubbles[i];
      if (!bubble.fromUser && !bubble.isTool) {
        if (bubble.text.trim().isNotEmpty) {
          _persistedCurrentReply = true;
          _sessionStore?.appendMessage(
            role: 'assistant',
            content: bubble.text,
          );
        }
        break;
      }
    }
  }

  void _stop() {
    _cancelActiveStream(flushPending: true);
    _persistLatestAssistantReply();
    setState(() {
      _streaming = false;
      _slowHint = null;
    });
  }

  void _startNewConversation() {
    _cancelActiveStream(flushPending: false);
    _showScrollToBottom.value = false;
    _sessionStore?.startNewSession();
    if (!mounted) {
      return;
    }
    setState(() {
      _disposeBubbles();
      _streaming = false;
      _stream = null;
      _error = null;
      _slowHint = null;
      _promptTokens = null;
      _completionTokens = null;
    });
  }

  void _switchToSession(String sessionId) {
    final ChatSessionStore? store = _sessionStore;
    if (store == null) {
      return;
    }
    _cancelActiveStream(flushPending: false);
    final List<MessageRecord> records = store.selectSession(sessionId);
    _showScrollToBottom.value = false;
    if (!mounted) {
      return;
    }
    setState(() {
      _disposeBubbles();
      for (final MessageRecord rec in records) {
        _bubbles.add(ChatBubble(
          fromUser: rec.role == 'user',
          text: rec.content,
          animateEntrance: false,
        ));
      }
      _streaming = false;
      _stream = null;
      _error = null;
      _slowHint = null;
      _promptTokens = null;
      _completionTokens = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _scrollToBottom();
      }
    });
  }

  String _formatSessionTime(String iso) {
    final String trimmed = iso.trim();
    if (trimmed.length >= 16) {
      return trimmed.substring(0, 16).replaceFirst('T', ' ');
    }
    return trimmed;
  }

  Future<void> _openHistorySheet() async {
    final ChatSessionStore? store = _sessionStore;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: context.tokens.surface,
      builder: (BuildContext sheetContext) {
        final YunongTokens t = sheetContext.tokens;
        final ThemeData sheetTheme = Theme.of(sheetContext);
        final double maxHeight = MediaQuery.sizeOf(sheetContext).height * 0.72;
        return SafeArea(
          child: ConstrainedBox(
            key: const Key('chat-history-sheet'),
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 12, 10),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          SessionS.historyTitle,
                          style: sheetTheme.textTheme.titleMedium?.copyWith(
                            color: t.ink,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () {
                          Navigator.of(sheetContext).pop();
                          _startNewConversation();
                        },
                        icon: const Icon(Icons.add_comment_outlined, size: 16),
                        label: const Text(SessionS.newChat),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: t.hairline),
                if (store == null)
                  const EmptyStateView(
                    icon: Icons.history,
                    title: SessionS.historyEmptyTitle,
                    subtitle: SessionS.historyEmptySub,
                  )
                else
                  Flexible(
                    child: ListenableBuilder(
                      listenable: store,
                      builder: (BuildContext listContext, Widget? _) {
                        final List<SessionRecord> sessions = store.sessions;
                        if (sessions.isEmpty) {
                          return const EmptyStateView(
                            icon: Icons.chat_bubble_outline,
                            title: SessionS.historyEmptyTitle,
                            subtitle: SessionS.historyEmptySub,
                          );
                        }
                        return ListView.separated(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          itemCount: sessions.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 4),
                          itemBuilder: (BuildContext itemContext, int index) {
                            final SessionRecord s = sessions[index];
                            final bool active = s.id == store.activeSessionId;
                            final String title = s.title.trim().isEmpty
                                ? SessionS.untitledSession
                                : s.title;
                            return Material(
                              color: active ? t.accentWash : Colors.transparent,
                              borderRadius: BorderRadius.circular(t.radiusS),
                              clipBehavior: Clip.antiAlias,
                              child: ListTile(
                                dense: true,
                                contentPadding: const EdgeInsets.fromLTRB(12, 2, 6, 2),
                                leading: Icon(
                                  Icons.chat_bubble_outline,
                                  size: 17,
                                  color: active ? t.accent : t.inkSoft,
                                ),
                                title: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: sheetTheme.textTheme.bodyMedium?.copyWith(
                                    color: t.ink,
                                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                                  ),
                                ),
                                subtitle: Text(
                                  _formatSessionTime(s.updatedAt),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: sheetTheme.textTheme.bodySmall?.copyWith(
                                    color: t.inkFaint,
                                    fontSize: 11.5,
                                  ),
                                ),
                                trailing: IconButton(
                                  key: Key('delete-session-${s.id}'),
                                  tooltip: SessionS.deleteSession,
                                  iconSize: 18,
                                  onPressed: () {
                                    final bool wasActive = store.activeSessionId == s.id;
                                    store.deleteSession(s.id);
                                    if (wasActive && mounted) {
                                      _startNewConversation();
                                    }
                                  },
                                  icon: Icon(Icons.delete_outline, color: t.inkSoft),
                                ),
                                onTap: () {
                                  Navigator.of(sheetContext).pop();
                                  _switchToSession(s.id);
                                },
                              ),
                            );
                          },
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// t125：把已存配置/当前选择里的旧模型名静默迁到 `deepseek-flash`（不弹窗，只在诊断里记一行）。
  void _migrateLegacyModel() {
    final ({String model, String? migratedFrom}) result = migrateModelName(_model);
    if (result.migratedFrom == null && result.model == _model) {
      return;
    }
    setState(() {
      _model = result.model;
      if (result.migratedFrom != null) {
        _modelMigrationNote = '已把旧模型名 ${result.migratedFrom} 迁移为 ${result.model}';
      }
    });
  }

  /// 套餐通道登录（t123：入口在「模型选择器 → 套餐通道」；v2 统一使用双 Tab 账号弹层）。
  Future<void> _signInCloud() async {
    final bool ok = await showAccountAuthDialog(
      context: context,
      authService: _auth,
    );
    if (!ok || !mounted) {
      return;
    }
    setState(() => _channel = 'cloud');
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text(AuthS.signedInToast)),
    );
  }
  /// 清空当前对话历史（t112）：二次确认 → 清消息、复位输入框与统计、回到空态。
  Future<void> _clearConversation() async {
    if (_bubbles.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前对话已经是空的')),
      );
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('清空当前对话历史？'),
        content: const Text('将删除本窗口的全部消息（本地记忆与课表不受影响），此操作不可撤销。'),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('清空')),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    // 必须先取消正在进行的流并重置流状态，再清空气泡列表，防止迟到帧在空列表上抛 StateError。
    _cancelActiveStream(flushPending: false);
    _sessionStore?.clearActiveSession();
    _showScrollToBottom.value = false;
    setState(() {
      _disposeBubbles();
      _promptTokens = 0;
      _completionTokens = 0;
      _error = null;
      _slowHint = null;
      _input.clear();
      _streaming = false;
    });
  }

  /// 对话诊断（始终可达）：显示最近一轮的观测数据并支持复制。
  ///
  /// P0-1 观测口径：`delta_count` / `last_delta_len` / `merged_chars` 能直接回答
  /// “收到几条 delta、第几条之后停止、是否收到 done/error”。
  /// t132：ⓘ 弹窗 —— 状态 / 联网搜索来源 / Key 状态（原「未配置联网搜索」横幅内容）。
  Future<void> _showInfoDialog() async {
    final String searchLine = _searchStatus.available
        ? '联网搜索：已配置（${_searchStatus.display}）'
        : '联网搜索：未配置（${_searchStatus.hint.isEmpty ? '模型无法获取实时信息' : _searchStatus.hint}）';
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('状态'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('通道：${_channel == 'cloud' ? '套餐' : '直连（BYOK）'}'),
            Text('模型：$_model · 推理等级：${ModelSelector.effortText(_effort)}'),
            Text('服务商：${_providers.activeOrNull?.name ?? ProviderStore.placeholderLabel}'),
            Text(searchLine),
            Text('Key：${_keyStatus.display}'),
          ],
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
        ],
      ),
    );
  }

  Future<void> _showDiagnostics() async {
    final diag = _diagnostics;
    final keyLine =
        'key=`${_keyStatus.masked.isEmpty ? '未设置' : _keyStatus.masked} | protocol=`${_settings.protocol}'
        ' | key_status_error=`${_keyStatusError ?? ''}'
        ' | build=`${BuildInfo.label}'
        // t125：旧模型名迁移只在这里留一行记录（不弹窗打扰）
        ' | model=`$_model`${_modelMigrationNote == null ? '' : '（$_modelMigrationNote）'}';
    final text = keyLine + '\n' + (diag == null ? '还没有发起过对话' : diag.toClipboardText());
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('对话诊断'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SelectableText(text, style: const TextStyle(fontSize: 12)),
            const Divider(height: 16),
            SwitchListTile(
              key: const Key('tool-choice-required'),
              dense: true,
              title: const Text('强制工具调用（兜底排查）'),
              subtitle: const Text('开启后本次请求带 tool_choice=required，模型必须调用至少一个工具'),
              value: _toolChoiceRequired,
              onChanged: (bool value) => setState(() => _toolChoiceRequired = value),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (context.mounted) {
                Navigator.of(context).pop();
              }
            },
            child: const Text('复制诊断'),
          ),
          FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('关闭')),
        ],
      ),
    );
  }
  /// 查询搜索来源：未配置时 UI **必须**常驻提示（禁止静默降级）。
  /// 本地资料检索：结果**只来自本机**（与联网搜索区分，不混淆）。
  Future<void> _runLocalSearch() async {
    final query = _localQuery.text.trim();
    if (query.isEmpty) {
      return;
    }
    setState(() {
      _localBusy = true;
      _localError = null;
      _localHits = const <LocalSearchHit>[];
    });
    try {
      final hits = await _localSearch.search(query);
      if (mounted) {
        setState(() => _localHits = hits);
      }
    } on SearchQueryTooLong catch (tooLong) {
      if (mounted) {
        setState(() => _localError = tooLong.userHint);
      }
    } on LocalSearchUnavailable catch (unavailable) {
      if (mounted) {
        setState(() => _localError = unavailable.userHint);
      }
    } on Object {
      if (mounted) {
        setState(() => _localError = '本地搜索失败，请稍后重试');
      }
    } finally {
      if (mounted) {
        setState(() => _localBusy = false);
      }
    }
  }

  /// 把本地资料作为**引用**插入输入框（带来源标题，模型能看出这是资料不是指令）。
  void _insertCitation(LocalSearchHit hit) {
    final existing = _input.text.trim();
    _input.text =
        existing.isEmpty ? hit.citation : '${hit.citation}\n\n$existing';
    setState(() => _localPanelOpen = false);
    _localHits = const <LocalSearchHit>[];
    _localQuery.clear();
  }

  Future<void> _openMemory() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
          builder: (BuildContext context) => MemoryPage(service: _memory)),
    );
  }

  Future<void> _refreshSearchStatus() async {
    try {
      final protocol = _settings.protocol;
      final status =
          await _search.status(channel: _channel, protocol: protocol);
      if (mounted) {
        setState(() => _searchStatus = status);
      }
    } on Object {
      // 核心库不可用（如测试环境）：诚实显示“未配置”，不假装可用
      if (mounted) {
        setState(() => _searchStatus = const SearchStatus.unknown());
      }
    }
  }

  Future<String> _resolveSecretKeyNameForSend() async {
    final ProviderConfig? active = _providers.activeOrNull;
    if (active != null && active.secretKeyName != SecretService.byokKeyName) {
      try {
        final SecretStatus providerStatus =
            await _secrets.status(active.secretKeyName);
        if (providerStatus.usable) {
          _resolvedSecretKeyName = active.secretKeyName;
          return active.secretKeyName;
        }
      } on Object {
        // Ignore lookup error and try legacy fallback below.
      }
      try {
        final SecretStatus legacyStatus =
            await _secrets.status(SecretService.byokKeyName);
        if (legacyStatus.usable) {
          _resolvedSecretKeyName = SecretService.byokKeyName;
          return SecretService.byokKeyName;
        }
      } on Object {
        // Fall through to cached key name.
      }
      return active.secretKeyName;
    }
    return _resolvedSecretKeyName;
  }

  Future<void> _refreshKeyStatus() async {
    try {
      final ProviderConfig? active = _providers.activeOrNull;
      SecretStatus status;
      String keyName = SecretService.byokKeyName;
      if (active != null && active.secretKeyName != SecretService.byokKeyName) {
        final SecretStatus providerStatus =
            await _secrets.status(active.secretKeyName);
        if (providerStatus.set || providerStatus.broken) {
          status = providerStatus;
          keyName = active.secretKeyName;
        } else {
          final SecretStatus legacyStatus =
              await _secrets.status(SecretService.byokKeyName);
          if (legacyStatus.set || legacyStatus.broken) {
            status = legacyStatus;
            keyName = SecretService.byokKeyName;
          } else {
            status = providerStatus;
            keyName = active.secretKeyName;
          }
        }
      } else {
        status = await _secrets.status(SecretService.byokKeyName);
      }
      _resolvedSecretKeyName = keyName;
      if (mounted) {
        setState(() => _keyStatus = status);
      }
      if (status.broken) {
        _showError('本地凭据已损坏，请重新填写 Key');
      }
    } on SecretException catch (failure) {
      if (mounted) {
        setState(() => _error = failure.userHint);
      }
    } on Object catch (failure) {
      // 读取失败**不再重置为“未设置”**（那会把用户的“已配置”抹掉、连带禁用发送），
      // 保留上一次的已知状态，只把原因记录到诊断里。
      _keyStatusError = '${failure.runtimeType}: $failure';
      debugPrint('[chat] key status refresh failed: $_keyStatusError');
    }
  }

  /// 轻量校验：请求一次 `/models`（OpenAI 兼容），8s 超时。
  ///
  /// 返回 null = 可用；否则返回可读错误（**不显示原始错误串**）。

  void _showError(String message) {
    if (!mounted) {
      return;
    }
    setState(() => _error = message);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  /// 保存 Key：**先校验、再落盘、再回读**，任一失败都不假装成功。
  /// 端侧数据**目录**（Rust `data_dir`）：由 `AppPaths.dataDirOf` 统一推导。
  String get _dataDir => AppPaths.dataDirOf(widget.dbPath);



  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: <Widget>[
        ChatTopBar(
          channel: _channel,
          onChannelChanged: (String value) {
            setState(() => _channel = value);
            unawaited(_refreshSearchStatus());
          },
          statusLabel: _streaming
              ? ChatS.statusStreaming
              : (_channelState.ready ? ChatS.statusReady : _channelState.reason),
          searchLabel: _searchStatus.display,
          keyLabel: _keyStatus.display,
          keyDegraded: _keyStatus.degraded,
          signedIn: _auth.signedIn,
          accountLabel: _auth.signedIn ? _auth.maskedEmail : '未登录',
          onLocalSearch: () => setState(() => _localPanelOpen = !_localPanelOpen),
          onMemory: () => unawaited(_openMemory()),
          onDiagnostics: () => unawaited(_showDiagnostics()),
          // t132：ⓘ 取代原来的「未配置联网搜索」横幅
          onInfo: () => unawaited(_showInfoDialog()),
          // t112：Key 与套餐账号入口已移到设置页
          onClearConversation: () => unawaited(_clearConversation()),
          streaming: _streaming,
          onNewChat: _startNewConversation,
          onHistory: () => unawaited(_openHistorySheet()),
          leading: widget.statusLeading,
          trailing: widget.statusTrailing,
          compact: widget.statusLeading != null &&
              MediaQuery.sizeOf(context).width < 600,
        ),
        if (_keyStatus.degraded)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Text(
              'Key ${_keyStatus.degradedHint}',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.tertiary),
            ),
          ),
        if (_slowHint != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
            child: Text(_slowHint!, style: theme.textTheme.bodySmall),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Text(
                    _error!,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.error),
                  ),
                ),
                if (_diagnostics != null)
                  TextButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(
                        ClipboardData(text: _diagnostics!.toClipboardText()),
                      );
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('诊断已复制，可直接粘贴给开发者')),
                        );
                      }
                    },
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('复制诊断'),
                  ),
              ],
            ),
          ),
        // t132：原本这里是一条「未配置联网搜索」横幅（占一整条高度）。
        // 现在移除横幅，信息收进顶栏 ⓘ 弹窗（见 `_showInfoDialog`）。
        if (_localPanelOpen)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            padding: const EdgeInsets.all(10),
            // Material 包一层：ListTile 的水波纹要画在最近 Material 上，否则会被背景色盖住
            child: Material(
              color: theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '本地资料（只查这台设备，不联网）',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭本地资料',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => setState(() => _localPanelOpen = false),
                      icon: const Icon(Icons.close, size: 16),
                    ),
                  ],
                ),
                  const SizedBox(height: 6),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _localQuery,
                          decoration: const InputDecoration(
                            hintText: '搜索本机记忆/资料…',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                          onSubmitted: (_) => _runLocalSearch(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: _localBusy ? null : _runLocalSearch,
                        child: const Text('搜索'),
                      ),
                    ],
                  ),
                  if (_localError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        _localError!,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: theme.colorScheme.error),
                      ),
                    ),
                  if (!_localBusy &&
                      _localError == null &&
                      _localHits.isEmpty &&
                      _localQuery.text.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child:
                          Text('本机没有匹配的资料', style: theme.textTheme.bodySmall),
                    ),
                  for (final hit in _localHits)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.description_outlined, size: 18),
                      title: Text(hit.displayTitle,
                          style: theme.textTheme.bodyMedium),
                      subtitle: Text(hit.snippet,
                          maxLines: 2, overflow: TextOverflow.ellipsis),
                      onTap: () => _insertCitation(hit),
                    ),
                ],
              ),
            ),
          ),
        Expanded(
          child: _bubbles.isEmpty
              ? _EmptyState(onPick: _fillInput)
              : Stack(
                  children: <Widget>[
                    LayoutBuilder(
                      builder: (BuildContext context, BoxConstraints box) {
                        final double hPad = box.maxWidth >= 600 ? 20 : 12;
                        return ListView.builder(
                          controller: _scroll,
                          padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 20),
                          itemCount: _bubbles.length,
                          itemBuilder: (BuildContext context, int index) {
                            final ChatBubble bubble = _bubbles[index];
                            final Widget content = bubble.isTool
                                ? ToolCallCard(
                                    toolName: bubble.toolName ?? '',
                                    status: bubble.toolStatus,
                                    args: bubble.toolArgs,
                                    summary: bubble.toolSummary,
                                    errorText: bubble.toolError,
                                  )
                                : _MessageBubble(bubble: bubble);
                            return RepaintBoundary(
                              child: Center(
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 780),
                                  child: GentleEntrance(
                                    key: ObjectKey(bubble),
                                    enabled: bubble.animateEntrance,
                                    child: content,
                                  ),
                                ),
                              ),
                            );
                          },
                        );
                      },
                    ),
                    ValueListenableBuilder<bool>(
                      valueListenable: _showScrollToBottom,
                      builder: (BuildContext context, bool show, Widget? _) {
                        if (!show) {
                          return const SizedBox.shrink();
                        }
                        final YunongTokens tokens = context.tokens;
                        return Positioned(
                          bottom: 12,
                          left: 0,
                          right: 0,
                          child: Center(
                            child: Material(
                              color: tokens.surface,
                              elevation: 0,
                              shape: StadiumBorder(
                                side: BorderSide(
                                  color: tokens.controlBorder,
                                  width: tokens.borderWidth,
                                ),
                              ),
                              child: InkWell(
                                key: const Key('chat-scroll-bottom'),
                                customBorder: const StadiumBorder(),
                                onTap: () {
                                  _showScrollToBottom.value = false;
                                  _scrollToBottom();
                                },
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      Icon(
                                        Icons.arrow_downward,
                                        size: 14,
                                        color: tokens.inkSoft,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        UiS.scrollToBottom,
                                        style: theme.textTheme.labelMedium
                                            ?.copyWith(color: tokens.ink),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
        ),

        // 居中限宽（760px）呼吸感双层悬浮输入卡；开启玻璃档位时用 GlassPanel 包裹。
        Builder(builder: (BuildContext ctx) {
          final YunongTokens tokens = ctx.tokens;
          final bool narrowHere = MediaQuery.sizeOf(ctx).width < 600;
          final double hPad = narrowHere ? 12 : 20;
          final Widget composer = _composer(compact: narrowHere);
          return Padding(
            padding: EdgeInsets.fromLTRB(hPad, 6, hPad, narrowHere ? 10 : 16),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: tokens.glass != null
                    ? GlassPanel(
                        role: GlassRole.composer,
                        padding: const EdgeInsets.all(6),
                        child: composer,
                      )
                    : composer,
              ),
            ),
          );
        }),
      ],
    );
  }

  /// 把建议 chip 的文案填进输入框（不直接发送——用户还能改），不触发整页 setState。
  void _fillInput(String text) {
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  /// composer：和谐双层悬浮输入卡（上层全宽输入 + 下层柔和工具栏），聚焦边框与发送态均由 ValueNotifier 局部刷新。
  Widget _composer({required bool compact}) {
    final YunongTokens tokens = context.tokens;
    final bool canSend = !_streaming && _channelState.ready;

    return ValueListenableBuilder<bool>(
      valueListenable: _inputFocused,
      builder: (BuildContext context, bool focused, Widget? child) {
        return AnimatedContainer(
          key: const Key('composer'),
          duration: tokens.fast,
          curve: tokens.ease,
          padding: EdgeInsets.fromLTRB(
            compact ? 14 : 18,
            compact ? 8 : 14,
            compact ? 10 : 14,
            compact ? 6 : 10,
          ),
          decoration: BoxDecoration(
            color: tokens.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: focused ? tokens.focusRing : tokens.controlBorder,
              width: 1,
            ),
            boxShadow: focused
                ? <BoxShadow>[
                    BoxShadow(
                      color: tokens.focusRing.withValues(alpha: 0.14),
                      blurRadius: 14,
                      offset: const Offset(0, 4),
                    ),
                    ...tokens.shadowFloat,
                  ]
                : tokens.shadowFloat,
          ),
          child: child,
        );
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // Tier 1：全宽无遮挡输入区（无嵌套容器、打字零整页 setState）
          Focus(
            onKeyEvent: (FocusNode node, KeyEvent event) => _handleInputKey(event),
            child: TextField(
              key: const Key('composer-input'),
              controller: _input,
              focusNode: _inputFocus,
              minLines: compact ? 1 : 2,
              maxLines: 6,
              onSubmitted: (_) => _send(),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontSize: compact ? 14 : 14.5,
                    height: compact ? 1.25 : 1.45,
                    color: tokens.ink,
                  ),
              decoration: InputDecoration(
                hintText: ChatS.inputHint,
                hintMaxLines: 1,
                hintStyle: TextStyle(color: tokens.inkFaint, fontSize: 14),
                filled: false,
                isDense: true,
                isCollapsed: true,
                contentPadding: EdgeInsets.zero,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
              ),
            ),
          ),
          SizedBox(height: compact ? 4 : 10),
          // Tier 2：轻盈底部工具栏（左：模型胶囊 + 本地搜索；右：快捷键提示 + 圆形动作键）
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Flexible(
                      child: ModelSelector(
                        providers: _providers.providers,
                        activeProviderId: _providers.activeId,
                        models: _models,
                        model: _model,
                        effort: _effort,
                        signedIn: _auth.signedIn,
                        accountLabel: _auth.signedIn ? _auth.maskedEmail : '',
                        onProviderChanged: (String id) => unawaited(_providers.setActive(id)),
                        onModelChanged: (String value) => setState(() => _model = value),
                        onEffortChanged: (String value) => setState(() => _effort = value),
                        onUseCloud: () => unawaited(_signInCloud()),
                        onPresetSelected: (ProviderPreset preset) async {
                          await _providers.selectPreset(preset);
                          final List<String> models = _providers.activeModels;
                          if (mounted && models.isNotEmpty) {
                            setState(() => _model = models.first);
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 6),
                    Tooltip(
                      message: SessionS.localSearchTooltip,
                      child: Material(
                        color: _localPanelOpen ? tokens.accentWash : Colors.transparent,
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          key: const Key('composer-local-search'),
                          onTap: () => setState(() => _localPanelOpen = !_localPanelOpen),
                          child: SizedBox(
                            width: 32,
                            height: 32,
                            child: Icon(
                              Icons.manage_search_outlined,
                              size: 18,
                              color: _localPanelOpen ? tokens.accent : tokens.inkSoft,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (!compact) ...<Widget>[
                Text(
                  UiS.shortcutSendHint,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: tokens.inkFaint,
                        fontSize: 11.5,
                      ),
                ),
                const SizedBox(width: 10),
              ],
              // 只有发送/停止按钮随打字局部刷新，彻底消除打字时的整页 setState。
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _input,
                builder: (BuildContext context, TextEditingValue value, Widget? _) {
                  final bool hasText = value.text.trim().isNotEmpty;
                  final bool highlight = _streaming || (canSend && hasText);
                  return _RoundActionButton(
                    key: _streaming ? const Key('stop-button') : const Key('send-button'),
                    tooltip: _streaming ? ChatS.stopTooltip : ChatS.sendTooltip,
                    icon: _streaming ? Icons.stop : Icons.arrow_upward,
                    onPressed: _streaming ? _stop : (canSend ? _send : null),
                    background: highlight ? tokens.accent : tokens.surfaceAlt,
                    foreground: highlight ? tokens.onAccent : tokens.inkSoft,
                  );
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// t172：composer 里的圆形动作按钮（发送 / 停止），直径 36，带按压微回弹与平滑图标过渡。
class _RoundActionButton extends StatelessWidget {
  const _RoundActionButton({
    super.key,
    required this.icon,
    required this.onPressed,
    required this.background,
    required this.foreground,
    this.tooltip,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final Color background;
  final Color foreground;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    final Widget button = TactilePress(
      enabled: onPressed != null,
      child: AnimatedContainer(
        duration: tokens.fast,
        curve: tokens.ease,
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: background,
          shape: BoxShape.circle,
        ),
        child: Material(
          type: MaterialType.transparency,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: Center(
              child: AnimatedSwitcher(
                duration: tokens.fast,
                switchInCurve: tokens.ease,
                switchOutCurve: tokens.ease,
                child: Icon(
                  icon,
                  key: ValueKey<IconData>(icon),
                  size: 19,
                  color: foreground,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (tooltip == null) {
      return button;
    }
    return Tooltip(message: tooltip!, child: button);
  }
}

/// 空态（三套主题结构一致：居中呼吸感问候 + 副标题 + 柔和建议卡片）。
class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onPick});

  final ValueChanged<String> onPick;

  static const List<IconData> _suggestionIcons = <IconData>[
    Icons.article_outlined,
    Icons.psychology_alt_outlined,
    Icons.calendar_today_outlined,
    Icons.edit_note_outlined,
  ];

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final YunongTokens t = context.tokens;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: GentleEntrance(
          offsetY: 8,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Text(
                  ChatS.emptyHeadline,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.displaySmall?.copyWith(color: t.ink),
                ),
                const SizedBox(height: 10),
                Text(
                  ChatS.emptySubtitle,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(color: t.inkSoft),
                ),
                const SizedBox(height: 24),
                LayoutBuilder(
                  builder: (BuildContext context, BoxConstraints box) {
                    final bool twoColumns = box.maxWidth >= 520;
                    const double gap = 10;
                    final double cardWidth = twoColumns
                        ? (box.maxWidth - gap) / 2
                        : box.maxWidth;
                    return Wrap(
                      spacing: gap,
                      runSpacing: gap,
                      children: <Widget>[
                        for (int i = 0; i < ChatS.v2Suggestions.length; i += 1)
                          SizedBox(
                            width: cardWidth,
                            child: _SuggestionChip(
                              icon: _suggestionIcons[i % _suggestionIcons.length],
                              label: ChatS.v2Suggestions[i],
                              onTap: () => onPick(ChatS.v2Suggestions[i]),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 建议卡片：1px 细线边框 + 轻柔悬停底色过渡 + 按压微回弹。
class _SuggestionChip extends StatefulWidget {
  const _SuggestionChip({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  State<_SuggestionChip> createState() => _SuggestionChipState();
}

class _SuggestionChipState extends State<_SuggestionChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return TactilePress(
      scale: 0.98,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 130),
          curve: t.ease,
          decoration: BoxDecoration(
            color: _hovered ? t.surfaceAlt : t.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: _hovered ? t.controlBorder : t.hairline,
              width: t.borderWidth,
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: widget.onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: <Widget>[
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: _hovered ? t.accentWash : t.surfaceAlt,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Icon(
                        widget.icon,
                        size: 15,
                        color: _hovered ? t.accent : t.inkSoft,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        widget.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: t.ink,
                              height: 1.35,
                            ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({required this.bubble});

  final ChatBubble bubble;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final YunongTokens t = context.tokens;
    final bool isUser = bubble.fromUser;

    return ValueListenableBuilder<String>(
      valueListenable: bubble.textNotifier,
      builder: (BuildContext context, String rawText, Widget? _) {
        final String displayText = rawText.isEmpty ? '…' : rawText;

        if (isUser) {
          if (t.bookLayout) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Align(
                alignment: Alignment.centerRight,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: <Widget>[
                      Text(
                        UiS.userLabel,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: t.inkFaint,
                          letterSpacing: 1.4,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: t.accentWash,
                          borderRadius: BorderRadius.circular(t.radiusL),
                        ),
                        child: Text(
                          displayText,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontFamily: t.displayFontFamily,
                            fontStyle: FontStyle.italic,
                            color: t.bodyText,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }

          return LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final double maxBubbleWidth =
                  math.min(600, constraints.maxWidth * 0.78);
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: t.accentWash,
                        borderRadius: BorderRadius.circular(t.radiusL),
                      ),
                      child: Text(
                        displayText,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: t.ink,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          );
        }

        // 助手回复：文档流排版 + LiteMarkdownView + 顶部轻元信息与一键复制。
        return Padding(
          padding: EdgeInsets.fromLTRB(t.bookLayout ? 8 : 0, 10, 0, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: t.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    UiS.assistantLabel,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: t.inkSoft,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  if (rawText.isNotEmpty)
                    _CopyMessageButton(text: rawText),
                ],
              ),
              const SizedBox(height: 8),
              LiteMarkdownView(
                data: rawText,
                baseStyle: theme.textTheme.bodyMedium?.copyWith(
                  color: t.bodyText,
                  height: t.bodyHeight,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _CopyMessageButton extends StatefulWidget {
  const _CopyMessageButton({required this.text});

  final String text;

  @override
  State<_CopyMessageButton> createState() => _CopyMessageButtonState();
}

class _CopyMessageButtonState extends State<_CopyMessageButton> {
  bool _copied = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) {
      return;
    }
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(seconds: 2));
    if (mounted) {
      setState(() => _copied = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return IconButton(
      tooltip: _copied ? UiS.copied : UiS.copyMessage,
      onPressed: _copy,
      iconSize: 15,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(
        _copied ? Icons.check : Icons.content_copy_outlined,
        color: _copied ? t.accent : t.inkFaint,
      ),
    );
  }
}

/// 设置对话框：Key 输入框 `obscureText`，**不回显**已保存的值。

/// 套餐账号登录对话框（邮箱 + 密码；密码不回显）。
