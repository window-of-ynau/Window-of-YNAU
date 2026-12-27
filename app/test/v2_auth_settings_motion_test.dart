// v2 动效、统一账号弹层与设置页协同重构测试：
// 1. AccountAuthDialog：登录/注册切换、表单校验、邀请码注册、自定义服务地址持久化与 AuthService 实时通知；
// 2. SettingsPage：WorkbenchHeader 页头、默认主题隐藏背景模糊行 / deepGlass 显示、等宽三列主题卡、云端账号登录/登出；
// 3. HomeShell：侧栏 AnimatedContainer 平滑宽度过渡、x=32 对齐、侧栏账号入口与 Ctrl+B / Ctrl+, 快捷键。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/main.dart';
import 'package:yunong/src/core/auth_service.dart';
import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/settings/settings_page.dart';
import 'package:yunong/src/theme/theme_controller.dart';
import 'package:yunong/src/ui/account_auth_dialog.dart';
import 'package:yunong/src/ui/workbench_chrome.dart';

import 'support/test_window.dart';

class _FakeAuthAccountApi implements AuthAccountApi {
  String? lastRegisteredEmail;
  String? lastInviteCode;
  String? lastLoginEmail;
  int logoutCalls = 0;

  @override
  Future<AuthTokens> login({
    required String email,
    required String password,
  }) async {
    lastLoginEmail = email;
    return const AuthTokens(
      accessToken: 'access-login-1',
      refreshToken: 'refresh-login-1',
    );
  }

  @override
  Future<AuthTokens> register({
    required String email,
    required String password,
    String? inviteCode,
  }) async {
    lastRegisteredEmail = email;
    lastInviteCode = inviteCode;
    return const AuthTokens(
      accessToken: 'access-reg-1',
      refreshToken: 'refresh-reg-1',
    );
  }

  @override
  Future<AuthTokens> refresh({required String refreshToken}) async =>
      const AuthTokens(
        accessToken: 'access-refreshed',
        refreshToken: 'refresh-refreshed',
      );

  @override
  Future<void> logout({required String accessToken}) async {
    logoutCalls += 1;
  }

  @override
  Future<AccountProfile?> fetchMe({required String accessToken}) async =>
      AccountProfile(
        email: lastRegisteredEmail ?? lastLoginEmail ?? 'student@ynau.edu.cn',
        planActive: true,
        planCode: 'pro_semester',
      );
}

void main() {
  group('1. AccountAuthDialog', () {
    testWidgets(
      'switches tabs, validates input, registers with invite code, persists custom server URL, and notifies AuthService',
      (WidgetTester tester) async {
        setTestWindow(tester, 1000, 800);
        final _FakeAuthAccountApi api = _FakeAuthAccountApi();
        final MemoryTokenVault vault = MemoryTokenVault();
        final MemorySettingsStore store = MemorySettingsStore();
        final AuthService auth = AuthService(api: api, vault: vault);

        int notifyCount = 0;
        auth.addListener(() => notifyCount += 1);
        addTearDown(auth.dispose);

        bool? dialogResult;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeController(store: store).theme(Brightness.light),
            home: Scaffold(
              body: Builder(
                builder: (BuildContext context) => Center(
                  child: ElevatedButton(
                    key: const Key('open-auth-btn'),
                    onPressed: () async {
                      dialogResult = await showAccountAuthDialog(
                        context: context,
                        authService: auth,
                        settingsStore: store,
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('open-auth-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('account-auth-dialog')), findsOneWidget);

        // 1) Invalid email validation on Login tab
        await tester.enterText(
          find.byKey(const Key('auth-email-input')),
          'not-an-email',
        );
        await tester.enterText(
          find.byKey(const Key('auth-password-input')),
          '123456',
        );
        await tester.tap(find.byKey(const Key('auth-submit-button')));
        await tester.pumpAndSettle();
        expect(find.text(AuthS.errorInvalidEmail), findsOneWidget);

        // 2) Short password validation
        await tester.enterText(
          find.byKey(const Key('auth-email-input')),
          'alice@ynau.edu.cn',
        );
        await tester.enterText(
          find.byKey(const Key('auth-password-input')),
          '123',
        );
        await tester.tap(find.byKey(const Key('auth-submit-button')));
        await tester.pumpAndSettle();
        expect(find.text(AuthS.errorPasswordShort), findsOneWidget);

        // 3) Switch to Register tab and check confirm-password mismatch
        await tester.tap(find.byKey(const Key('auth-tab-register')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('auth-confirm-password-input')), findsOneWidget);
        expect(find.byKey(const Key('auth-invite-input')), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('auth-password-input')),
          'secret123',
        );
        await tester.enterText(
          find.byKey(const Key('auth-confirm-password-input')),
          'different123',
        );
        await tester.tap(find.byKey(const Key('auth-submit-button')));
        await tester.pumpAndSettle();
        expect(find.text(AuthS.errorPasswordMismatch), findsOneWidget);

        // 4) Open advanced server URL settings, set custom URL, fix confirm password + invite code
        await tester.tap(find.byKey(const Key('auth-advanced-toggle')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('auth-server-url-input')),
          'https://cloud.ynau.example.com/',
        );
        await tester.enterText(
          find.byKey(const Key('auth-confirm-password-input')),
          'secret123',
        );
        await tester.enterText(
          find.byKey(const Key('auth-invite-input')),
          'YNAU-2026',
        );

        await tester.tap(find.byKey(const Key('auth-submit-button')));
        await tester.pumpAndSettle();

        expect(dialogResult, isTrue);
        expect(auth.signedIn, isTrue);
        expect(auth.maskedEmail, 'a***@ynau.edu.cn');
        expect(auth.profile?.planActive, isTrue);
        expect(auth.serverBaseUrl, 'https://cloud.ynau.example.com');
        expect(
          await store.get(AuthService.serverBaseUrlSettingsKey),
          'https://cloud.ynau.example.com',
        );
        expect(api.lastRegisteredEmail, 'alice@ynau.edu.cn');
        expect(api.lastInviteCode, 'YNAU-2026');
        expect(notifyCount, greaterThan(0));
      },
    );
  });

  group('2. SettingsPage harmonious redesign & live account card', () {
    testWidgets(
      'uses WorkbenchHeader, hides glass row on default theme, shows on deepGlass, renders 3 equal-width theme cards, and supports Login/SignOut',
      (WidgetTester tester) async {
        setTestWindow(tester, 1100, 900);
        final MemorySettingsStore store = MemorySettingsStore();
        final ThemeController controller = ThemeController(store: store);
        final _FakeAuthAccountApi api = _FakeAuthAccountApi();
        final AuthService auth = AuthService(
          api: api,
          vault: MemoryTokenVault(),
        );
        addTearDown(() {
          controller.dispose();
          auth.dispose();
        });

        await tester.pumpWidget(
          ListenableBuilder(
            listenable: controller,
            builder: (BuildContext context, Widget? _) {
              return MaterialApp(
                theme: controller.theme(Brightness.light),
                darkTheme: controller.theme(Brightness.dark),
                themeMode: controller.themeMode,
                home: SettingsPage(
                  controller: controller,
                  settingsStore: store,
                  authService: auth,
                ),
              );
            },
          ),
        );
        await tester.pumpAndSettle();

        // Unified WorkbenchHeader (no stock Material AppBar)
        expect(find.byType(WorkbenchHeader), findsOneWidget);
        expect(find.byType(AppBar), findsNothing);

        // Glass row hidden on default theme (minimalBlack)
        expect(find.byKey(const Key('settings-glass-row')), findsNothing);
        expect(find.text(SettingsS.glassTitle), findsNothing);

        // Scroll to theme grid and assert 3 equal-width cards on a single row
        await tester.scrollUntilVisible(
          find.byKey(const Key('settings-theme-grid-row')),
          180,
          scrollable: find.byType(Scrollable).first,
        );
        final Rect c0 =
            tester.getRect(find.byKey(Key('theme-card-${AppThemeId.minimalBlack.name}')));
        final Rect c1 =
            tester.getRect(find.byKey(Key('theme-card-${AppThemeId.deepGlass.name}')));
        final Rect c2 =
            tester.getRect(find.byKey(Key('theme-card-${AppThemeId.paperCoral.name}')));
        expect(c0.top, closeTo(c1.top, 0.5), reason: 'Theme cards must stay on one row');
        expect(c1.top, closeTo(c2.top, 0.5), reason: 'Theme cards must stay on one row');
        expect(c0.width, closeTo(c1.width, 1.0), reason: 'Theme cards must be equal width');
        expect(c1.width, closeTo(c2.width, 1.0), reason: 'Theme cards must be equal width');

        // Switch to deepGlass -> glass row appears
        await tester.tap(find.byKey(Key('theme-card-${AppThemeId.deepGlass.name}')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('settings-glass-row')), findsOneWidget);
        expect(find.text(SettingsS.glassTitle), findsOneWidget);

        // Switch to paperCoral -> glass row hides again
        await tester.tap(find.byKey(Key('theme-card-${AppThemeId.paperCoral.name}')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('settings-glass-row')), findsNothing);

        // Scroll back up to Account section and test Login -> live UI update -> Sign Out
        await tester.drag(find.byType(Scrollable).first, const Offset(0, 400));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('settings-account-login')), findsOneWidget);
        expect(find.byKey(const Key('settings-account-signout')), findsNothing);

        await tester.tap(find.byKey(const Key('settings-account-login')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('account-auth-dialog')), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('auth-email-input')),
          'bob@ynau.edu.cn',
        );
        await tester.enterText(
          find.byKey(const Key('auth-password-input')),
          'password123',
        );
        await tester.tap(find.byKey(const Key('auth-submit-button')));
        await tester.pumpAndSettle();

        // Live Settings update after sign-in
        expect(auth.signedIn, isTrue);
        expect(find.textContaining('b***@ynau.edu.cn'), findsOneWidget);
        expect(find.byKey(const Key('settings-account-signout')), findsOneWidget);
        expect(find.byKey(const Key('settings-account-login')), findsNothing);

        // Click Sign Out -> confirm smooth dialog -> signed out cleanly
        await tester.tap(find.byKey(const Key('settings-account-signout')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('settings-signout-dialog')), findsOneWidget);

        await tester.tap(find.byKey(const Key('settings-signout-confirm')));
        await tester.pumpAndSettle();

        expect(auth.signedIn, isFalse);
        expect(api.logoutCalls, 1);
        expect(find.byKey(const Key('settings-account-login')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('3. HomeShell sidebar animation, x=32 alignment, account entry & Ctrl+B shortcut', () {
    testWidgets(
      'animates sidebar width smoothly via AnimatedContainer, keeps x=32 alignment, exposes sidebar-account, and toggles via Ctrl+B',
      (WidgetTester tester) async {
        setTestWindow(tester, 1280, 800);
        final ThemeController controller =
            ThemeController(store: MemorySettingsStore());
        addTearDown(controller.dispose);

        await tester.pumpWidget(YunongApp(themeController: controller));
        await tester.pumpAndSettle();

        // Outer AnimatedContainer wraps the sidebar rail
        expect(
          find.byKey(const Key('sidebar-animated-shell')),
          findsOneWidget,
        );
        expect(
          tester.widget(find.byKey(const Key('sidebar-animated-shell'))),
          isA<AnimatedContainer>(),
        );

        // Expanded widths & x = 32 alignment for toggle, account, settings
        expect(
          tester.getSize(find.byKey(const Key('app-sidebar'))).width,
          closeTo(224, 1),
        );
        expect(find.byKey(const Key('sidebar-account')), findsOneWidget);
        expect(
          tester.getCenter(find.byKey(const Key('sidebar-toggle'))).dx,
          closeTo(32, 0.5),
        );
        expect(
          tester.getCenter(find.byKey(const Key('sidebar-account'))).dx,
          closeTo(32, 0.5),
        );
        expect(
          tester.getCenter(find.byKey(const Key('sidebar-settings'))).dx,
          closeTo(32, 0.5),
        );

        // Trigger collapse via Ctrl+B keyboard shortcut and inspect mid-animation width!
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 90));

        final double midWidth =
            tester.getSize(find.byKey(const Key('app-sidebar'))).width;
        expect(
          midWidth,
          greaterThan(64),
          reason: 'Sidebar should smoothly animate instead of snapping to 64',
        );
        expect(
          midWidth,
          lessThan(224),
          reason: 'Sidebar should already be animating away from 224 at 90ms',
        );
        expect(tester.takeException(), isNull);

        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byKey(const Key('app-sidebar'))).width,
          closeTo(64, 1),
        );
        expect(
          tester.getCenter(find.byKey(const Key('sidebar-toggle'))).dx,
          closeTo(32, 0.5),
        );
        expect(
          tester.getCenter(find.byKey(const Key('sidebar-account'))).dx,
          closeTo(32, 0.5),
        );
        expect(
          tester.getCenter(find.byKey(const Key('sidebar-settings'))).dx,
          closeTo(32, 0.5),
        );

        // Expand back via Ctrl+B
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byKey(const Key('app-sidebar'))).width,
          closeTo(224, 1),
        );

        // Tap sidebar-account opens AccountAuthDialog
        await tester.tap(find.byKey(const Key('sidebar-account')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('account-auth-dialog')), findsOneWidget);
        await tester.tap(find.byKey(const Key('account-auth-close')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('account-auth-dialog')), findsNothing);
      },
    );
  });
}
