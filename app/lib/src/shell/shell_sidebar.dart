import 'package:flutter/material.dart';

import '../campus/campus_entries.dart';
import '../capabilities/capability_registry.dart';
import '../core/auth_service.dart';
import '../l10n/learning_strings.dart';
import '../l10n/strings.dart';
import '../theme/yunong_tokens.dart';
import 'shell_nav_target.dart';

/// 64dp 图标列里的 40×40 按钮（汉堡 / 侧栏项共用同一条竖线，中心 x=32）。
class ShellIconColumnButton extends StatelessWidget {
  const ShellIconColumnButton({
    super.key,
    this.buttonKey,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final Key? buttonKey;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    // 64 列里居中放 40×40 按钮 → 图标中心 x = 32。
    return SizedBox(
      width: kShellIconColumn,
      height: 40,
      child: Center(
        child: SizedBox(
          width: 40,
          height: 40,
          child: IconButton(
            key: buttonKey,
            padding: EdgeInsets.zero,
            iconSize: 20,
            constraints: const BoxConstraints.tightFor(width: 40, height: 40),
            style: IconButton.styleFrom(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            tooltip: tooltip,
            onPressed: onTap,
            icon: Icon(icon, color: tokens.inkSoft),
          ),
        ),
      ),
    );
  }
}

class ShellSidebar extends StatelessWidget {
  const ShellSidebar({
    super.key,
    required this.collapsed,
    required this.narrow,
    required this.selected,
    required this.workbenchCapabilities,
    required this.entries,
    required this.auth,
    required this.onSelect,
    required this.onToggle,
    required this.onOpenAccount,
    required this.onOpenSettings,
  });

  final bool collapsed;

  /// 平板（600–839）：恒定 rail，不需要文字区。
  final bool narrow;

  final ShellNavTarget selected;
  final List<CapabilityDescriptor> workbenchCapabilities;
  final List<CampusEntry> entries;
  final AuthService? auth;
  final ValueChanged<ShellNavTarget> onSelect;
  final VoidCallback onToggle;
  final VoidCallback onOpenAccount;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final bool railOnly = narrow || collapsed;

    return SizedBox(
      key: const Key('app-sidebar'),
      width: double.infinity,
      child: ClipRect(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // t123：侧栏头部不再重复应用名，也不再放第二个「<」——顶栏汉堡就是唯一的折叠开关。
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(top: 4),
                children: <Widget>[
                  ShellDrawerSectionLabel(
                    text: UiS.navSectionMain,
                    visible: !railOnly,
                  ),
                  ShellSidebarItem(
                    collapsed: railOnly,
                    icon: Icons.chat_bubble_outline,
                    label: UiS.navChat,
                    selected: selected.kind == ShellNavTargetKind.chat,
                    onTap: () => onSelect(const ShellNavTarget.chat()),
                  ),
                  if (workbenchCapabilities.isNotEmpty) ...<Widget>[
                    ShellDrawerSectionLabel(
                      text: CapabilityS.categoryLearning,
                      visible: !railOnly,
                    ),
                    for (final CapabilityDescriptor cap in workbenchCapabilities)
                      ShellSidebarItem(
                        buttonKey: shellCapabilityNavKey(cap.id),
                        collapsed: railOnly,
                        icon: cap.icon,
                        label: cap.title,
                        selected:
                            selected == ShellNavTarget.capability(cap.id),
                        onTap: () =>
                            onSelect(ShellNavTarget.capability(cap.id)),
                      ),
                  ],
                  if (entries.isNotEmpty) ...<Widget>[
                    ShellDrawerSectionLabel(
                      text: UiS.navSectionCampusCount(entries.length),
                      visible: !railOnly,
                    ),
                    for (final CampusEntry entry in entries)
                      ShellSidebarItem(
                        collapsed: railOnly,
                        icon: entry.icon,
                        label: entry.label,
                        selected: selected == ShellNavTarget.campus(entry),
                        onTap: () => onSelect(ShellNavTarget.campus(entry)),
                      ),
                  ],
                ],
              ),
            ),
            if (auth != null)
              ListenableBuilder(
                listenable: auth!,
                builder: (BuildContext context, Widget? _) =>
                    ShellSidebarAccountItem(
                  collapsed: railOnly,
                  auth: auth!,
                  onOpenAccount: onOpenAccount,
                  onOpenSettings: onOpenSettings,
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: ShellSidebarItem(
                buttonKey: const Key('sidebar-settings'),
                collapsed: railOnly,
                icon: Icons.settings_outlined,
                label: UiS.navSettings,
                selected: false,
                onTap: onOpenSettings,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 侧栏自有账号入口（双轨解耦：未登录呼出登录/注册弹层，已登录展示头像与打码邮箱并跳设置页）。
class ShellSidebarAccountItem extends StatelessWidget {
  const ShellSidebarAccountItem({
    super.key,
    required this.collapsed,
    required this.auth,
    required this.onOpenAccount,
    required this.onOpenSettings,
  });

  final bool collapsed;
  final AuthService auth;
  final VoidCallback onOpenAccount;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    final bool signedIn = auth.signedIn;
    final String email = auth.maskedEmail;
    final String initial =
        email.isNotEmpty ? email.substring(0, 1).toUpperCase() : 'U';
    final String title = signedIn
        ? (email.isNotEmpty ? email : AuthS.sidebarSignedIn)
        : AuthS.sidebarGuestTitle;
    final String? subtitle = signedIn
        ? (auth.profile?.planActive == true
            ? AuthS.sidebarPlanActive
            : AuthS.sidebarSignedIn)
        : null;
    final VoidCallback onTap = signedIn ? onOpenSettings : onOpenAccount;
    final BorderRadius pillRadius = BorderRadius.circular(10);

    final Widget iconWidget = signedIn
        ? Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: tokens.accentWash,
              shape: BoxShape.circle,
              border: Border.all(
                color: tokens.accent.withValues(alpha: 0.35),
                width: 1,
              ),
            ),
            child: Text(
              initial,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: tokens.accent,
                height: 1.0,
              ),
            ),
          )
        : Icon(Icons.person_outline, color: tokens.inkSoft);

    final Widget button = SizedBox(
      width: 40,
      height: 40,
      child: IconButton(
        key: const Key('sidebar-account'),
        padding: EdgeInsets.zero,
        iconSize: 20,
        constraints: const BoxConstraints.tightFor(width: 40, height: 40),
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          hoverColor: Colors.transparent,
          highlightColor: Colors.transparent,
        ),
        tooltip: title,
        onPressed: onTap,
        icon: iconWidget,
      ),
    );

    final Widget leadingIconArea = SizedBox(
      width: 48,
      height: 40,
      child: Center(child: button),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: pillRadius,
          child: SizedBox(
            height: 40,
            child: Row(
              children: <Widget>[
                leadingIconArea,
                Expanded(
                  child: ClipRect(
                    child: AnimatedOpacity(
                      opacity: collapsed ? 0.0 : 1.0,
                      duration: const Duration(milliseconds: 140),
                      curve: Curves.easeOutCubic,
                      child: ExcludeSemantics(
                        excluding: collapsed,
                        child: OverflowBox(
                          alignment: Alignment.centerLeft,
                          minWidth: 0,
                          maxWidth: kShellSidebarWidth - 64,
                          minHeight: 0,
                          maxHeight: 40,
                          child: Padding(
                            padding: const EdgeInsets.only(left: 4, right: 10),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodyMedium
                                        ?.copyWith(
                                          color: signedIn
                                              ? tokens.ink
                                              : tokens.inkSoft,
                                          fontWeight: signedIn
                                              ? FontWeight.w600
                                              : FontWeight.w500,
                                          height: 1.2,
                                        ),
                                  ),
                                  if (subtitle != null)
                                    Text(
                                      subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: auth.profile?.planActive == true
                                            ? tokens.accent
                                            : tokens.inkSoft,
                                        height: 1.2,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 侧栏的一项：圆角内嵌胶囊（140ms 微反馈），展开与折叠均保持图标中心在 x = 32。
class ShellSidebarItem extends StatelessWidget {
  const ShellSidebarItem({
    super.key,
    this.buttonKey,
    required this.collapsed,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final bool collapsed;

  /// 验收用：把 key 打在图标按钮上，`getCenter().dx` 才是图标中心（x=32）。
  final Key? buttonKey;

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    final Color iconColor = selected ? tokens.accent : tokens.inkSoft;
    final BorderRadius pillRadius = BorderRadius.circular(10);

    final Widget button = SizedBox(
      width: 40,
      height: 40,
      child: IconButton(
        key: buttonKey,
        padding: EdgeInsets.zero,
        iconSize: 20,
        constraints: const BoxConstraints.tightFor(width: 40, height: 40),
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          hoverColor: Colors.transparent,
          highlightColor: Colors.transparent,
        ),
        tooltip: label,
        onPressed: onTap,
        isSelected: selected,
        icon: Icon(icon, color: iconColor),
      ),
    );

    // 外边距 horizontal: 8，内层 leading 宽 48 → 8 + 24 = 32（展开/折叠严格像素对齐 x=32）。
    final Widget leadingIconArea = SizedBox(
      width: 48,
      height: 40,
      child: Center(child: button),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: AnimatedContainer(
        duration: tokens.fast,
        curve: tokens.ease,
        decoration: BoxDecoration(
          color: selected ? tokens.accentWash : Colors.transparent,
          borderRadius: pillRadius,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: pillRadius,
            child: SizedBox(
              height: 40,
              child: Row(
                children: <Widget>[
                  leadingIconArea,
                  Expanded(
                    child: ClipRect(
                      child: AnimatedOpacity(
                        opacity: collapsed ? 0.0 : 1.0,
                        duration: const Duration(milliseconds: 140),
                        curve: Curves.easeOutCubic,
                        child: ExcludeSemantics(
                          excluding: collapsed,
                          child: OverflowBox(
                            alignment: Alignment.centerLeft,
                            minWidth: 0,
                            maxWidth: kShellSidebarWidth - 64,
                            minHeight: 0,
                            maxHeight: 40,
                            child: Padding(
                              padding: const EdgeInsets.only(left: 4, right: 10),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodyMedium
                                      ?.copyWith(
                                        color: selected
                                            ? tokens.ink
                                            : tokens.inkSoft,
                                        fontWeight: selected
                                            ? FontWeight.w600
                                            : FontWeight.w500,
                                      ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class ShellDrawerSectionLabel extends StatelessWidget {
  const ShellDrawerSectionLabel({
    super.key,
    required this.text,
    this.visible = true,
  });

  final String text;
  final bool visible;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return ClipRect(
      child: AnimatedAlign(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topLeft,
        heightFactor: visible ? 1.0 : 0.0,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 130),
          curve: Curves.easeOutCubic,
          opacity: visible ? 1.0 : 0.0,
          child: ExcludeSemantics(
            excluding: !visible,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 16, 4),
              child: Text(
                text,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.clip,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: t.inkFaint,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.9,
                    ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// t25 F4/F6：手机档的状态行按钮（汉堡 / ⚙），由 HomeShell 注入各 pane 已有顶栏。
/// 它们自身不是一行，只是 44×44 的按钮，避免「两条顶栏」白吃竖向空间。
class ShellPhoneMenuButton extends StatelessWidget {
  const ShellPhoneMenuButton({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 44,
        height: 44,
        child: IconButton(
          key: const Key('sidebar-toggle'),
          padding: EdgeInsets.zero,
          iconSize: 20,
          constraints: const BoxConstraints.tightFor(width: 44, height: 44),
          tooltip: UiS.openNavMenu,
          onPressed: onTap,
          icon: Icon(Icons.menu, color: context.tokens.inkSoft),
        ),
      );
}

class ShellPhoneSettingsButton extends StatelessWidget {
  const ShellPhoneSettingsButton({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 44,
        height: 44,
        child: IconButton(
          key: const Key('phone-settings'),
          padding: EdgeInsets.zero,
          iconSize: 20,
          constraints: const BoxConstraints.tightFor(width: 44, height: 44),
          tooltip: UiS.navSettings,
          onPressed: onTap,
          icon: Icon(Icons.settings_outlined, color: context.tokens.inkSoft),
        ),
      );
}
