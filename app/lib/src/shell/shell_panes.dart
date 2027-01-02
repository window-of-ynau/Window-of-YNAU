import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../campus/campus_entries.dart';
import '../campus/campus_portal_webview_page.dart';
import '../campus/timetable_page.dart';
import '../campus/webview_fetcher.dart';
import '../chat/chat_page.dart';
import '../chat/chat_settings_section.dart';
import '../core/app_paths.dart';
import '../core/auth_service.dart';
import '../core/chat_session_store.dart';
import '../core/kb/kb_engine.dart';
import '../core/memory/learner_memory_engine.dart';
import '../core/provider_store.dart';
import '../core/secret_service.dart';
import '../core/timetable_service.dart';
import '../l10n/learning_strings.dart';
import '../l10n/memory_kb_strings.dart';
import '../memory/kb_pack_panel.dart';
import '../memory/learner_profile_panel.dart';
import '../theme/yunong_tokens.dart';
import '../ui/workbench_chrome.dart';
import 'shell_nav_target.dart';

/// 切换工作台时的 150ms 轻柔过渡壳：保持内部 `IndexedStack` 懒挂载状态不丢失。
class ShellPaneTransition extends StatefulWidget {
  const ShellPaneTransition({
    super.key,
    required this.activeKey,
    required this.child,
  });

  final Object activeKey;
  final Widget child;

  @override
  State<ShellPaneTransition> createState() => _ShellPaneTransitionState();
}

class _ShellPaneTransitionState extends State<ShellPaneTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 150),
    value: 1.0,
  );
  late final Animation<double> _curved = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );
  late final Animation<double> _opacity =
      Tween<double>(begin: 0.88, end: 1.0).animate(_curved);

  @override
  void didUpdateWidget(covariant ShellPaneTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeKey != widget.activeKey) {
      if (MediaQuery.disableAnimationsOf(context)) {
        _controller.value = 1.0;
      } else {
        _controller.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return widget.child;
    }
    return FadeTransition(
      opacity: _opacity,
      child: AnimatedBuilder(
        animation: _curved,
        child: widget.child,
        builder: (BuildContext context, Widget? child) {
          return Transform.translate(
            offset: Offset(0, 4.0 * (1.0 - _curved.value)),
            child: child,
          );
        },
      ),
    );
  }
}

/// 对话主区：真正的流式对话（`ChatPage`）。
class ShellChatPane extends StatelessWidget {
  const ShellChatPane({
    super.key,
    required this.chatSettings,
    required this.providerStore,
    this.secrets,
    this.auth,
    this.sessionStore,
    this.newChatSignal,
    this.statusLeading,
    this.statusTrailing,
    this.externalPromptNotifier,
    this.onExternalPromptConsumed,
    this.kbEngineProvider,
  });

  final ChatSettingsController chatSettings;
  final ProviderStore providerStore;
  final SecretService? secrets;
  final AuthService? auth;
  final ChatSessionStore? sessionStore;
  final ValueListenable<int>? newChatSignal;
  final Widget? statusLeading;
  final Widget? statusTrailing;
  final ValueListenable<String?>? externalPromptNotifier;
  final VoidCallback? onExternalPromptConsumed;
  final KbPackEngine? Function()? kbEngineProvider;

  @override
  Widget build(BuildContext context) => ChatPage(
        dbPath: AppPaths.databasePath,
        chatSettings: chatSettings,
        providerStore: providerStore,
        secretService: secrets,
        authService: auth,
        sessionStore: sessionStore,
        newChatSignal: newChatSignal,
        statusLeading: statusLeading,
        statusTrailing: statusTrailing,
        externalPromptNotifier: externalPromptNotifier,
        onExternalPromptConsumed: onExternalPromptConsumed,
        kbEngineProvider: kbEngineProvider,
      );
}

/// 记忆与加密知识包聚合工作台（L1/L2/L3 学习画像 + 本地商业知识包）。
class ShellMemoryKbHubPane extends StatefulWidget {
  const ShellMemoryKbHubPane({
    super.key,
    required this.learnerEngine,
    required this.kbController,
    this.auth,
    this.onRequestSignIn,
    this.statusLeading,
    this.statusTrailing,
  });

  final LearnerMemoryEngine learnerEngine;
  final KbPackController kbController;
  final AuthService? auth;
  final VoidCallback? onRequestSignIn;
  final Widget? statusLeading;
  final Widget? statusTrailing;

  @override
  State<ShellMemoryKbHubPane> createState() => _ShellMemoryKbHubPaneState();
}

class _ShellMemoryKbHubPaneState extends State<ShellMemoryKbHubPane> {
  int _tabIndex = 0;

  @override
  Widget build(BuildContext context) {
    final bool compact = widget.statusLeading != null;
    return Column(
      key: const Key('memory-kb-hub'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        WorkbenchHeader(
          title: CapabilityS.memoryKbTitle,
          leading: widget.statusLeading,
          trailing: widget.statusTrailing,
          height: compact ? kShellStatusRowHeight : 52,
          center: WorkbenchSegmentedTabs<int>(
            compact: compact,
            selected: _tabIndex,
            onSelected: (int next) => setState(() => _tabIndex = next),
            items: const <SegmentedTabItem<int>>[
              SegmentedTabItem<int>(
                value: 0,
                label: LearnerMemoryS.sectionProfileTitle,
                itemKey: Key('memory-hub-tab-learner'),
              ),
              SegmentedTabItem<int>(
                value: 1,
                label: KbPackS.sectionPacksTitle,
                itemKey: Key('memory-hub-tab-kb'),
              ),
            ],
          ),
        ),
        Expanded(
          child: _tabIndex == 0
              ? LearnerProfilePanel(engine: widget.learnerEngine)
              : (widget.auth != null
                  ? ListenableBuilder(
                      listenable: widget.auth!,
                      builder: (BuildContext context, _) => KbPackPanel(
                        controller: widget.kbController,
                        signedIn: widget.auth!.signedIn,
                        onRequestSignIn: widget.onRequestSignIn,
                      ),
                    )
                  : KbPackPanel(controller: widget.kbController)),
        ),
      ],
    );
  }
}

/// 校务入口（课表走原生解析页；其余入口走内嵌 WebView，Cookie 只留在本机，ADR-11）。
class ShellCampusPane extends StatelessWidget {
  const ShellCampusPane({
    super.key,
    required this.entry,
    this.statusLeading,
    this.statusTrailing,
  });

  final CampusEntry entry;

  /// t25 F4：手机档把汉堡/⚙ 并进校务页自己的页头（一行 44）。
  final Widget? statusLeading;
  final Widget? statusTrailing;

  /// 课表服务：进程内复用一个实例（核心库只加载一次）。
  static final TimetableService _service = TimetableService();

  /// 校务取数：WebView 版（Cookie 只留本机）。
  static final SchoolFetcher _fetcher = WebViewSchoolFetcher();

  @override
  Widget build(BuildContext context) {
    final Widget page;
    if (entry == CampusEntry.timetable) {
      page = TimetablePage(service: _service, fetcher: _fetcher);
    } else {
      page = CampusPortalWebViewPage(
        key: ValueKey<CampusEntry>(entry),
        entry: entry,
      );
    }
    if (statusLeading == null && statusTrailing == null) {
      return page;
    }
    final YunongTokens tokens = context.tokens;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(
          key: const Key('phone-campus-header'),
          height: kShellStatusRowHeight,
          child: Material(
            color: tokens.surface,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: <Widget>[
                  if (statusLeading != null) ...<Widget>[
                    statusLeading!,
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      entry.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context)
                          .textTheme
                          .titleSmall
                          ?.copyWith(color: tokens.ink),
                    ),
                  ),
                  if (statusTrailing != null) statusTrailing!,
                ],
              ),
            ),
          ),
        ),
        Expanded(child: page),
      ],
    );
  }
}
