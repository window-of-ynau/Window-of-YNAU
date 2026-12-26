import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

// 云农之窗 · 客户端骨架（W1）
//
// 形态已定（ADR-07 / T-02）：**Flutter 原生 UI**，只在打开校务系统时内嵌 WebView。
// 所以这里看到的是原生导航 + 原生对话区，而不是"整个 App 是一层网页壳"。
//
// 本文件只负责结构与导航；真正的对话、课表、日程在后续里程碑接入 Rust 核心（FFI）。

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'src/brand/brand_config.dart';
import 'src/campus/campus_entries.dart';
import 'src/campus/session_clear.dart';
import 'src/campus/timetable_page.dart';
import 'src/capabilities/capability_registry.dart';
import 'src/capabilities/paper/academic_search_client.dart';
import 'src/capabilities/paper/paper_repository.dart';
import 'src/capabilities/paper/paper_workbench_page.dart';
import 'src/capabilities/reading/reading_page.dart';
import 'src/capabilities/reading/reading_service.dart';
import 'src/capabilities/tutor/tutor_page.dart';
import 'src/capabilities/tutor/tutor_service.dart';
import 'src/core/app_paths.dart';
import 'src/core/core_status.dart';
import 'src/core/db/personal_database.dart';
import 'src/core/kb/kb_engine.dart';
import 'src/core/memory/learner_memory_engine.dart';
import 'src/core/provider_store.dart';
import 'src/core/secrets/secure_secret_backend.dart';
import 'src/core/titlebar_service.dart';
import 'src/chat/chat_settings_section.dart';
import 'src/core/auth_service.dart';
import 'src/core/secret_service.dart';
import 'src/l10n/learning_strings.dart';
import 'src/l10n/memory_kb_strings.dart';
import 'src/memory/kb_pack_panel.dart';
import 'src/memory/learner_profile_panel.dart';
import 'src/theme/context_menu.dart';
import 'src/theme/file_settings_store.dart';
import 'src/chat/chat_page.dart';
import 'src/campus/webview_fetcher.dart';
import 'src/core/timetable_service.dart';
import 'src/settings/settings_page.dart';
import 'src/theme/theme_controller.dart';
import 'src/theme/paper_texture.dart';
import 'src/theme/glass_performance.dart';
import 'src/theme/themes.dart';
import 'src/theme/yunong_tokens.dart';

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
                      style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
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
        tokensFor(AppThemeId.deepGlass, Brightness.dark).glass != null;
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
            // P1-3：不再单独选明暗；主题自身决定（B 深蓝玻璃=深色，A/C=浅色）
      themeMode: _controller.themeId == AppThemeId.deepGlass
          ? ThemeMode.dark
          : ThemeMode.light,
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

/// 导航档位（#90 分层导航）：**这是三种布局，不是一套布局的缩放**。
///
/// - 手机 `<600`：无 rail，`Scaffold.drawer` 全高抽屉（汉堡在状态行左侧）；
/// - 折叠屏/平板 `600–839`：常驻 rail 64；
/// - 桌面 `≥840`：侧栏 224（展开）/ 64（折叠）。
///
/// 纯函数集中判档，避免 `width < 600` 这种散落判断再次混用"折叠侧栏"和"手机布局"。
enum NavMode { phoneDrawer, tabletRail, desktopSidebar }

NavMode navModeOf(double width) {
  if (width < _HomeShellState.kPhoneBreakpoint) {
    return NavMode.phoneDrawer;
  }
  if (width < _HomeShellState.kWideBreakpoint) {
    return NavMode.tabletRail;
  }
  return NavMode.desktopSidebar;
}

enum _NavTargetKind { chat, capability, campus }

@immutable
class _NavTarget {
  const _NavTarget.chat()
      : kind = _NavTargetKind.chat,
        capabilityId = CapabilityId.chat,
        campusEntry = null;

  const _NavTarget.capability(CapabilityId id)
      : kind = _NavTargetKind.capability,
        capabilityId = id,
        campusEntry = null;

  const _NavTarget.campus(CampusEntry entry)
      : kind = _NavTargetKind.campus,
        capabilityId = null,
        campusEntry = entry;

  final _NavTargetKind kind;
  final CapabilityId? capabilityId;
  final CampusEntry? campusEntry;

  @override
  bool operator ==(Object other) =>
      other is _NavTarget &&
      other.kind == kind &&
      other.capabilityId == capabilityId &&
      other.campusEntry == campusEntry;

  @override
  int get hashCode => Object.hash(kind, capabilityId, campusEntry);
}

Key _capabilityNavKey(CapabilityId id) => switch (id) {
      CapabilityId.reading => const Key('nav-cap-reading'),
      CapabilityId.tutor => const Key('nav-cap-tutor'),
      CapabilityId.paperWorkbench => const Key('nav-cap-paper'),
      CapabilityId.memoryKb => const Key('nav-cap-memory'),
      CapabilityId.chat => const Key('nav-cap-chat'),
      CapabilityId.timetable => const Key('nav-cap-timetable'),
      CapabilityId.campusPortal => const Key('nav-cap-campus'),
    };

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

  PersonalDatabase? _workbenchDb;
  bool _ownsFallbackDb = false;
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

  _NavTarget _selectedTarget = const _NavTarget.chat();

  /// t117：侧栏折叠状态。
  ///
  /// `null` = 用户从未手动设置过 → 窄窗（< 600）自动折叠；手动设置过则一直尊重它。
  bool? _collapsedOverride;
  static const String _collapsedKey = 'sidebar.collapsed';
  /// #90 分层导航常量（v0.9.2 定稿，见 design/android-adaptive-nav.md §9）。
  static const double kSidebarWidth = 224;
  static const double kRailWidth = 64;
  static const double kPhoneBreakpoint = 600;
  static const double kWideBreakpoint = 840;

  /// 统一 64dp 图标列：汉堡 / 侧栏项 / 底部设置的图标中心都在 x = 32。
  static const double kIconColumn = 64;

  /// t172：顶部只剩一行状态行（高度 40–44，按 owner 要求固定 44）。
  static const double kStatusRowHeight = 44;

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
    _kbPackController = KbPackController(engine: engine);
    return _kbPackController!;
  }

  void _askAiFromWorkbench(String prompt) {
    final String trimmed = prompt.trim();
    if (trimmed.isEmpty) {
      return;
    }
    setState(() => _selectedTarget = const _NavTarget.chat());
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
    required _NavTarget target,
    required bool isDesktopSurface,
    required Widget? phoneMenu,
    required Widget? phoneSettings,
  }) {
    if (target.kind == _NavTargetKind.campus && target.campusEntry != null) {
      return _CampusPane(
        entry: target.campusEntry!,
        statusLeading: phoneMenu,
        statusTrailing: phoneSettings,
      );
    }
    if (target.kind == _NavTargetKind.capability) {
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
          return _MemoryKbHubPane(
            learnerEngine: _ensureLearnerMemoryEngine(),
            kbController: _ensureKbPackController(),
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

    _NavTarget activeTarget = _selectedTarget;
    if (activeTarget.kind == _NavTargetKind.capability) {
      final bool stillVisible = workbenchCapabilities.any(
        (CapabilityDescriptor d) => d.id == activeTarget.capabilityId,
      );
      if (!stillVisible) {
        activeTarget = const _NavTarget.chat();
      }
    } else if (activeTarget.kind == _NavTargetKind.campus &&
        (activeTarget.campusEntry == null ||
            !entries.contains(activeTarget.campusEntry))) {
      activeTarget = const _NavTarget.chat();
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
    final Widget? phoneMenu = phone ? _PhoneMenuButton(onTap: _openDrawer) : null;
    final Widget? phoneSettings = phone ? _PhoneSettingsButton(onTap: _openSettings) : null;

    final Widget panes = IndexedStack(
      index: activeTarget.kind == _NavTargetKind.chat ? 0 : 1,
      children: <Widget>[
        _ChatPane(
          chatSettings: _chatSettings,
          providerStore: _providers,
          secrets: _secrets,
          auth: _auth,
          statusLeading: phoneMenu,
          statusTrailing: phoneSettings,
          externalPromptNotifier: _externalPromptNotifier,
          onExternalPromptConsumed: _clearExternalPrompt,
        ),
        if (activeTarget.kind == _NavTargetKind.chat)
          const SizedBox.shrink()
        else
          _buildActiveNonChatPane(
            target: activeTarget,
            isDesktopSurface: isDesktopSurface,
            phoneMenu: phoneMenu,
            phoneSettings: phoneSettings,
          ),
      ],
    );

    final double sideWidth = tablet
        ? kRailWidth
        : (collapsed ? kRailWidth : kSidebarWidth);

    // 平板 / 桌面：常驻侧栏（平板固定 rail 64；桌面 224/64）。
    final Widget rail = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // t25 F5：平板档 rail 常驻，汉堡没有可折叠对象 → 不渲染（不做死按钮）。
        if (!tablet)
          SizedBox(
            height: kStatusRowHeight,
            // Column 的 crossAxisAlignment.stretch 会把子项拉到整栏宽 —— 用 Align 包一层，
            // 让 64dp 图标列保持 64（汉堡图标中心 x=32，与侧栏项同一竖线）。
            child: Align(
              alignment: Alignment.centerLeft,
              child: _IconColumnButton(
                buttonKey: const Key('sidebar-toggle'),
                icon: collapsed ? Icons.menu : Icons.menu_open,
                tooltip: collapsed ? '展开侧栏' : '折叠侧栏',
                onTap: _toggleSidebar,
              ),
            ),
          ),
        Expanded(
          child: _Sidebar(
            collapsed: collapsed,
            narrow: tablet,
            width: sideWidth,
            selected: activeTarget,
            workbenchCapabilities: workbenchCapabilities,
            entries: entries,
            onSelect: _select,
            onToggle: _toggleSidebar,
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
          SizedBox(
            width: sideWidth,
            child: Material(
              color: tokens.surface,
              child: SafeArea(
                top: true,
                bottom: true,
                left: false,
                right: false,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 180),
                  child: rail,
                ),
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

    return Scaffold(
      key: _scaffoldKey,
      // 手机档才挂抽屉；平板/桌面为 null。
      drawer: phone
          ? _CoverDrawer(
              appName: _brand.appName,
              selected: activeTarget,
              workbenchCapabilities: workbenchCapabilities,
              entries: entries,
              onSelect: _select,
              onOpenSettings: _openSettings,
            )
          : null,
      drawerScrimColor: const Color(0x52000000),
      drawerEdgeDragWidth: 20,
      drawerEnableOpenDragGesture: true,
      body: body,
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
    unawaited(widget.themeController.store.set(_collapsedKey, next ? 'true' : 'false'));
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

  void _initSharedServices() {
    try {
      _secrets = SecretService(dbPath: AppPaths.databasePath);
      unawaited(_secrets!.preload());
    } on Object {
      _secrets = null;
    }
    try {
      _auth = AuthService();
      unawaited(_auth!.restore());
    } on Object {
      _auth = null;
    }
    _providers = ProviderStore(
      store: widget.themeController.store,
      secrets: _secrets,
    );
    unawaited(_providers.load());
  }

  @override
  void dispose() {
    _academicSearchClient?.close();
    _kbPackController?.dispose();
    _kbPackEngine?.dispose();
    if (_ownsFallbackDb) {
      _workbenchDb?.close();
    }
    _externalPromptNotifier.dispose();
    _chatSettings.dispose();
    _providers.dispose();
    super.dispose();
  }

  void _openSettings() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => SettingsPage(
          controller: widget.themeController,
          chatSettings: _chatSettings,
          providerStore: _providers,
          authService: _auth,
          secretService: _secrets,
        ),
      ),
    );
  }

  void _select(_NavTarget target) {
    setState(() => _selectedTarget = target);
    Navigator.of(context).maybePop();
  }
}

/// 对话主区：真正的流式对话（`ChatPage`）。
class _ChatPane extends StatelessWidget {
  const _ChatPane({
    required this.chatSettings,
    required this.providerStore,
    this.secrets,
    this.auth,
    this.statusLeading,
    this.statusTrailing,
    this.externalPromptNotifier,
    this.onExternalPromptConsumed,
  });

  final ChatSettingsController chatSettings;
  final ProviderStore providerStore;
  final SecretService? secrets;
  final AuthService? auth;
  final Widget? statusLeading;
  final Widget? statusTrailing;
  final ValueListenable<String?>? externalPromptNotifier;
  final VoidCallback? onExternalPromptConsumed;

  @override
  Widget build(BuildContext context) => ChatPage(
        dbPath: AppPaths.databasePath,
        chatSettings: chatSettings,
        providerStore: providerStore,
        secretService: secrets,
        authService: auth,
        statusLeading: statusLeading,
        statusTrailing: statusTrailing,
        externalPromptNotifier: externalPromptNotifier,
        onExternalPromptConsumed: onExternalPromptConsumed,
      );
}

/// 记忆与加密知识包聚合工作台（L1/L2/L3 学习画像 + 本地商业知识包）。
class _MemoryKbHubPane extends StatefulWidget {
  const _MemoryKbHubPane({
    required this.learnerEngine,
    required this.kbController,
    this.statusLeading,
    this.statusTrailing,
  });

  final LearnerMemoryEngine learnerEngine;
  final KbPackController kbController;
  final Widget? statusLeading;
  final Widget? statusTrailing;

  @override
  State<_MemoryKbHubPane> createState() => _MemoryKbHubPaneState();
}

class _MemoryKbHubPaneState extends State<_MemoryKbHubPane> {
  int _tabIndex = 0;

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    return Column(
      key: const Key('memory-kb-hub'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(
          height: _HomeShellState.kStatusRowHeight,
          child: Material(
            color: tokens.surface,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: <Widget>[
                  if (widget.statusLeading != null) ...<Widget>[
                    widget.statusLeading!,
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      CapabilityS.memoryKbTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context)
                          .textTheme
                          .titleSmall
                          ?.copyWith(color: tokens.ink),
                    ),
                  ),
                  if (widget.statusTrailing != null) widget.statusTrailing!,
                ],
              ),
            ),
          ),
        ),
        Container(height: 1, color: tokens.hairline),
        Material(
          color: tokens.surface,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: <Widget>[
                  _HubTabChip(
                    buttonKey: const Key('memory-hub-tab-learner'),
                    label: LearnerMemoryS.sectionProfileTitle,
                    selected: _tabIndex == 0,
                    onTap: () => setState(() => _tabIndex = 0),
                  ),
                  const SizedBox(width: 8),
                  _HubTabChip(
                    buttonKey: const Key('memory-hub-tab-kb'),
                    label: KbPackS.sectionPacksTitle,
                    selected: _tabIndex == 1,
                    onTap: () => setState(() => _tabIndex = 1),
                  ),
                ],
              ),
            ),
          ),
        ),
        Container(height: 1, color: tokens.hairline),
        Expanded(
          child: _tabIndex == 0
              ? LearnerProfilePanel(engine: widget.learnerEngine)
              : KbPackPanel(controller: widget.kbController),
        ),
      ],
    );
  }
}

class _HubTabChip extends StatelessWidget {
  const _HubTabChip({
    required this.buttonKey,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final Key buttonKey;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    return Material(
      color: selected ? tokens.accentWash : Colors.transparent,
      borderRadius: BorderRadius.circular(tokens.radiusS),
      child: InkWell(
        key: buttonKey,
        onTap: onTap,
        borderRadius: BorderRadius.circular(tokens.radiusS),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(tokens.radiusS),
            border: Border.all(
              color: selected ? tokens.accent : tokens.hairline,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? tokens.ink : tokens.inkSoft,
            ),
          ),
        ),
      ),
    );
  }
}

/// 校务入口（后续替换为真实 WebView；Cookie 只留在本机，ADR-11）。
class _CampusPane extends StatelessWidget {
  const _CampusPane({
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
    // 课表入口：真实链路（WebView 抓取 / 调试导入 → Rust 解析 → SQLite → 列表）
    final Widget page;
    if (entry == CampusEntry.timetable) {
      page = TimetablePage(service: _service, fetcher: _fetcher);
    } else {
      // t52 P0-2：其余入口显示**自己的占位页**（带 URL），绝不能落到对话页
      page = _EntryPlaceholder(entry: entry);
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
          height: _HomeShellState.kStatusRowHeight,
          child: Material(
            color: tokens.surface,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: <Widget>[
                  if (statusLeading != null) ...<Widget>[statusLeading!, const SizedBox(width: 4)],
                  Expanded(
                    child: Text(
                      entry.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(color: tokens.ink),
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

/// 校务入口占位页（WebView 接入前的兜底；**绝不显示对话页**）。
class _EntryPlaceholder extends StatelessWidget {
  const _EntryPlaceholder({required this.entry});

  final CampusEntry entry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            const Icon(Icons.public, size: 56),
            const SizedBox(height: 12),
            Text(entry.label, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            SelectableText(entry.url, style: const TextStyle(fontSize: 12)),
            const SizedBox(height: 16),
            const Text(
              '该入口暂为占位页（后续在此内嵌 WebView）',
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

/// 抽屉里的分组小标题（overline 层：10px + 字距）。
/// 可折叠侧栏（t117，B 方案）。
///
/// 展开 256 / 折叠 64（rail 只留图标 + tooltip），用 `AnimatedContainer` 做平滑过渡。
/// 底部「设置」在两种形态下都可用（rail 态是带 tooltip 的图标按钮）。
/// t174：64dp 图标列里的 40×40 按钮（汉堡 / 侧栏项共用同一条竖线，中心 x=32）。
class _IconColumnButton extends StatelessWidget {
  const _IconColumnButton({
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
      width: _HomeShellState.kIconColumn,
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
            style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            tooltip: tooltip,
            onPressed: onTap,
            icon: Icon(icon, color: tokens.inkSoft),
          ),
        ),
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.collapsed,
    required this.narrow,
    required this.width,
    required this.selected,
    required this.workbenchCapabilities,
    required this.entries,
    required this.onSelect,
    required this.onToggle,
    required this.onOpenSettings,
  });

  final bool collapsed;

  /// 窄屏（<600）：恒定 rail，不需要文字区。
  final bool narrow;

  /// 目标宽度（224 / 200 / 64）。
  final double width;
  final _NavTarget selected;
  final List<CapabilityDescriptor> workbenchCapabilities;
  final List<CampusEntry> entries;
  final ValueChanged<_NavTarget> onSelect;
  final VoidCallback onToggle;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {

    return AnimatedContainer(
      key: const Key('app-sidebar'),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      width: width,
      color: context.tokens.surface,
      // 宽度动画期间内容始终按**当前目标宽度**布局再裁切，避免 ListTile 在中间宽度触发横向溢出。
      //
      // t132（阻塞一）根因：这里曾经固定把内容按 256 布局、rail 态（容器 64）再裁切 ——
      // `IconButton` 在 256 宽度里**居中**，图标落在 x≈128，被 64px 裁切区切掉，
      // 视觉上只剩一个纯色块（与主题无关，所以换主题也一样）。
      // 现在 rail 态内容按 64 布局，图标回到可视区中央。
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.centerLeft,
          minWidth: width,
          maxWidth: width,
          child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // t123：侧栏头部不再重复应用名，也不再放第二个「<」——顶栏汉堡就是唯一的折叠开关。

          Expanded(
            child: ListView(
              padding: EdgeInsets.zero,
              children: <Widget>[
                if (!narrow && !collapsed) const _DrawerSectionLabel(text: '功能'),
                _SidebarItem(
                  collapsed: narrow || collapsed,
                  icon: Icons.chat_bubble_outline,
                  label: '对话',
                  selected: selected.kind == _NavTargetKind.chat,
                  onTap: () => onSelect(const _NavTarget.chat()),
                ),
                if (workbenchCapabilities.isNotEmpty) ...<Widget>[
                  if (!narrow && !collapsed)
                    const _DrawerSectionLabel(text: CapabilityS.categoryLearning),
                  for (final CapabilityDescriptor cap in workbenchCapabilities)
                    _SidebarItem(
                      buttonKey: _capabilityNavKey(cap.id),
                      collapsed: narrow || collapsed,
                      icon: cap.icon,
                      label: cap.title,
                      selected: selected == _NavTarget.capability(cap.id),
                      onTap: () => onSelect(_NavTarget.capability(cap.id)),
                    ),
                ],
                if (entries.isNotEmpty) ...<Widget>[
                  if (!narrow && !collapsed)
                    _DrawerSectionLabel(text: '校园 · ${entries.length}'),
                  for (final CampusEntry entry in entries)
                    _SidebarItem(
                      collapsed: narrow || collapsed,
                      icon: entry.icon,
                      label: entry.label,
                      selected: selected == _NavTarget.campus(entry),
                      onTap: () => onSelect(_NavTarget.campus(entry)),
                    ),
                ],
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: _SidebarItem(
              buttonKey: const Key('sidebar-settings'),
              collapsed: narrow || collapsed,
              icon: Icons.settings_outlined,
              label: '设置',
              selected: false,
              onTap: onOpenSettings,
            ),
          ),
          ],
        ),
      ),
    ),
    );
  }
}

/// 侧栏的一项：展开是 ListTile，折叠是带 tooltip 的图标。
class _SidebarItem extends StatelessWidget {
  const _SidebarItem({
    this.buttonKey,
    required this.collapsed,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final bool collapsed;

  /// 验收用：把 key 打在**图标按钮**上，`getCenter().dx` 才是图标中心（x=32）。
  final Key? buttonKey;

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    // #84：默认 inkSoft，选中 ink（不再恒 inkSoft）。
    final Color iconColor = selected ? tokens.ink : tokens.inkSoft;
    final Widget button = SizedBox(
      width: 40,
      height: 40,
      child: IconButton(
        key: buttonKey,
        padding: EdgeInsets.zero,
        iconSize: 20,
        constraints: const BoxConstraints.tightFor(width: 40, height: 40),
        style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
        tooltip: label,
        onPressed: onTap,
        isSelected: selected,
        icon: Icon(icon, color: iconColor),
      ),
    );
    // 64dp 图标列：40×40 按钮居中（图标 20）→ 图标中心 x = 32；
    // 选中时左缘 3×24 强调条（rail 与侧栏展开共用同一套语言）。
    final Widget iconColumn = SizedBox(
      width: _HomeShellState.kIconColumn,
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          if (selected)
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                width: 3,
                height: 24,
                decoration: BoxDecoration(
                  color: tokens.accent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          Center(child: button),
        ],
      ),
    );
    if (collapsed) {
      return iconColumn;
    }
    return Material(
      color: selected ? tokens.surfaceAlt : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Row(
          children: <Widget>[
            iconColumn,
            // 展开态文字起点 x = 64 图标列 + 8 = 72
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: selected ? tokens.ink : tokens.inkSoft,
                        fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
class _DrawerSectionLabel extends StatelessWidget {
  const _DrawerSectionLabel({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return Padding(
      padding: const EdgeInsets.fromLTRB(56, 12, 16, 4),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: t.inkSoft,
          fontSize: 10,
          fontWeight: FontWeight.w600,
          letterSpacing: 1.2,
        ),
      ),
    );
  }
}

/// t25 F4/F6：手机档的状态行按钮（汉堡 / ⚙），由 HomeShell 注入各 pane 已有顶栏。
/// 它们自身不是一行，只是 44×44 的按钮，避免「两条顶栏」白吃竖向空间。
class _PhoneMenuButton extends StatelessWidget {
  const _PhoneMenuButton({required this.onTap});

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
          tooltip: '打开导航菜单',
          onPressed: onTap,
          icon: Icon(Icons.menu, color: context.tokens.inkSoft),
        ),
      );
}

class _PhoneSettingsButton extends StatelessWidget {
  const _PhoneSettingsButton({required this.onTap});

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
          tooltip: '设置',
          onPressed: onTap,
          icon: Icon(Icons.settings_outlined, color: context.tokens.inkSoft),
        ),
      );
}

/// 手机档全高覆盖抽屉（#90 方案 A）：宽 `min(320, w−56)`、行高 44、选中 `surfaceAlt` + 3dp 强调条。
///
/// 结构照 `design/android-adaptive-nav.md` §2：品牌行 44 + 分组标签 + 导航项 + 底部设置。
class _CoverDrawer extends StatelessWidget {
  const _CoverDrawer({
    required this.appName,
    required this.selected,
    required this.workbenchCapabilities,
    required this.entries,
    required this.onSelect,
    required this.onOpenSettings,
  });

  final String appName;
  final _NavTarget selected;
  final List<CapabilityDescriptor> workbenchCapabilities;
  final List<CampusEntry> entries;
  final ValueChanged<_NavTarget> onSelect;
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
          final void Function() close = () => Scaffold.of(ctx).closeDrawer();
          return DecoratedBox(
            decoration: BoxDecoration(
              border: Border(right: BorderSide(color: tokens.hairline)),
            ),
            child: Column(
              children: <Widget>[
                SizedBox(
                  height: _HomeShellState.kStatusRowHeight,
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
                          tooltip: '关闭导航菜单',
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
                      _drawerSectionLabel(ctx, tokens, '功能'),
                      _drawerRow(
                        context,
                        tokens,
                        rowKey: const Key('drawer-item-chat'),
                        icon: Icons.chat_bubble_outline,
                        label: '对话',
                        selected: selected.kind == _NavTargetKind.chat,
                        onTap: () {
                          onSelect(const _NavTarget.chat());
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
                            rowKey: _capabilityNavKey(cap.id),
                            icon: cap.icon,
                            label: cap.title,
                            selected:
                                selected == _NavTarget.capability(cap.id),
                            onTap: () {
                              onSelect(_NavTarget.capability(cap.id));
                              close();
                            },
                          ),
                      ],
                      if (entries.isNotEmpty) ...<Widget>[
                        _drawerSectionLabel(
                          ctx,
                          tokens,
                          '校园 · ${entries.length}',
                        ),
                        for (final CampusEntry entry in entries)
                          _drawerRow(
                            context,
                            tokens,
                            rowKey: Key('drawer-item-${entry.name}'),
                            icon: entry.icon,
                            label: entry.label,
                            selected: selected == _NavTarget.campus(entry),
                            onTap: () {
                              onSelect(_NavTarget.campus(entry));
                              close();
                            },
                          ),
                      ],
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: _drawerRow(
                    context,
                    tokens,
                    rowKey: const Key('drawer-item-settings'),
                    icon: Icons.settings_outlined,
                    label: '设置',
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

  Widget _drawerSectionLabel(BuildContext context, YunongTokens tokens, String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Text(
          text,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: tokens.inkSoft,
                fontSize: 10,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.2,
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
    return Semantics(
      selected: selected,
      button: true,
      label: label,
      child: SizedBox(
        height: 44,
        child: Material(
          color: selected ? tokens.surfaceAlt : Colors.transparent,
          child: InkWell(
            key: rowKey,
            onTap: onTap,
            child: Stack(
              children: <Widget>[
                if (selected)
                  Positioned(
                    left: 0,
                    top: 10,
                    bottom: 10,
                    child: Container(
                      width: 3,
                      decoration: BoxDecoration(
                        color: tokens.accent,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                Row(
                  children: <Widget>[
                    const SizedBox(width: 16),
                    Icon(icon, size: 20, color: selected ? tokens.ink : tokens.inkSoft),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          color: selected ? tokens.ink : tokens.inkSoft,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
