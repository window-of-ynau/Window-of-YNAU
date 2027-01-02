import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../campus/campus_entries.dart';
import '../capabilities/capability_registry.dart';
import '../core/auth_service.dart';
import '../l10n/learning_strings.dart';
import '../l10n/strings.dart';
import '../theme/yunong_tokens.dart';
import 'shell_nav_target.dart';

/// 手机档全高覆盖抽屉（#90 方案 A）：宽 `min(320, w−56)`、行高 44、选中 `surfaceAlt` + 强调底色。
///
/// 结构照 `design/android-adaptive-nav.md` §2：品牌行 44 + 分组标签 + 导航项 + 底部设置。
class ShellCoverDrawer extends StatelessWidget {
  const ShellCoverDrawer({
    super.key,
    required this.appName,
    required this.selected,
    required this.workbenchCapabilities,
    required this.entries,
    required this.auth,
    required this.onSelect,
    required this.onOpenAccount,
    required this.onOpenSettings,
  });

  final String appName;
  final ShellNavTarget selected;
  final List<CapabilityDescriptor> workbenchCapabilities;
  final List<CampusEntry> entries;
  final AuthService? auth;
  final ValueChanged<ShellNavTarget> onSelect;
  final VoidCallback onOpenAccount;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    final double screenWidth = MediaQuery.sizeOf(context).width;
    final double drawerWidth = math.min(320, screenWidth - 56).toDouble();
    return Drawer(
      key: const Key('nav-drawer'),
      width: drawerWidth,
      backgroundColor: tokens.surface,
      // 「整块侧壁」：直角，不要 M3 默认的圆角（会显得像浮起的面板）。
      shape: const RoundedRectangleBorder(),
      child: SafeArea(
        top: true,
        bottom: true,
        left: false,
        right: false,
        child: Builder(builder: (BuildContext ctx) {
          void close() => Scaffold.of(ctx).closeDrawer();
          return DecoratedBox(
            decoration: BoxDecoration(
              border: Border(right: BorderSide(color: tokens.hairline)),
            ),
            child: Column(
              children: <Widget>[
                SizedBox(
                  height: kShellStatusRowHeight,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 16, right: 8),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            appName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                  color: tokens.ink,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                        IconButton(
                          key: const Key('nav-drawer-close'),
                          tooltip: UiS.closeNavMenu,
                          iconSize: 20,
                          onPressed: close,
                          icon: Icon(Icons.close, color: tokens.inkSoft),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.zero,
                    children: <Widget>[
                      _drawerSectionLabel(
                        ctx,
                        tokens,
                        ShellS.drawerSectionFeatures,
                      ),
                      _drawerRow(
                        context,
                        tokens,
                        rowKey: const Key('drawer-item-chat'),
                        icon: Icons.chat_bubble_outline,
                        label: UiS.navChat,
                        selected: selected.kind == ShellNavTargetKind.chat,
                        onTap: () {
                          onSelect(const ShellNavTarget.chat());
                          close();
                        },
                      ),
                      if (workbenchCapabilities.isNotEmpty) ...<Widget>[
                        _drawerSectionLabel(
                          ctx,
                          tokens,
                          CapabilityS.categoryLearning,
                        ),
                        for (final CapabilityDescriptor cap
                            in workbenchCapabilities)
                          _drawerRow(
                            context,
                            tokens,
                            rowKey: shellCapabilityNavKey(cap.id),
                            icon: cap.icon,
                            label: cap.title,
                            selected:
                                selected == ShellNavTarget.capability(cap.id),
                            onTap: () {
                              onSelect(ShellNavTarget.capability(cap.id));
                              close();
                            },
                          ),
                      ],
                      if (entries.isNotEmpty) ...<Widget>[
                        _drawerSectionLabel(
                          ctx,
                          tokens,
                          ShellS.drawerSectionCampusCount(entries.length),
                        ),
                        for (final CampusEntry entry in entries)
                          _drawerRow(
                            context,
                            tokens,
                            rowKey: Key('drawer-item-${entry.name}'),
                            icon: entry.icon,
                            label: entry.label,
                            selected: selected == ShellNavTarget.campus(entry),
                            onTap: () {
                              onSelect(ShellNavTarget.campus(entry));
                              close();
                            },
                          ),
                      ],
                    ],
                  ),
                ),
                if (auth != null)
                  ListenableBuilder(
                    listenable: auth!,
                    builder: (BuildContext context, Widget? _) {
                      final bool signedIn = auth!.signedIn;
                      final String email = auth!.maskedEmail;
                      final String label = signedIn
                          ? (email.isNotEmpty ? email : AuthS.sidebarSignedIn)
                          : AuthS.sidebarGuestTitle;
                      return _drawerAccountRow(
                        context,
                        tokens,
                        signedIn: signedIn,
                        email: email,
                        label: label,
                        onTap: () {
                          close();
                          if (signedIn) {
                            onOpenSettings();
                          } else {
                            onOpenAccount();
                          }
                        },
                      );
                    },
                  ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: _drawerRow(
                    context,
                    tokens,
                    rowKey: const Key('drawer-item-settings'),
                    icon: Icons.settings_outlined,
                    label: UiS.navSettings,
                    selected: false,
                    onTap: () {
                      close();
                      onOpenSettings();
                    },
                  ),
                ),
              ],
            ),
          );
        }),
      ),
    );
  }

  Widget _drawerAccountRow(
    BuildContext context,
    YunongTokens tokens, {
    required bool signedIn,
    required String email,
    required String label,
    required VoidCallback onTap,
  }) {
    final BorderRadius pillRadius = BorderRadius.circular(10);
    final String initial =
        email.isNotEmpty ? email.substring(0, 1).toUpperCase() : 'U';
    return Semantics(
      button: true,
      label: label,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: SizedBox(
          height: 44,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              key: const Key('drawer-item-account'),
              borderRadius: pillRadius,
              onTap: onTap,
              child: Row(
                children: <Widget>[
                  const SizedBox(width: 10),
                  if (signedIn)
                    Container(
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
                  else
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Icon(
                        Icons.person_outline,
                        size: 20,
                        color: tokens.inkSoft,
                      ),
                    ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        color: signedIn ? tokens.ink : tokens.inkSoft,
                        fontWeight:
                            signedIn ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _drawerSectionLabel(
    BuildContext context,
    YunongTokens tokens,
    String text,
  ) =>
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 16, 4),
        child: Text(
          text,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: tokens.inkFaint,
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.9,
              ),
        ),
      );

  Widget _drawerRow(
    BuildContext context,
    YunongTokens tokens, {
    Key? rowKey,
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final BorderRadius pillRadius = BorderRadius.circular(10);
    return Semantics(
      selected: selected,
      button: true,
      label: label,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: AnimatedContainer(
          duration: tokens.fast,
          curve: tokens.ease,
          height: 44,
          decoration: BoxDecoration(
            color: selected ? tokens.accentWash : Colors.transparent,
            borderRadius: pillRadius,
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              key: rowKey,
              borderRadius: pillRadius,
              onTap: onTap,
              child: Row(
                children: <Widget>[
                  const SizedBox(width: 12),
                  Icon(
                    icon,
                    size: 20,
                    color: selected ? tokens.accent : tokens.inkSoft,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        color: selected ? tokens.ink : tokens.inkSoft,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
