// 统一账号登录 / 注册弹层（双轨解耦：自有账号管商业套餐与加密知识包，与校务登录态独立）。

import 'package:flutter/material.dart';

import '../core/auth_service.dart';
import '../l10n/strings.dart';
import '../theme/theme_controller.dart';
import '../theme/yunong_tokens.dart';
import 'motion.dart';
import 'workbench_chrome.dart';

enum AccountAuthTab { login, register }

/// 打开平滑缩放淡入的自有账号登录 / 注册弹层；登录或注册成功返回 `true`。
Future<bool> showAccountAuthDialog({
  required BuildContext context,
  required AuthService authService,
  SettingsStore? settingsStore,
  AccountAuthTab initialTab = AccountAuthTab.login,
}) async {
  final bool? ok = await showSmoothDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AccountAuthDialog(
      authService: authService,
      settingsStore: settingsStore,
      initialTab: initialTab,
    ),
  );
  return ok == true;
}

class AccountAuthDialog extends StatefulWidget {
  const AccountAuthDialog({
    super.key,
    required this.authService,
    this.settingsStore,
    this.initialTab = AccountAuthTab.login,
  });

  final AuthService authService;
  final SettingsStore? settingsStore;
  final AccountAuthTab initialTab;

  @override
  State<AccountAuthDialog> createState() => _AccountAuthDialogState();
}

class _AccountAuthDialogState extends State<AccountAuthDialog> {
  late AccountAuthTab _tab = widget.initialTab;
  final TextEditingController _email = TextEditingController();
  final TextEditingController _password = TextEditingController();
  final TextEditingController _confirmPassword = TextEditingController();
  final TextEditingController _inviteCode = TextEditingController();
  late final TextEditingController _serverUrl =
      TextEditingController(text: widget.authService.serverBaseUrl);

  bool _obscurePassword = true;
  bool _showAdvanced = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _confirmPassword.dispose();
    _inviteCode.dispose();
    _serverUrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final String email = _email.text.trim();
    final String password = _password.text;
    if (email.isEmpty || !email.contains('@')) {
      setState(() => _error = AuthS.errorInvalidEmail);
      return;
    }
    if (password.isEmpty ||
        (_tab == AccountAuthTab.register && password.length < 6)) {
      setState(() => _error = AuthS.errorPasswordShort);
      return;
    }
    if (_tab == AccountAuthTab.register &&
        password != _confirmPassword.text) {
      setState(() => _error = AuthS.errorPasswordMismatch);
      return;
    }

    final String serverUrl = _serverUrl.text.trim();
    if (serverUrl.isNotEmpty) {
      widget.authService.setServerBaseUrl(serverUrl);
      try {
        await widget.settingsStore?.set(
          AuthService.serverBaseUrlSettingsKey,
          widget.authService.serverBaseUrl,
        );
      } on Object {
        // 忽略存储写入异常
      }
    }

    setState(() {
      _busy = true;
      _error = null;
    });

    try {
      if (_tab == AccountAuthTab.login) {
        await widget.authService.signIn(email: email, password: password);
      } else {
        await widget.authService.register(
          email: email,
          password: password,
          inviteCode: _inviteCode.text.trim(),
        );
      }
      if (!mounted) {
        return;
      }
      Navigator.of(context).pop(true);
    } on AuthException catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = failure.userHint;
      });
    } on Object {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = AuthS.errorUnexpected;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    final ThemeData theme = Theme.of(context);
    final bool isRegister = _tab == AccountAuthTab.register;

    return Dialog(
      key: const Key('account-auth-dialog'),
      backgroundColor: t.surface,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(t.radiusL),
        side: BorderSide(color: t.hairline, width: t.borderWidth),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      AuthS.dialogTitle,
                      style: theme.textTheme.titleLarge?.copyWith(
                        color: t.ink,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('account-auth-close'),
                    tooltip: UiS.close,
                    onPressed: _busy ? null : () => Navigator.of(context).pop(false),
                    iconSize: 19,
                    constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                    padding: EdgeInsets.zero,
                    icon: Icon(Icons.close, color: t.inkSoft),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                AuthS.dialogSubtitle,
                style: theme.textTheme.bodySmall?.copyWith(color: t.inkSoft),
              ),
              const SizedBox(height: 16),
              Align(
                alignment: Alignment.centerLeft,
                child: WorkbenchSegmentedTabs<AccountAuthTab>(
                  selected: _tab,
                  onSelected: _busy
                      ? (_) {}
                      : (AccountAuthTab next) => setState(() {
                            _tab = next;
                            _error = null;
                          }),
                  items: const <SegmentedTabItem<AccountAuthTab>>[
                    SegmentedTabItem<AccountAuthTab>(
                      value: AccountAuthTab.login,
                      label: AuthS.tabLogin,
                      itemKey: Key('auth-tab-login'),
                    ),
                    SegmentedTabItem<AccountAuthTab>(
                      value: AccountAuthTab.register,
                      label: AuthS.tabRegister,
                      itemKey: Key('auth-tab-register'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                key: const Key('auth-email-input'),
                controller: _email,
                enabled: !_busy,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: AuthS.fieldEmail,
                  hintText: AuthS.hintEmail,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('auth-password-input'),
                controller: _password,
                enabled: !_busy,
                obscureText: _obscurePassword,
                enableSuggestions: false,
                autocorrect: false,
                textInputAction:
                    isRegister ? TextInputAction.next : TextInputAction.done,
                onSubmitted: isRegister ? null : (_) => _submit(),
                decoration: InputDecoration(
                  labelText: AuthS.fieldPassword,
                  hintText: AuthS.hintPassword,
                  suffixIcon: IconButton(
                    tooltip: _obscurePassword
                        ? AuthS.showPassword
                        : AuthS.hidePassword,
                    onPressed: () =>
                        setState(() => _obscurePassword = !_obscurePassword),
                    icon: Icon(
                      _obscurePassword
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 18,
                      color: t.inkSoft,
                    ),
                  ),
                ),
              ),
              AnimatedSize(
                duration: t.fast,
                curve: t.ease,
                alignment: Alignment.topCenter,
                child: isRegister
                    ? Column(
                        children: <Widget>[
                          const SizedBox(height: 12),
                          TextField(
                            key: const Key('auth-confirm-password-input'),
                            controller: _confirmPassword,
                            enabled: !_busy,
                            obscureText: _obscurePassword,
                            enableSuggestions: false,
                            autocorrect: false,
                            textInputAction: TextInputAction.next,
                            decoration: const InputDecoration(
                              labelText: AuthS.fieldConfirmPassword,
                            ),
                          ),
                          const SizedBox(height: 12),
                          TextField(
                            key: const Key('auth-invite-input'),
                            controller: _inviteCode,
                            enabled: !_busy,
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => _submit(),
                            decoration: const InputDecoration(
                              labelText: AuthS.fieldInviteCode,
                              hintText: AuthS.hintInviteCode,
                            ),
                          ),
                        ],
                      )
                    : const SizedBox.shrink(),
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('auth-advanced-toggle'),
                  onPressed: _busy
                      ? null
                      : () => setState(() => _showAdvanced = !_showAdvanced),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    minimumSize: const Size(0, 30),
                  ),
                  icon: Icon(
                    _showAdvanced ? Icons.expand_less : Icons.expand_more,
                    size: 16,
                  ),
                  label: Text(
                    AuthS.advancedServerLabel,
                    style: theme.textTheme.bodySmall?.copyWith(color: t.inkSoft),
                  ),
                ),
              ),
              AnimatedSize(
                duration: t.fast,
                curve: t.ease,
                alignment: Alignment.topCenter,
                child: _showAdvanced
                    ? Padding(
                        padding: const EdgeInsets.only(top: 6, bottom: 4),
                        child: TextField(
                          key: const Key('auth-server-url-input'),
                          controller: _serverUrl,
                          enabled: !_busy,
                          decoration: const InputDecoration(
                            labelText: AuthS.fieldServerUrl,
                            hintText: AuthS.hintServerUrl,
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: 10),
                Container(
                  key: const Key('auth-error-banner'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.error.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(t.radiusS),
                  ),
                  child: Text(
                    _error!,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.error),
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: _busy ? null : () => Navigator.of(context).pop(false),
                    child: const Text(SettingsS.cancel),
                  ),
                  const SizedBox(width: 10),
                  TactilePress(
                    enabled: !_busy,
                    child: FilledButton(
                      key: const Key('auth-submit-button'),
                      onPressed: _busy ? null : _submit,
                      child: _busy
                          ? SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: t.ctaFg,
                              ),
                            )
                          : Text(isRegister ? AuthS.actionRegister : AuthS.actionLogin),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
