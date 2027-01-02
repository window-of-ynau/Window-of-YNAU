import 'dart:async';
import 'dart:io';

// 云农之窗 · 客户端骨架（W1）
//
// 形态已定（ADR-07 / T-02）：**Flutter 原生 UI**，只在打开校务系统时内嵌 WebView。
// 所以这里看到的是原生导航 + 原生对话区，而不是"整个 App 是一层网页壳"。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/brand/brand_config.dart';
import 'src/campus/campus_entries.dart';
import 'src/campus/session_clear.dart';
import 'src/campus/webview_fetcher.dart';
import 'src/capabilities/capability_registry.dart';
import 'src/capabilities/paper/academic_search_client.dart';
import 'src/capabilities/paper/paper_repository.dart';
import 'src/capabilities/paper/paper_workbench_page.dart';
import 'src/capabilities/reading/reading_page.dart';
import 'src/capabilities/reading/reading_service.dart';
import 'src/capabilities/tutor/tutor_page.dart';
import 'src/capabilities/tutor/tutor_service.dart';
import 'src/chat/chat_settings_section.dart';
import 'src/core/app_paths.dart';
import 'src/core/auth_service.dart';
import 'src/core/chat_session_store.dart';
import 'src/core/core_status.dart';
import 'src/core/db/personal_database.dart';
import 'src/core/kb/kb_engine.dart';
import 'src/core/memory/learner_memory_engine.dart';
import 'src/core/provider_store.dart';
import 'src/core/secret_service.dart';
import 'src/core/secrets/secure_secret_backend.dart';
import 'src/core/titlebar_service.dart';
import 'src/l10n/strings.dart';
import 'src/memory/kb_pack_panel.dart';
import 'src/settings/settings_page.dart';
import 'src/shell/shell_cover_drawer.dart';
import 'src/shell/shell_nav_target.dart';
import 'src/shell/shell_panes.dart';
import 'src/shell/shell_sidebar.dart';
import 'src/theme/context_menu.dart';
import 'src/theme/file_settings_store.dart';
import 'src/theme/glass_performance.dart';
import 'src/theme/paper_texture.dart';
import 'src/theme/theme_controller.dart';
import 'src/theme/yunong_tokens.dart';
import 'src/ui/account_auth_dialog.dart';
import 'src/ui/motion.dart';

export 'src/shell/shell_nav_target.dart' show NavMode, navModeOf;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // t179（P0）：**必须在任何 AppPaths 取值之前**解析手机的应用私有目录。
  // 否则 Android 上 HOME=/ 会把数据根拼成 `//yunong`（不可写）→ STORAGE / 本地课表保存失败。
  // 依赖它的 getter：dataDir / databasePath / settingsPath / webViewDataDir / secretsDir / logsDir。
  await AppPaths.initPlatformDirs();
  // t156：数据根覆盖（命令行 > 环境变量 > 默认）。
  //
  // 为什么两处都收：Flutter Windows 的 `main(List<String> args)` 在 release 里通常拿不到
  // 启动参数，`Platform.executableArguments` 才是可靠的；`args` 只是测试/调试时的补充。
  AppPaths.initDataRoot(
    args: <String>[...Platform.executableArguments, ...args],
  );
  final String? dataRootError = AppPaths.dataRootError;
  if (dataRootError != null) {
    // **明确报错并拒绝启动业务**：绝不能静默回退默认目录（否则又会复用本地数据库）
    runApp(DataRootErrorApp(
      message: dataRootError,
      path: AppPaths.dataDir,
      sourceLabel: AppPaths.overrideSource.label,
    ));
    return;
  }
  // 启动阶段优先补删被锁延迟清理的 WebView 会话目录（必须在任何 WebView 创建之前）。
  await CampusSessionClearService.clearPendingOnStartup();
  // v2 纯 Dart 引擎启动即就绪（零 FFI / 零 DLL）。
  CoreStatus.probe();
  runApp(const YunongApp());
}

/// 数据目录非法时的兜底界面：只说明问题与解决方式，不进入业务（避免写错目录还不自知）。
class DataRootErrorApp extends StatelessWidget {
  const DataRootErrorApp({
    super.key,
    required this.message,
    required this.path,
    required this.sourceLabel,
  });

  final String message;
  final String path;
  final String sourceLabel;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text('数据目录不可用',
                      style:
                          TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 12),
                  SelectableText(message, key: const Key('data-root-error')),
                  const SizedBox(height: 8),
                  SelectableText('数据目录（$sourceLabel）：$path',
                      style: const TextStyle(fontSize: 12)),
                  const SizedBox(height: 16),
                  const Text('请确认路径存在且可写，或用 --data-dir 指定其它目录后重新启动。',
                      style: TextStyle(fontSize: 12)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 应用根：**唯一**持有 [ThemeController] 的地方。
///
/// 换主题 = `controller.notifyListeners()` → `MaterialApp` 重建 →
/// `AnimatedTheme` 做 200ms 过渡。不需要重启，也不需要重建页面状态
/// （`home` 始终是同一个 `HomeShell`，路由栈不变）。
class YunongApp extends StatefulWidget {
  const YunongApp({
    super.key,
    this.themeController,
    this.titleBarBackend,
    this.brandConfig,
    this.platformProfileOverride,
    this.databaseOverride,
  });

  /// 测试可注入；生产为 null（用 MethodChannel，失败静默）
  final TitleBarBackend? titleBarBackend;

  /// 测试可注入；生产为 null（现造一个，**文件持久化**存储）。
  final ThemeController? themeController;

  /// 运行时品牌配置（默认通过 [BrandRegistry.withDefaults] 解析）。
  final AppBrandConfig? brandConfig;

  /// 测试或预览可覆写平台档位（桌面 / 移动）。
  final AppPlatformProfile? platformProfileOverride;

  /// 测试可注入内存/临时数据库（不归 YunongApp 销毁）。
  final PersonalDatabase? databaseOverride;

  @override
  State<YunongApp> createState() => _YunongAppState();
}

class _YunongAppState extends State<YunongApp> {
  late final ThemeController _controller =
      widget.themeController ?? ThemeController(store: FileSettingsStore());

  late final TitleBarBackend _titleBar =
      widget.titleBarBackend ?? MethodChannelTitleBarBackend();

  late final AppBrandConfig _brand =
      widget.brandConfig ?? BrandRegistry.withDefaults().activeConfig;

  /// 玻璃帧率闸门：**只在 B（深蓝玻璃）主题下挂载**，A/C 完全不启动。
  final GlassGovernor _glass = GlassGovernor();

  @override
  void initState() {
    super.initState();
    // 读回上次选择（默认 A 极简黑白）。存储未接时是内存实现，读不到就用默认值。
    unawaited(_controller.load());
    _controller.addListener(_syncGlassGovernor);
    _syncGlassGovernor();
    // 标题栏跟随主题：启动一次 + 每次切换（见 _syncTitleBar）
    unawaited(_syncTitleBar());
  }

  Future<void> _syncTitleBar() => syncTitleBar(_titleBar, _controller.themeId);

  void _syncGlassGovernor() {
    unawaited(_syncTitleBar());
    final bool needsGlass = _controller.themeId == AppThemeId.deepGlass &&
        _controller.glassMode != GlassMode.off;
    if (needsGlass) {
      _glass.attach();
    } else {
      _glass.detach();
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_syncGlassGovernor);
    _glass.dispose();
    if (widget.themeController == null) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GlassScope(
      governor: _glass,
      child: ListenableBuilder(
        listenable: _controller,
        builder: (BuildContext context, Widget? child) {
          return MaterialApp(
            title: _brand.appName,
            debugShowCheckedModeBanner: false,
            // WebView 抓取页需要根导航（CampusWebViewPage 全屏 push）
            navigatorKey: WebViewSchoolFetcher.navigatorKey,
            // t96：右键/长按的文本选择菜单必须实心（glass 主题下默认会透底）
            theme: _controller.theme(Brightness.light),
            darkTheme: _controller.theme(Brightness.dark),
            themeMode: _controller.themeMode,
            // 画布背景：B 的深蓝渐变、C 的纸纹都铺在这里（Scaffold 对这些主题透明），
            // 这样所有路由（设置页、课表页）都叠在同一层背景上，切页不会"闪白"。
            builder: (BuildContext context, Widget? child) {
              final YunongTokens tokens = context.tokens;
              // t96：文本选择菜单/浮层必须不透明（glass 主题下默认会透底），这里统一抬高 surface alpha
              Widget content = child ?? const SizedBox.shrink();
              content = Theme(
                key: const Key('app-solid-surface'),
                data: solidSurfaceTheme(Theme.of(context)),
                child: content,
              );
              if (tokens.canvasGradient != null) {
                content = DecoratedBox(
                  decoration: BoxDecoration(gradient: tokens.canvasGradient),
                  child: content,
                );
              }
              final TextureSpec? texture = tokens.texture;
              if (texture != null) {
                // 纸纹：单次 drawRect 平铺（见 paper_texture.dart 顶部的事故记录）。
                // 旧写法 Image.asset(repeat: …) 在 2560×1440 下是 57,600 次绘制/帧。
                content = PaperTexture(spec: texture, child: content);
              }
              return content;
            },
            home: HomeShell(
              themeController: _controller,
              brandConfig: _brand,
              platformProfileOverride: widget.platformProfileOverride,
              databaseOverride: widget.databaseOverride,
            ),
          );
        },
      ),
    );
  }
}

/// 左侧导航 + 右侧主区（PRD §4 信息架构）。
class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.themeController,
    this.brandConfig,
    this.platformProfileOverride,
    this.databaseOverride,
  });

  final ThemeController themeController;

  /// 运行时品牌配置（默认通过 [BrandRegistry.withDefaults] 解析）。
  final AppBrandConfig? brandConfig;

  /// 平台能力分档覆写（默认 `AppPlatformProfile.detect()`）。
  final AppPlatformProfile? platformProfileOverride;

  /// 测试可注入的统一数据库实例（外部持有，[HomeShell] 不负责关闭）。
  final PersonalDatabase? databaseOverride;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  final CapabilityRegistry _capabilityRegistry = CapabilityRegistry.defaults();
  late final AppBrandConfig _brand =
      widget.brandConfig ?? BrandRegistry.withDefaults().activeConfig;

  final ValueNotifier<String?> _externalPromptNotifier =
      ValueNotifier<String?>(null);
  final ValueNotifier<int> _newChatSignal = ValueNotifier<int>(0);

  PersonalDatabase? _workbenchDb;
  bool _ownsFallbackDb = false;
  ChatSessionStore? _chatSessionStore;
  ReadingService? _readingService;
  TutorService? _tutorService;
  PaperRepository? _paperRepo;
  AcademicSearchClient? _academicSearchClient;
  LearnerMemoryEngine? _learnerMemoryEngine;
  KbPackEngine? _kbPackEngine;
  KbPackController? _kbPackController;

  @override
  void initState() {
    super.initState();
    _initSharedServices();
    // t117：恢复侧栏折叠状态（窄窗未手动设置时默认折叠）
    unawaited(_loadSidebarState());
  }

  ShellNavTarget _selectedTarget = const ShellNavTarget.chat();

  /// Lazy-mounted persistent pane cache: preserves widget State across tab switches.
  final List<ShellNavTarget> _mountedTargets = <ShellNavTarget>[
    const ShellNavTarget.chat(),
  ];
  final Map<ShellNavTarget, Widget> _mountedWidgets =
      <ShellNavTarget, Widget>{};
  bool? _lastIsPhone;
  bool? _lastIsDesktopSurface;

  @override
  void didUpdateWidget(covariant HomeShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.databaseOverride != widget.databaseOverride ||
        oldWidget.platformProfileOverride != widget.platformProfileOverride) {
      _mountedWidgets.clear();
    }
  }

  /// t117：侧栏折叠状态。
  ///
  /// `null` = 用户从未手动设置过 → 窄窗（< 600）自动折叠；手动设置过则一直尊重它。
  bool? _collapsedOverride;
  static const String _collapsedKey = 'sidebar.collapsed';

  /// 打开手机抽屉用（不依赖 BuildContext 层级）。
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  PersonalDatabase _ensureWorkbenchDb() {
    final PersonalDatabase? existing = _workbenchDb;
    if (existing != null) {
      return existing;
    }
    if (widget.databaseOverride != null) {
      _workbenchDb = widget.databaseOverride;
      return _workbenchDb!;
    }
    try {
      _workbenchDb = PersonalDatabasePool.open(AppPaths.databasePath);
    } on Object {
      _workbenchDb = PersonalDatabase.openInMemory();
      _ownsFallbackDb = true;
    }
    return _workbenchDb!;
  }

  ChatSessionStore _ensureChatSessionStore() =>
      _chatSessionStore ??= ChatSessionStore(database: _ensureWorkbenchDb());

  ReadingService _ensureReadingService() =>
      _readingService ??= ReadingService(_ensureWorkbenchDb());

  TutorService _ensureTutorService() =>
      _tutorService ??= TutorService(_ensureWorkbenchDb());

  PaperRepository _ensurePaperRepo() =>
      _paperRepo ??= PaperRepository(_ensureWorkbenchDb());

  AcademicSearchClient _ensureAcademicSearchClient() =>
      _academicSearchClient ??= AcademicSearchClient();

  LearnerMemoryEngine _ensureLearnerMemoryEngine() =>
      _learnerMemoryEngine ??= LearnerMemoryEngine(_ensureWorkbenchDb());

  KbPackController _ensureKbPackController() {
    final KbPackController? existing = _kbPackController;
    if (existing != null) {
      return existing;
    }
    final PersonalDatabase db = _ensureWorkbenchDb();
    final bool useInMemoryStorage =
        widget.databaseOverride != null || _ownsFallbackDb;
    final SecureStorageClient secureStorage = useInMemoryStorage
        ? InMemorySecureStorageClient()
        : FlutterSecureStorageClient();
    final String kbDir =
        <String>[AppPaths.dataDir, 'kb_packs'].join(Platform.pathSeparator);
    final KbPackEngine engine = KbPackEngine(
      personalDb: db,
      secureStorage: secureStorage,
      kbDir: kbDir,
    );
    _kbPackEngine = engine;
    _kbPackController = KbPackController(
      engine: engine,
      serverBaseUrl: _auth?.serverBaseUrl,
      accessTokenProvider:
          _auth == null ? null : () async => _auth?.accessToken(),
    );
    return _kbPackController!;
  }

  void _askAiFromWorkbench(String prompt) {
    final String trimmed = prompt.trim();
    if (trimmed.isEmpty) {
      return;
    }
    setState(() => _selectedTarget = const ShellNavTarget.chat());
    if (_externalPromptNotifier.value == trimmed) {
      _externalPromptNotifier.value = null;
    }
    _externalPromptNotifier.value = trimmed;
  }

  void _clearExternalPrompt() {
    if (_externalPromptNotifier.value != null) {
      _externalPromptNotifier.value = null;
    }
  }

  Widget _buildActiveNonChatPane({
    required ShellNavTarget target,
    required bool isDesktopSurface,
    required Widget? phoneMenu,
    required Widget? phoneSettings,
  }) {
    if (target.kind == ShellNavTargetKind.campus &&
        target.campusEntry != null) {
      return ShellCampusPane(
        entry: target.campusEntry!,
        statusLeading: phoneMenu,
        statusTrailing: phoneSettings,
      );
    }
    if (target.kind == ShellNavTargetKind.capability) {
      switch (target.capabilityId) {
        case CapabilityId.reading:
          return ReadingPage(
            service: _ensureReadingService(),
            isDesktop: isDesktopSurface,
            onAskAi: _askAiFromWorkbench,
            statusLeading: phoneMenu,
            statusTrailing: phoneSettings,
          );
        case CapabilityId.tutor:
          return TutorPage(
            service: _ensureTutorService(),
            readingService: _ensureReadingService(),
            isDesktop: isDesktopSurface,
            onAskAi: _askAiFromWorkbench,
            statusLeading: phoneMenu,
            statusTrailing: phoneSettings,
          );
        case CapabilityId.paperWorkbench:
          return PaperWorkbenchPage(
            repository: _ensurePaperRepo(),
            searchClient: _ensureAcademicSearchClient(),
            statusLeading: phoneMenu,
            statusTrailing: phoneSettings,
          );
        case CapabilityId.memoryKb:
          return ShellMemoryKbHubPane(
            learnerEngine: _ensureLearnerMemoryEngine(),
            kbController: _ensureKbPackController(),
            auth: _auth,
            onRequestSignIn: () => unawaited(_openAccountAuth()),
            statusLeading: phoneMenu,
            statusTrailing: phoneSettings,
          );
        case CapabilityId.chat:
        case CapabilityId.timetable:
        case CapabilityId.campusPortal:
        case null:
          break;
      }
    }
    return const SizedBox.shrink();
  }

  @override
  Widget build(BuildContext context) {
    final AppPlatformProfile effectiveProfile =
        widget.platformProfileOverride ?? AppPlatformProfile.detect();
    final List<CapabilityDescriptor> visibleCapabilities = _capabilityRegistry
        .visibleForBrand(profile: effectiveProfile, brand: _brand);
    final List<CapabilityDescriptor> workbenchCapabilities = visibleCapabilities
        .where(
          (CapabilityDescriptor d) =>
              d.id == CapabilityId.reading ||
              d.id == CapabilityId.tutor ||
              d.id == CapabilityId.paperWorkbench ||
              d.id == CapabilityId.memoryKb,
        )
        .toList(growable: false);
    final List<CampusEntry> entries = _brand.enableCampusAdapter
        ? CampusEntry.values
        : const <CampusEntry>[CampusEntry.timetable];

    ShellNavTarget activeTarget = _selectedTarget;
    if (activeTarget.kind == ShellNavTargetKind.capability) {
      final bool stillVisible = workbenchCapabilities.any(
        (CapabilityDescriptor d) => d.id == activeTarget.capabilityId,
      );
      if (!stillVisible) {
        activeTarget = const ShellNavTarget.chat();
      }
    } else if (activeTarget.kind == ShellNavTargetKind.campus &&
        (activeTarget.campusEntry == null ||
            !entries.contains(activeTarget.campusEntry))) {
      activeTarget = const ShellNavTarget.chat();
    }

    final double width = MediaQuery.sizeOf(context).width;
    final YunongTokens tokens = context.tokens;
    // #90：三档布局。手机不再有"折叠的 rail"，而是没有 rail + 覆盖抽屉。
    final NavMode mode = navModeOf(width);
    final bool phone = mode == NavMode.phoneDrawer;
    final bool tablet = mode == NavMode.tabletRail;
    final bool collapsed =
        mode == NavMode.desktopSidebar && (_collapsedOverride ?? false);
    final bool isDesktopSurface = effectiveProfile.isDesktop && !phone;

    // t25 F4/F6：手机档的操作放进各 pane 既有状态行，HomeShell 不再另起一条顶栏。
    final Widget? phoneMenu =
        phone ? ShellPhoneMenuButton(onTap: _openDrawer) : null;
    final Widget? phoneSettings =
        phone ? ShellPhoneSettingsButton(onTap: _openSettings) : null;

    if (_lastIsPhone != phone || _lastIsDesktopSurface != isDesktopSurface) {
      _lastIsPhone = phone;
      _lastIsDesktopSurface = isDesktopSurface;
      _mountedWidgets.clear();
      _mountedTargets.removeWhere(
        (ShellNavTarget t) =>
            t.kind != ShellNavTargetKind.chat && t != activeTarget,
      );
    }
    if (!_mountedTargets.contains(activeTarget)) {
      _mountedTargets.add(activeTarget);
    }
    for (final ShellNavTarget target in _mountedTargets) {
      _mountedWidgets.putIfAbsent(target, () {
        final Widget pane = target.kind == ShellNavTargetKind.chat
            ? ShellChatPane(
                chatSettings: _chatSettings,
                providerStore: _providers,
                secrets: _secrets,
                auth: _auth,
                sessionStore: _ensureChatSessionStore(),
                newChatSignal: _newChatSignal,
                statusLeading: phoneMenu,
                statusTrailing: phoneSettings,
                externalPromptNotifier: _externalPromptNotifier,
                onExternalPromptConsumed: _clearExternalPrompt,
                kbEngineProvider: () => _kbPackEngine,
              )
            : _buildActiveNonChatPane(
                target: target,
                isDesktopSurface: isDesktopSurface,
                phoneMenu: phoneMenu,
                phoneSettings: phoneSettings,
              );
        return RepaintBoundary(
          key: ValueKey<ShellNavTarget>(target),
          child: pane,
        );
      });
    }
    final int activeIndex = _mountedTargets.indexOf(activeTarget);
    final Widget panes = ShellPaneTransition(
      activeKey: activeTarget,
      child: IndexedStack(
        index: activeIndex < 0 ? 0 : activeIndex,
        children: <Widget>[
          for (final ShellNavTarget target in _mountedTargets)
            _mountedWidgets[target]!,
        ],
      ),
    );

    final double sideWidth = tablet
        ? kShellRailWidth
        : (collapsed ? kShellRailWidth : kShellSidebarWidth);

    // 平板 / 桌面：常驻侧栏（平板固定 rail 64；桌面 224/64）。
    final Widget rail = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // t25 F5：平板档 rail 常驻，汉堡没有可折叠对象 → 不渲染（不做死按钮）。
        if (!tablet)
          SizedBox(
            height: kShellStatusRowHeight,
            child: Row(
              children: <Widget>[
                ShellIconColumnButton(
                  buttonKey: const Key('sidebar-toggle'),
                  icon: collapsed ? Icons.menu : Icons.menu_open,
                  tooltip: collapsed ? UiS.expandSidebar : UiS.collapseSidebar,
                  onTap: _toggleSidebar,
                ),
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
                          maxWidth: kShellSidebarWidth - kShellIconColumn,
                          minHeight: 0,
                          maxHeight: kShellStatusRowHeight,
                          child: Padding(
                            padding: const EdgeInsets.only(right: 12),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                _brand.appName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .titleSmall
                                    ?.copyWith(
                                      color: tokens.ink,
                                      fontWeight: FontWeight.w600,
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
        Expanded(
          child: ShellSidebar(
            collapsed: collapsed,
            narrow: tablet,
            selected: activeTarget,
            workbenchCapabilities: workbenchCapabilities,
            entries: entries,
            auth: _auth,
            onSelect: _select,
            onToggle: _toggleSidebar,
            onOpenAccount: _openAccountAuth,
            onOpenSettings: _openSettings,
          ),
        ),
      ],
    );

    final Widget body;
    if (phone) {
      // t25 F4：手机只有 pane 自己的那一行状态行（汉堡/⚙ 已注入 ChatTopBar / 页头），
      // HomeShell 不再额外渲染 _PhoneAppBar；内容不再白吃 44dp。
      body = SafeArea(
        top: true,
        bottom: true,
        left: false,
        right: false,
        child: panes,
      );
    } else {
      body = Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AnimatedContainer(
            key: const Key('sidebar-animated-shell'),
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            width: sideWidth,
            color: tokens.surface,
            child: Material(
              type: MaterialType.transparency,
              child: SafeArea(
                top: true,
                bottom: true,
                left: false,
                right: false,
                child: ClipRect(child: rail),
              ),
            ),
          ),
          Container(width: 1, color: tokens.hairline),
          Expanded(
            child: SafeArea(
              top: true,
              bottom: true,
              left: false,
              right: false,
              child: panes,
            ),
          ),
        ],
      );
    }

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyB, control: true):
            _toggleSidebar,
        const SingleActivator(LogicalKeyboardKey.keyB, meta: true):
            _toggleSidebar,
        const SingleActivator(LogicalKeyboardKey.comma, control: true):
            _openSettings,
        const SingleActivator(LogicalKeyboardKey.comma, meta: true):
            _openSettings,
        const SingleActivator(LogicalKeyboardKey.keyN, control: true):
            _triggerNewChat,
        const SingleActivator(LogicalKeyboardKey.keyN, meta: true):
            _triggerNewChat,
      },
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: Scaffold(
          key: _scaffoldKey,
          // 手机档才挂抽屉；平板/桌面为 null。
          drawer: phone
              ? ShellCoverDrawer(
                  appName: _brand.appName,
                  selected: activeTarget,
                  workbenchCapabilities: workbenchCapabilities,
                  entries: entries,
                  auth: _auth,
                  onSelect: _select,
                  onOpenAccount: _openAccountAuth,
                  onOpenSettings: _openSettings,
                )
              : null,
          drawerScrimColor: const Color(0x52000000),
          drawerEdgeDragWidth: 20,
          drawerEnableOpenDragGesture: true,
          body: body,
        ),
      ),
    );
  }

  void _openDrawer() => _scaffoldKey.currentState?.openDrawer();

  void _toggleSidebar() {
    // 只有桌面档可折叠；平板固定 rail 64，手机没有 rail。
    if (navModeOf(MediaQuery.sizeOf(context).width) != NavMode.desktopSidebar) {
      return;
    }
    final bool next = !(_collapsedOverride ?? false);
    setState(() => _collapsedOverride = next);
    // 持久化：与主题同级（settings.json）
    unawaited(
        widget.themeController.store.set(_collapsedKey, next ? 'true' : 'false'));
  }

  Future<void> _loadSidebarState() async {
    try {
      final String? raw = await widget.themeController.store.get(_collapsedKey);
      if (!mounted || raw == null) {
        return;
      }
      setState(() => _collapsedOverride = raw == 'true');
    } on Object {
      // 读不到就用默认（宽窗展开 / 窄窗自动折叠），不影响启动。
    }
  }

  /// 对话设置与设置页**共享**同一个状态源（t86：一处改，两处立即见）
  late final ChatSettingsController _chatSettings = ChatSettingsController();

  /// 供应商列表（持久化到 settings.json，与设置页和对话页共享同一实例）。
  late final ProviderStore _providers;

  /// 共享的服务实例（t89）：ChatPage 与 SettingsPage 用**同一份**，不是各自 new。
  /// 构造失败不影响启动：降级为 null（设置页里账号/Key 显示为暂不可用）。
  SecretService? _secrets;
  AuthService? _auth;
  bool _wasSignedIn = false;

  void _initSharedServices() {
    try {
      _secrets = SecretService(dbPath: AppPaths.databasePath);
      unawaited(_secrets!.preload());
    } on Object {
      _secrets = null;
    }
    try {
      _auth = AuthService();
      _wasSignedIn = _auth!.signedIn;
      _auth!.addListener(_onAuthStateChanged);
      unawaited(_restoreAuthWithSavedServerUrl());
    } on Object {
      _auth = null;
    }
    _providers = ProviderStore(
      store: widget.themeController.store,
      secrets: _secrets,
    );
    unawaited(_providers.load());
  }

  void _onAuthStateChanged() {
    final AuthService? auth = _auth;
    if (auth == null) {
      return;
    }
    final bool nowSignedIn = auth.signedIn;
    if (_wasSignedIn && !nowSignedIn) {
      // Security invariant: signing out immediately locks all decrypted KB packs
      // and revokes persisted DEK leases on device.
      final KbPackEngine? engine = _kbPackEngine;
      if (engine != null) {
        unawaited(engine.lockAll(revokeLeases: true).then((_) {
          if (mounted) {
            unawaited(_kbPackController?.refresh(clearMessages: false));
          }
        }));
      }
    }
    _wasSignedIn = nowSignedIn;
  }

  Future<void> _restoreAuthWithSavedServerUrl() async {
    final AuthService? auth = _auth;
    if (auth == null) {
      return;
    }
    try {
      final String? savedUrl = await widget.themeController.store
          .get(AuthService.serverBaseUrlSettingsKey);
      if (savedUrl != null && savedUrl.trim().isNotEmpty) {
        auth.setServerBaseUrl(savedUrl);
      }
    } on Object {
      // 读不到则回退默认服务端地址
    }
    await auth.restore();
  }

  Future<void> _openAccountAuth() async {
    final AuthService? auth = _auth;
    if (auth == null) {
      return;
    }
    final bool ok = await showAccountAuthDialog(
      context: context,
      authService: auth,
      settingsStore: widget.themeController.store,
    );
    if (ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text(AuthS.signedInToast)),
      );
    }
  }

  void _triggerNewChat() {
    if (_selectedTarget.kind != ShellNavTargetKind.chat) {
      setState(() => _selectedTarget = const ShellNavTarget.chat());
    }
    _newChatSignal.value += 1;
  }

  @override
  void dispose() {
    _academicSearchClient?.close();
    _kbPackController?.dispose();
    _kbPackEngine?.dispose();
    _chatSessionStore?.dispose();
    if (_ownsFallbackDb) {
      _workbenchDb?.close();
    }
    _auth?.removeListener(_onAuthStateChanged);
    _auth?.dispose();
    _newChatSignal.dispose();
    _externalPromptNotifier.dispose();
    _chatSettings.dispose();
    _providers.dispose();
    super.dispose();
  }

  void _openSettings() {
    Navigator.of(context).push(
      SmoothPageRoute<void>(
        builder: (BuildContext context) => SettingsPage(
          controller: widget.themeController,
          settingsStore: widget.themeController.store,
          chatSettings: _chatSettings,
          providerStore: _providers,
          authService: _auth,
          secretService: _secrets,
        ),
      ),
    );
  }

  void _select(ShellNavTarget target) {
    setState(() => _selectedTarget = target);
    Navigator.of(context).maybePop();
  }
}
