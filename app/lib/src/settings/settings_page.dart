// v2 设置页：居中呼吸感内容列 + 扁平分组 + 跟随系统/浅色/深色外观切换。
//
// 交互约定：
// - 点外观模式 / 主题预览卡 = 立即生效（零重启、缓存 ThemeData）；
// - 所有颜色/圆角/字阶均来自 `context.tokens`；
// - 所有可见文案均来自 `lib/src/l10n/strings.dart`。

import 'package:flutter/material.dart';

import '../campus/session_clear.dart';
import '../chat/chat_settings_section.dart';
import '../core/app_paths.dart';
import '../core/auth_service.dart';
import '../core/build_info.dart';
import '../core/core_status.dart';
import '../core/provider_store.dart';
import '../core/secret_service.dart';
import '../l10n/strings.dart';
import '../theme/theme_controller.dart';
import '../theme/themes.dart';
import '../theme/yunong_tokens.dart';
import '../ui/account_auth_dialog.dart';
import '../ui/motion.dart';
import '../ui/workbench_chrome.dart';
import 'provider_card.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.controller,
    this.settingsStore,
    this.chatSettings,
    this.authService,
    this.secretService,
    this.providerStore,
    this.keyValidator,
    this.onKeySaved,
    this.sessionClearService = const CampusSessionClearService(),
    this.version = '2.0.0',
  });

  /// 主题控制器（设置页改外观/主题立即生效）。
  final ThemeController controller;

  /// 设置持久化存储（用于持久化云端服务地址等账号设置）。
  final SettingsStore? settingsStore;

  /// 对话设置的共享状态源（与对话页同一实例）：本页改了对话页立即生效。
  final ChatSettingsController? chatSettings;

  /// 账号能力。
  final AuthService? authService;

  /// Key 能力。
  final SecretService? secretService;

  /// 供应商列表（没传就建一个内存版，测试/无核心时也能渲染）。
  final ProviderStore? providerStore;

  static final ProviderStore _fallbackProviders = ProviderStore();
  final Future<String?> Function(String apiKey)? keyValidator;
  final void Function(SecretStatus status)? onKeySaved;

  /// security M3：清除校务会话的服务（测试可注入带假 Cookie 回调的实例）。
  final CampusSessionClearService sessionClearService;

  final String version;

  Future<void> _openAccountAuth(BuildContext context, AuthService auth) async {
    final bool ok = await showAccountAuthDialog(
      context: context,
      authService: auth,
      settingsStore: settingsStore,
    );
    if (ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text(AuthS.signedInToast)),
      );
    }
  }

  Future<void> _confirmSignOut(BuildContext context, AuthService auth) async {
    final YunongTokens t = context.tokens;
    final bool? confirmed = await showSmoothDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        key: const Key('settings-signout-dialog'),
        backgroundColor: t.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(t.radiusL),
          side: BorderSide(color: t.hairline, width: t.borderWidth),
        ),
        title: const Text(AuthS.signOutConfirmTitle),
        content: const Text(AuthS.signOutConfirmBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text(SettingsS.cancel),
          ),
          FilledButton(
            key: const Key('settings-signout-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(AuthS.actionSignOut),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      return;
    }
    await auth.signOut();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text(AuthS.signedOutToast)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final Listenable listenable = authService == null
        ? controller
        : Listenable.merge(<Listenable>[controller, authService!]);

    return ListenableBuilder(
      listenable: listenable,
      builder: (BuildContext context, Widget? _) {
        final YunongTokens t = context.tokens;
        final ThemeData theme = Theme.of(context);
        final AuthService? auth = authService;
        final bool cloudSignedIn = auth?.signedIn ?? false;
        final AccountProfile? profile = auth?.profile;
        final bool planActive = cloudSignedIn && (profile?.planActive ?? false);
        final String cloudSubtitle = cloudSignedIn
            ? (planActive && profile!.planCode.isNotEmpty
                ? '${SettingsS.cloudAccountSignedInPrefix}${auth!.maskedEmail} · ${profile.planCode}'
                : '${SettingsS.cloudAccountSignedInPrefix}${auth!.maskedEmail}')
            : SettingsS.cloudAccountSignedOut;
        final StatusPill accountPill = StatusPill(
          label: planActive
              ? AuthS.sidebarPlanActive
              : (cloudSignedIn
                  ? SettingsS.statusSignedIn
                  : SettingsS.statusSignedOut),
          tone: cloudSignedIn ? StatusTone.accent : StatusTone.neutral,
        );

        return Scaffold(
          body: SafeArea(
            bottom: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                WorkbenchHeader(
                  title: SettingsS.pageTitle,
                  leading: Navigator.canPop(context)
                      ? BackButton(color: t.inkSoft)
                      : null,
                ),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.only(bottom: 36),
                    child: CenteredContentColumn(
                      maxWidth: 780,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          // 1. 模型供应商
                          SurfaceSection(
                            title: SettingsS.groupProviders,
                            padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
                            margin: const EdgeInsets.only(bottom: 16),
                            child: ProviderCard(
                              store: providerStore ?? _fallbackProviders,
                              secrets: secretService,
                            ),
                          ),

                          // 2. 账号与会话（双轨解耦：本机校务会话 vs 自有云端账号）
                          SurfaceSection(
                            title: SettingsS.groupAccount,
                            padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
                            margin: const EdgeInsets.only(bottom: 16),
                            child: Column(
                              children: <Widget>[
                                _CampusSessionRow(service: sessionClearService),
                                Divider(
                                  height: t.borderWidth,
                                  thickness: t.borderWidth,
                                  color: t.hairline,
                                ),
                                _Row(
                                  icon: Icons.cloud_outlined,
                                  title: SettingsS.cloudAccountTitle,
                                  titleBadge: accountPill,
                                  subtitle: cloudSubtitle,
                                  trailing: auth == null
                                      ? null
                                      : (cloudSignedIn
                                          ? TextButton(
                                              key: const Key(
                                                  'settings-account-signout'),
                                              onPressed: () =>
                                                  _confirmSignOut(context, auth),
                                              child: const Text(
                                                  AuthS.actionSignOut),
                                            )
                                          : OutlinedButton(
                                              key: const Key(
                                                  'settings-account-login'),
                                              onPressed: () =>
                                                  _openAccountAuth(context, auth),
                                              child: const Text(
                                                  AuthS.actionSignInOrRegister),
                                            )),
                                ),
                              ],
                            ),
                          ),

                          // 3. 外观与主题
                          SurfaceSection(
                            title: SettingsS.groupAppearance,
                            padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
                            margin: const EdgeInsets.only(bottom: 16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: <Widget>[
                                // 3a. 外观模式（跟随系统 / 浅色 / 深色）
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: <Widget>[
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text(
                                            ThemeS.modeSectionTitle,
                                            style: theme.textTheme.bodyLarge
                                                ?.copyWith(
                                              fontWeight: FontWeight.w500,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            ThemeS.modeSectionSubtitle,
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                              color: t.inkSoft,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 12),
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: WorkbenchSegmentedTabs<ThemeMode>(
                                    selected: controller.themeMode,
                                    onSelected: controller.setThemeMode,
                                    items: const <SegmentedTabItem<ThemeMode>>[
                                      SegmentedTabItem<ThemeMode>(
                                        value: ThemeMode.system,
                                        label: ThemeS.modeSystem,
                                        icon: Icons.brightness_auto_outlined,
                                        itemKey: Key('theme-mode-system'),
                                      ),
                                      SegmentedTabItem<ThemeMode>(
                                        value: ThemeMode.light,
                                        label: ThemeS.modeLight,
                                        icon: Icons.light_mode_outlined,
                                        itemKey: Key('theme-mode-light'),
                                      ),
                                      SegmentedTabItem<ThemeMode>(
                                        value: ThemeMode.dark,
                                        label: ThemeS.modeDark,
                                        icon: Icons.dark_mode_outlined,
                                        itemKey: Key('theme-mode-dark'),
                                      ),
                                    ],
                                  ),
                                ),
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 16),
                                  child: Divider(
                                    height: t.borderWidth,
                                    thickness: t.borderWidth,
                                    color: t.hairline,
                                  ),
                                ),

                                // 3b. 色彩主题（等宽三列响应式微缩工作台预览卡）
                                Text(
                                  ThemeS.themeSectionTitle,
                                  style: theme.textTheme.bodyLarge?.copyWith(
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  ThemeS.themeSectionSubtitle,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: t.inkSoft,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                LayoutBuilder(
                                  builder: (
                                    BuildContext context,
                                    BoxConstraints constraints,
                                  ) {
                                    if (constraints.maxWidth >= 520) {
                                      return Row(
                                        key: const Key(
                                            'settings-theme-grid-row'),
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          for (int i = 0;
                                              i < AppThemeId.values.length;
                                              i++) ...<Widget>[
                                            if (i > 0)
                                              const SizedBox(width: 12),
                                            Expanded(
                                              child: _ThemeCard(
                                                id: AppThemeId.values[i],
                                                selected: controller.themeId ==
                                                    AppThemeId.values[i],
                                                onTap: () => controller.select(
                                                  AppThemeId.values[i],
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      );
                                    }
                                    return Column(
                                      key: const Key(
                                          'settings-theme-grid-column'),
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: <Widget>[
                                        for (int i = 0;
                                            i < AppThemeId.values.length;
                                            i++) ...<Widget>[
                                          if (i > 0)
                                            const SizedBox(height: 10),
                                          _ThemeCard(
                                            id: AppThemeId.values[i],
                                            selected: controller.themeId ==
                                                AppThemeId.values[i],
                                            onTap: () => controller.select(
                                              AppThemeId.values[i],
                                            ),
                                          ),
                                        ],
                                      ],
                                    );
                                  },
                                ),

                                // 3c. 背景模糊：仅在「深海夜幕」下显示，默认主题零死行噪音
                                if (controller.themeId ==
                                    AppThemeId.deepGlass) ...<Widget>[
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      top: 16,
                                      bottom: 4,
                                    ),
                                    child: Divider(
                                      height: t.borderWidth,
                                      thickness: t.borderWidth,
                                      color: t.hairline,
                                    ),
                                  ),
                                  _Row(
                                    key: const Key('settings-glass-row'),
                                    icon: Icons.blur_on_outlined,
                                    title: SettingsS.glassTitle,
                                    subtitle: SettingsS.glassEnabledSub,
                                    trailing: DropdownButton<GlassMode>(
                                      value: controller.glassMode,
                                      underline: const SizedBox.shrink(),
                                      borderRadius:
                                          BorderRadius.circular(t.radiusS),
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(color: t.ink),
                                      items: <DropdownMenuItem<GlassMode>>[
                                        for (final GlassMode mode
                                            in GlassMode.values)
                                          DropdownMenuItem<GlassMode>(
                                            value: mode,
                                            child: Text(mode.label),
                                          ),
                                      ],
                                      onChanged: (GlassMode? mode) {
                                        if (mode != null) {
                                          controller.setGlassMode(mode);
                                        }
                                      },
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),

                          // 4. 隐私与数据
                          SurfaceSection(
                            title: SettingsS.groupPrivacy,
                            padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
                            margin: const EdgeInsets.only(bottom: 16),
                            child: Column(
                              children: <Widget>[
                                _Row(
                                  icon: Icons.cookie_outlined,
                                  title: SettingsS.privacyCookieTitle,
                                  subtitle: SettingsS.privacyCookieSub,
                                  trailing: Icon(
                                    Icons.verified_outlined,
                                    size: 18,
                                    color: t.inkFaint,
                                  ),
                                ),
                                Divider(
                                  height: t.borderWidth,
                                  thickness: t.borderWidth,
                                  color: t.hairline,
                                ),
                                _Row(
                                  icon: Icons.storage_outlined,
                                  title: SettingsS.privacyDbTitle,
                                  subtitle: SettingsS.privacyDbSub,
                                  trailing: Icon(
                                    Icons.verified_outlined,
                                    size: 18,
                                    color: t.inkFaint,
                                  ),
                                ),
                              ],
                            ),
                          ),

                          // 5. 关于
                          SurfaceSection(
                            title: SettingsS.groupAbout,
                            padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
                            child: Column(
                              children: <Widget>[
                                Builder(
                                  builder: (BuildContext context) {
                                    final CoreStatus coreStatus =
                                        CoreStatus.latest ??
                                            const CoreStatus.pureDart();
                                    return _Row(
                                      key: const Key('settings-core-status'),
                                      icon: coreStatus.ok
                                          ? Icons.memory_outlined
                                          : Icons.report_gmailerrorred_outlined,
                                      title: SettingsS.coreStatusTitle,
                                      subtitle: coreStatus.label.replaceFirst(
                                        SettingsS.coreStatusPrefix,
                                        '',
                                      ),
                                    );
                                  },
                                ),
                                Divider(
                                  height: t.borderWidth,
                                  thickness: t.borderWidth,
                                  color: t.hairline,
                                ),
                                _Row(
                                  key: const Key('settings-data-dir'),
                                  icon: Icons.folder_outlined,
                                  title: SettingsS.dataDirTitle,
                                  subtitle: AppPaths.isOverridden
                                      ? SettingsS.dataDirOverrideSubtitle(
                                          AppPaths.dataDir,
                                          AppPaths.overrideSource.label,
                                        )
                                      : SettingsS.dataDirDefaultSubtitle(
                                          AppPaths.dataDir,
                                        ),
                                ),
                                if (AppPaths.isOverridden) ...<Widget>[
                                  Divider(
                                    height: t.borderWidth,
                                    thickness: t.borderWidth,
                                    color: t.hairline,
                                  ),
                                  _Row(
                                    key: const Key('settings-portable-mode'),
                                    icon: Icons.luggage_outlined,
                                    title: SettingsS.portableModeTitle,
                                    subtitle: SettingsS.portableModeSubtitle(
                                      AppPaths.dataDir,
                                    ),
                                  ),
                                ],
                                Divider(
                                  height: t.borderWidth,
                                  thickness: t.borderWidth,
                                  color: t.hairline,
                                ),
                                _Row(
                                  icon: Icons.info_outline,
                                  title: SettingsS.versionTitle,
                                  subtitle: SettingsS.versionSubtitle(
                                    version,
                                    BuildInfo.label,
                                  ),
                                  trailing: const StatusPill(
                                    label: SettingsS.checkUpdate,
                                    showDot: false,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 一张主题预览卡：以微缩工作台窗口渲染该主题在当前明暗下的真实 token。
class _ThemeCard extends StatefulWidget {
  const _ThemeCard({
    required this.id,
    required this.selected,
    required this.onTap,
  });

  final AppThemeId id;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_ThemeCard> createState() => _ThemeCardState();
}

class _ThemeCardState extends State<_ThemeCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final YunongTokens current = context.tokens;
    final Brightness brightness = Theme.of(context).brightness;
    final YunongTokens preview = tokensFor(widget.id, brightness);
    final Color borderColor = widget.selected
        ? current.focusRing
        : (_hovered
            ? current.inkSoft.withValues(alpha: 0.45)
            : current.hairline);

    return Semantics(
      button: true,
      selected: widget.selected,
      label: SettingsS.switchToThemeSemantics(widget.id.label),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: TactilePress(
          scale: 0.98,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              key: Key('theme-card-${widget.id.name}'),
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(current.radiusM),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                curve: Curves.easeOutCubic,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: preview.canvas,
                  borderRadius: BorderRadius.circular(current.radiusM),
                  border: Border.all(
                    color: borderColor,
                    width: widget.selected ? 2 : 1,
                  ),
                ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // 微缩工作台窗口：左侧导航条 + 顶栏 + 主画布内容块
                Container(
                  height: 76,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: preview.canvas,
                    borderRadius: BorderRadius.circular(preview.radiusS),
                    border: Border.all(color: preview.hairline, width: 1),
                  ),
                  child: Row(
                    children: <Widget>[
                      // 微缩侧栏
                      Container(
                        width: 36,
                        color: preview.surface,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 8,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            Container(
                              height: 6,
                              decoration: BoxDecoration(
                                color: preview.accentWash,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Container(
                              height: 4,
                              decoration: BoxDecoration(
                                color: preview.hairline,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                            const SizedBox(height: 5),
                            Container(
                              height: 4,
                              decoration: BoxDecoration(
                                color: preview.hairline,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Container(width: 1, color: preview.hairline),
                      // 微缩内容区
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            // 微缩顶栏
                            Container(
                              height: 16,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              decoration: BoxDecoration(
                                color: preview.canvas,
                                border: Border(
                                  bottom: BorderSide(
                                    color: preview.hairline,
                                    width: 1,
                                  ),
                                ),
                              ),
                              alignment: Alignment.centerLeft,
                              child: Container(
                                width: 26,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: preview.accentWash,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                              ),
                            ),
                            Expanded(
                              child: Padding(
                                padding: const EdgeInsets.all(8),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: <Widget>[
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: Container(
                                        width: 52,
                                        height: 10,
                                        decoration: BoxDecoration(
                                          color: preview.accentWash,
                                          borderRadius:
                                              BorderRadius.circular(5),
                                        ),
                                      ),
                                    ),
                                    Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: <Widget>[
                                        Container(
                                          height: 5,
                                          width: 84,
                                          decoration: BoxDecoration(
                                            color: preview.ink
                                                .withValues(alpha: 0.78),
                                            borderRadius:
                                                BorderRadius.circular(2),
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Container(
                                          height: 4,
                                          width: 58,
                                          decoration: BoxDecoration(
                                            color: preview.inkSoft
                                                .withValues(alpha: 0.65),
                                            borderRadius:
                                                BorderRadius.circular(2),
                                          ),
                                        ),
                                      ],
                                    ),
                                    // 微缩输入条
                                    Container(
                                      height: 12,
                                      padding: const EdgeInsets.only(right: 3),
                                      decoration: BoxDecoration(
                                        color: preview.surface,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: preview.controlBorder,
                                          width: 0.8,
                                        ),
                                      ),
                                      alignment: Alignment.centerRight,
                                      child: Container(
                                        width: 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: preview.accent,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        widget.id.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: current.strongWeight,
                          color: preview.ink,
                        ),
                      ),
                    ),
                    if (widget.selected)
                      Icon(
                        Icons.check_circle,
                        size: 16,
                        color: preview.accent,
                      ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  widget.selected ? ThemeS.currentInUse : widget.id.hint,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: preview.inkSoft),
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

/// security M3：「学校登录态」行的清除动作（二次确认 + 明确结果提示）。
class _CampusSessionRow extends StatefulWidget {
  const _CampusSessionRow({required this.service});

  final CampusSessionClearService service;

  @override
  State<_CampusSessionRow> createState() => _CampusSessionRowState();
}

class _CampusSessionRowState extends State<_CampusSessionRow> {
  bool _busy = false;

  Future<void> _clear() async {
    final YunongTokens t = context.tokens;
    final bool? confirmed = await showSmoothDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        key: const Key('clear-campus-session-dialog'),
        backgroundColor: t.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(t.radiusL),
          side: BorderSide(color: t.hairline, width: t.borderWidth),
        ),
        title: const Text(SettingsS.clearCampusSessionTitle),
        content: const Text(SettingsS.clearCampusSessionBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text(SettingsS.cancel),
          ),
          FilledButton(
            key: const Key('clear-campus-session-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(SettingsS.clearCampusSessionConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() => _busy = true);
    final CampusSessionClearResult result = await widget.service.clear();
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        key: const Key('clear-campus-session-result'),
        content: Text(
          result.ok
              ? SettingsS.clearCampusSessionSuccess
              : SettingsS.clearCampusSessionFailure(result.error),
        ),
      ),
    );
    setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => _Row(
        icon: Icons.school_outlined,
        title: SettingsS.schoolLoginStateTitle,
        subtitle: SettingsS.schoolLoginStateSubtitle,
        trailing: TextButton(
          key: const Key('clear-campus-session'),
          onPressed: _busy ? null : _clear,
          child: Text(
            _busy
                ? SettingsS.clearingCampusSession
                : SettingsS.clearCampusSession,
          ),
        ),
      );
}

class _Row extends StatelessWidget {
  const _Row({
    super.key,
    required this.icon,
    required this.title,
    this.titleBadge,
    this.subtitle,
    this.trailing,
  });

  final Widget? trailing;
  final Widget? titleBadge;
  final IconData icon;
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 11),
      child: Row(
        children: <Widget>[
          Icon(icon, size: 18, color: t.inkSoft),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (titleBadge == null)
                  Text(
                    title,
                    style: Theme.of(context)
                        .textTheme
                        .bodyMedium
                        ?.copyWith(color: t.ink, fontWeight: FontWeight.w500),
                  )
                else
                  Row(
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                color: t.ink,
                                fontWeight: FontWeight.w500,
                              ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      titleBadge!,
                    ],
                  ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle!,
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: t.inkSoft),
                    ),
                  ),
              ],
            ),
          ),
          if (trailing != null) ...<Widget>[
            const SizedBox(width: 12),
            trailing!,
          ],
        ],
      ),
    );
  }
}

/// t86：从设置页打开对话设置（与对话页共享同一个 controller，保存即同步）。
Future<void> openChatSettingsDialog(
  BuildContext context,
  ChatSettingsController controller, {
  AuthService? auth,
  SecretService? secrets,
  Future<String?> Function(String apiKey)? keyValidator,
  void Function(SecretStatus status)? onKeySaved,
}) async {
  final ChatSettings? result = await showDialog<ChatSettings>(
    context: context,
    builder: (BuildContext inner) => ChatSettingsSection(
      settings: controller.settings,
      searchLabel: SettingsS.chatSettingsViewInChat,
      searchHint: '',
      accountLabel: auth == null
          ? SettingsS.statusSignedOut
          : (auth.signedIn ? auth.maskedEmail : SettingsS.statusSignedOut),
      signedIn: auth?.signedIn ?? false,
      onSignIn: auth == null ? null : () => signInViaAuth(inner, auth),
      onSignOut: auth == null ? null : auth.signOut,
      secrets: secrets,
      keyValidator: keyValidator,
      onKeySaved: onKeySaved,
    ),
  );
  if (result != null) {
    controller.apply(result);
  }
}

/// 套餐登录（设置页内）：打开登录对话框 → 调 AuthService。
Future<void> signInViaAuth(BuildContext context, AuthService auth) async {
  final ({String email, String password})? result =
      await showDialog<({String email, String password})>(
    context: context,
    builder: (BuildContext context) => const CloudLoginDialog(),
  );
  if (result == null) {
    return;
  }
  try {
    await auth.signIn(email: result.email, password: result.password);
  } on AuthException catch (failure) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(failure.userHint)));
    }
  }
}
