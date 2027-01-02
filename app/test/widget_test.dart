import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/main.dart';

import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/theme/theme_controller.dart';

import 'support/test_window.dart';

void main() {
  testWidgets('启动后能看到对话主区', (WidgetTester tester) async {
    await tester.pumpWidget(YunongApp(themeController: ThemeController(store: MemorySettingsStore())));
    // W7 起对话区是真实会话页（流式 UI），不再是 W1 占位文案。
    expect(find.text(ChatS.emptyHeadline), findsOneWidget);
    expect(find.byKey(const Key('send-button')), findsOneWidget);
  });

  testWidgets('侧栏能进入课表页', (WidgetTester tester) async {
    // t165：窄屏改成底部导航（rail 只剩图标）；这里验证侧栏文字入口，固定宽屏。
    setTestWindow(tester, 1280, 800);
    await tester.pumpWidget(YunongApp(themeController: ThemeController(store: MemorySettingsStore())));
    await tester.pumpAndSettle();
    // 用图标而不是 tooltip 定位（tooltip 文案随 MaterialLocalizations 变，图标更稳）
    // t117：侧栏常驻（可折叠），入口直接可见，无需先开抽屉
    await tester.tap(find.text('我的课表'));
    await tester.pumpAndSettle();
    // W2b 起课表是真实页面（WebView 抓取 / 调试导入 → Rust 解析 → SQLite → 列表）。
    // 这里只断言入口按钮存在，避免把「外壳测试」绑死在页面内部文案上。
    expect(find.text('登录并抓取课表'), findsOneWidget);
  });
}
