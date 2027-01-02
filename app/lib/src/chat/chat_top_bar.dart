// 对话页顶栏（独立文件）：**只放核心操作**，其余入口收进二级菜单。
//
// 为什么单独拆出来：`chat_page.dart` 已 1000+ 行，顶栏与业务状态耦合，
// 在 900+ 行文件里做结构替换反复出问题（t62 的教训）。这里保持纯展示：
// 所有状态与回调都由 `ChatPage` 传入，本文件不引用业务服务。
//
// 窄窗约束（t63 硬指标）：480×900 不得溢出。
// 做法：
// 1. 通道切换用短标签（「直连」/「套餐」），SegmentedButton 紧凑；
// 2. 状态文字不占宽度：改成 24px 的 info 图标 + `Tooltip`（整句文案在悬浮里）；
// 3. Key/搜索/记忆/设置/账号 全部进 `PopupMenuButton`（固定 48px）。

import 'package:flutter/material.dart';

import '../core/debug_flags.dart';
import '../l10n/strings.dart';
import '../theme/yunong_tokens.dart';
import '../ui/workbench_chrome.dart';

/// 顶栏。
class ChatTopBar extends StatelessWidget {
  const ChatTopBar({
    super.key,
    required this.channel,
    required this.onChannelChanged,
    required this.statusLabel,
    required this.searchLabel,
    required this.keyLabel,
    required this.keyDegraded,
    required this.signedIn,
    required this.accountLabel,
    required this.onLocalSearch,
    required this.onMemory,
    required this.onDiagnostics,
    required this.onInfo,
    this.showDebugEntries,
    required this.onClearConversation,
    this.streaming = false,
    this.onNewChat,
    this.onHistory,
    this.leading,
    this.trailing,
    this.compact = false,
  });

  final String channel;
  final ValueChanged<String> onChannelChanged;

  /// 一行状态（就绪/正在生成/未就绪原因），放 tooltip 里。
  final String statusLabel;
  final String searchLabel;
  final String keyLabel;
  final bool keyDegraded;
  final bool signedIn;
  final String accountLabel;

  final VoidCallback onLocalSearch;
  final VoidCallback onMemory;

  /// 对话诊断（**始终可达**：不是只在失败时出现）
  final VoidCallback onDiagnostics;

  /// t153：是否显示诊断入口（null = 跟随构建模式：debug 显示、release 隐藏）。
  final bool? showDebugEntries;

  /// t153：诊断入口是否显示（null = 跟随构建模式）。
  bool get _showDebug => showDebugEntries ?? DebugFlags.showDebugEntries;

  /// t132：ⓘ 按钮 —— 显示状态 / 联网搜索来源 / Key 状态（原横幅内容收进来）。
  final VoidCallback onInfo;

  /// 清空当前对话历史（t112：二次确认在页面里做）
  final VoidCallback onClearConversation;

  /// 流式生成中（驱动 StatusPill 呼吸状态圆点）。
  final bool streaming;

  /// 开启新对话回调（可选）。
  final VoidCallback? onNewChat;

  /// 打开历史会话面板回调（可选）。
  final VoidCallback? onHistory;

  /// t25 F4/F6：手机档把汉堡/设置按钮并入这一行（不再额外一条 _PhoneAppBar）。
  final Widget? leading;
  final Widget? trailing;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return _buildBar(context, theme);
  }

  Widget _buildBar(BuildContext context, ThemeData theme) {
    final YunongTokens t = context.tokens;
    final bool isReadyOrStreaming =
        statusLabel == ChatS.statusReady || statusLabel == ChatS.statusStreaming;
    final StatusTone pillTone =
        (keyDegraded || !isReadyOrStreaming) ? StatusTone.warning : StatusTone.accent;
    final double barHeight = compact ? kCompactStatusHeight : 48;

    final double iconBtnSize = compact ? 36 : 34;
    final double menuBtnSize = compact ? 36 : 36;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: t.canvas,
        border: Border(bottom: BorderSide(color: t.hairline, width: t.borderWidth)),
      ),
      child: SizedBox(
        height: barHeight,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 16),
          child: Row(
            children: <Widget>[
              // t25 F4：手机档的汉堡直接在这一行里（左侧）。
              if (leading != null) ...<Widget>[leading!, const SizedBox(width: 4)],
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: StatusPill(
                    label: statusLabel,
                    tone: pillTone,
                    pulsing: streaming,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (onNewChat != null) ...<Widget>[
                IconButton(
                  key: const Key('chat-new-session'),
                  tooltip: SessionS.newChat,
                  onPressed: onNewChat,
                  iconSize: 18,
                  padding: EdgeInsets.zero,
                  constraints: BoxConstraints.tightFor(
                    width: iconBtnSize,
                    height: iconBtnSize,
                  ),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(Icons.add_comment_outlined, color: t.inkSoft),
                ),
                const SizedBox(width: 2),
              ],
              if (onHistory != null) ...<Widget>[
                IconButton(
                  key: const Key('chat-history-button'),
                  tooltip: SessionS.historyTooltip,
                  onPressed: onHistory,
                  iconSize: 19,
                  padding: EdgeInsets.zero,
                  constraints: BoxConstraints.tightFor(
                    width: iconBtnSize,
                    height: iconBtnSize,
                  ),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(Icons.history, color: t.inkSoft),
                ),
                const SizedBox(width: 2),
              ],
              // t25 F6：手机档的 ⚙ 设置快捷入口（与 ⓘ/⋮ 同排）。
              if (trailing != null) ...<Widget>[trailing!, const SizedBox(width: 2)],
              // t132：搜索/Key/状态信息统一收进 ⓘ（不再占一整条横幅）。
              IconButton(
                key: const Key('chat-info'),
                tooltip: ChatS.statusTooltip,
                onPressed: onInfo,
                iconSize: 19,
                padding: EdgeInsets.zero,
                constraints: BoxConstraints.tightFor(
                  width: iconBtnSize,
                  height: iconBtnSize,
                ),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: Icon(
                  keyDegraded ? Icons.warning_amber_outlined : Icons.info_outline,
                  color: keyDegraded ? t.warnFg : t.inkSoft,
                ),
              ),
              const SizedBox(width: 2),
              SizedBox(
                width: menuBtnSize,
                height: menuBtnSize,
                child: PopupMenuButton<String>(
                  key: const Key('chat-menu'),
                  tooltip: ChatS.more,
                  icon: Icon(Icons.more_vert, size: 19, color: t.inkSoft),
                  padding: EdgeInsets.zero,
                  onSelected: (String value) {
                    switch (value) {
                      case 'local':
                        onLocalSearch();
                      case 'memory':
                        onMemory();
                      case 'diagnostics':
                        onDiagnostics();
                      case 'clear':
                        onClearConversation();
                    }
                  },
                  itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                    const PopupMenuItem<String>(value: 'local', child: Text(ChatS.menuLocalSearch)),
                    const PopupMenuItem<String>(value: 'memory', child: Text(ChatS.menuMemory)),
                    // t153：诊断入口在 **release 构建里隐藏**（调试用途），代码保留。
                    if (_showDebug)
                      const PopupMenuItem<String>(
                          value: 'diagnostics', child: Text(ChatS.menuDiagnostics)),
                    const PopupMenuDivider(),
                    const PopupMenuItem<String>(value: 'clear', child: Text(ChatS.menuClear)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// d1 §3.1：手机状态行 44dp（含安全区外的这一行本身）。
  static const double kCompactStatusHeight = 44;
}
