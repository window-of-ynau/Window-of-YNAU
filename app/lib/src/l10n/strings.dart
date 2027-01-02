// #69：用户可见字符串的单一来源（zh-CN，默认且当前唯一语言）。
//
// 增量策略（不引入 gen-l10n / ARB）：
// - 所有新增与重构 UI 文案统一收口在 `lib/src/l10n/**`；
// - 其余旧文件在 `test/t7_i18n_strings_test.dart` 的 pending 白名单里登记（只许缩小，不许新增）。

class ThemeS {
  const ThemeS._();

  static const String studioLabel = '澄明现代';
  static const String studioHint = '柔和中性灰 + 静谧青绿';
  static const String deepSlateLabel = '深海夜幕';
  static const String deepSlateHint = '冷冽深蓝调 · 专注阅读';
  static const String warmPaperLabel = '暖纸书卷';
  static const String warmPaperHint = '米白纸面 + 陶土红强调';

  static const String modeSectionTitle = '外观模式';
  static const String modeSectionSubtitle = '默认跟随系统浅色 / 深色切换，全站实时同步';
  static const String modeSystem = '跟随系统';
  static const String modeLight = '浅色';
  static const String modeDark = '深色';

  static const String themeSectionTitle = '色彩主题';
  static const String themeSectionSubtitle = '切换即时生效，不中断当前对话与编辑状态';
  static const String currentInUse = '当前使用';

  static const String glassAuto = '自动';
  static const String glassFrosted = '磨砂';
  static const String glassLiquid = '液态';
  static const String glassFluid = '流体';
  static const String glassOff = '关闭';
}

class UiS {
  const UiS._();

  static const String copy = '复制';
  static const String copied = '已复制';
  static const String copyCode = '复制代码';
  static const String copyMessage = '复制回复';
  static const String scrollToBottom = '回到底部';
  static const String retry = '重试';
  static const String loading = '加载中…';
  static const String clear = '清空';
  static const String close = '关闭';
  static const String expandSidebar = '展开侧栏';
  static const String collapseSidebar = '折叠侧栏';
  static const String openNavMenu = '打开导航菜单';
  static const String closeNavMenu = '关闭导航菜单';
  static const String navSectionMain = '工作台';
  static const String navSectionCampus = '校园服务';
  static const String navChat = '对话';
  static const String navSettings = '设置';
  static const String assistantLabel = 'AI 助理';
  static const String userLabel = '你';
  static const String shortcutSendHint = 'Enter 发送 · Shift+Enter 换行';

  static String navSectionCampusCount(int count) => '$navSectionCampus · $count';
}

class AuthS {
  const AuthS._();

  static const String dialogTitle = '云端账号';
  static const String dialogSubtitle =
      '免费本地功能与自带 API Key 无需登录；自有账号用于云端套餐、托管搜索与加密知识包同步（与校务登录独立）。';
  static const String tabLogin = '登录';
  static const String tabRegister = '注册';
  static const String fieldEmail = '邮箱';
  static const String hintEmail = 'name@example.com';
  static const String fieldPassword = '密码';
  static const String hintPassword = '至少 6 位字符';
  static const String fieldConfirmPassword = '确认密码';
  static const String fieldInviteCode = '邀请码（可选）';
  static const String hintInviteCode = '如服务器开启邀请制再填写';
  static const String showPassword = '显示密码';
  static const String hidePassword = '隐藏密码';
  static const String advancedServerLabel = '云端服务地址设置';
  static const String fieldServerUrl = '服务端 Base URL';
  static const String hintServerUrl = 'http://127.0.0.1:8080';
  static const String actionLogin = '登录';
  static const String actionRegister = '创建账号';
  static const String actionSignOut = '退出登录';
  static const String actionSignInOrRegister = '登录 / 注册';
  static const String sidebarGuestTitle = '登录 / 注册';
  static const String sidebarGuestSubtitle = '本地与 BYOK 免登录可用';
  static const String sidebarPlanActive = '套餐生效中';
  static const String sidebarSignedIn = '已登录自有账号';
  static const String signOutConfirmTitle = '退出云端账号？';
  static const String signOutConfirmBody =
      '退出后仅清除云端登录令牌，本地对话、笔记、课表与 BYOK 配置不受影响。';
  static const String signedOutToast = '已退出云端账号';
  static const String signedInToast = '账号已登录';
  static const String errorInvalidEmail = '请输入有效的邮箱地址';
  static const String errorPasswordShort = '密码长度至少 6 位';
  static const String errorPasswordMismatch = '两次输入的密码不一致';
  static const String errorUnexpected = '操作未完成，请稍后重试';
  static const String errorRegisterUnsupported = '当前环境暂不支持注册';
  static const String errorInviteRequired = '当前开放阶段需要填写有效邀请码';
  static const String errorEmailExists = '该邮箱已注册，请直接登录';
  static const String errorRateLimited = '请求过于频繁，请稍后再试';
}

class SessionS {
  const SessionS._();

  static const String newChat = '新对话';
  static const String historyTooltip = '历史会话';
  static const String historyTitle = '历史会话';
  static const String historyEmptyTitle = '还没有历史会话';
  static const String historyEmptySub = '发送第一条消息后，会话会自动保存在本地数据库';
  static const String deleteSession = '删除会话';
  static const String untitledSession = '未命名对话';
  static const String localSearchTooltip = '搜索本地资料（不联网）';
}

class ChatS {
  const ChatS._();

  static const String statusTooltip = '状态与联网搜索';
  static const String more = '更多';
  static const String menuLocalSearch = '搜索本地资料（不联网）';
  static const String menuMemory = '记忆';
  static const String menuDiagnostics = '对话诊断';
  static const String menuClear = '清空当前对话历史';
  static const String inputHint = '输入问题，Enter 发送，Shift + Enter 换行…';
  static const String providerPlaceholder = '请选择或添加你的 Provider';
  static const String emptyHeadline = '今天想从哪儿开始？';
  static const String emptySubtitle = '对话问答、文献导读、分步辅导与论文写作，一站式完成。';
  static const String statusReady = '就绪';
  static const String statusStreaming = '正在生成…';
  static const String sendTooltip = '发送消息';
  static const String stopTooltip = '停止生成';

  static const List<String> v2Suggestions = <String>[
    '帮我拆解一篇论文的核心方法与实验结论',
    '针对微积分错题做一次分步苏格拉底辅导',
    '整理本学期课程与复习时间安排',
    '按 GB/T 7714 规范润色一段文献综述',
  ];

  static String protocolAutoLabel(String providerName) => '当前生效：自动（$providerName）';

  static String modelMigrationNote(String from, String to) => '已把旧模型名 $from 迁移为 $to';
}

class CampusS {
  const CampusS._();

  static const String portal = '教务门户';
  static const String scores = '成绩查询';
  static const String timetable = '我的课表';
  static const String library = '图书馆';
  static const String software = '正版软件';
  static const String captureCacheTooShort = '（过短）';
  static const String captureCacheNever = 'cardId: 尚未抓取过（需要先成功抓取一次课表，之后这里会显示缓存值）';
  static const String redacted = '<已脱敏>';

  static const String navBack = '后退';
  static const String navForward = '前进';
  static const String navReload = '刷新';
  static const String navHome = '回到入口首页';
  static const String localSessionBadge = '本机独立会话';
  static const String localSessionTooltip =
      '校务登录态与 Cookie 仅保存在本机 WebView 容器内，不上传云端';
  static const String blockedTargetUnknown = '未知地址';
  static const String dismissNotice = '关闭提示';
  static const String preparingWebView = '正在准备本地校务会话…';
  static const String loadErrorTitle = '页面暂时无法打开';
  static const String networkErrorHint = '无法连接到校务系统，请检查网络连接后重试';
  static const String certErrorHint = '校务系统安全证书异常，请检查网络环境或系统时间';
  static const String libraryIntranetHint =
      '图书馆系统位于校园内网（10.8.225.101:8013），校外访问请先连接学校 VPN';
  static const String webViewUnavailableHint =
      '当前环境未启用内嵌浏览器，无法在此直接加载网页';
  static const String retryLoad = '重新加载';

  static String blockedNavigationBanner(String target) =>
      '已拦截非校方地址导航：$target';

  static String httpErrorHint(int statusCode) =>
      '校务页面返回错误状态（HTTP $statusCode），请稍后重试';

  static String captureCacheSummary(String maskedCardId, String capturedAtLabel, String years) =>
      'cardId: $maskedCardId（来自上次抓取，缓存于 $capturedAtLabel） · 学期: $years';

  static String studentIdMasked(String masked) => '学号：$masked';

  static String nameMasked() => '姓名：$redacted';
}

class SettingsS {
  const SettingsS._();

  static const String pageTitle = '设置';
  static const String groupProviders = '供应商';
  static const String groupAccount = '账号';
  static const String groupAppearance = '外观';
  static const String groupPrivacy = '隐私与记忆';
  static const String groupAbout = '关于';

  static const String cloudAccountTitle = '云端套餐';
  static const String cloudAccountSignedOut = '未登录 · 可在对话页模型选择器中登录云端套餐';
  static const String cloudAccountSignedInPrefix = '已登录 · ';
  static const String statusSignedIn = '已登录';
  static const String statusSignedOut = '未登录';
  static const String chatSettingsViewInChat = '（在对话页查看）';
  static const String coreStatusPrefix = '端侧核心：';

  static String dataDirDefaultSubtitle(String dir) => '$dir（默认）';
  static String dataDirOverrideSubtitle(String dir, String sourceLabel) =>
      '$dir（覆盖：$sourceLabel）';
  static String portableModeSubtitle(String dir) => '数据在 $dir';
  static String versionSubtitle(String version, String buildLabel) =>
      '云农之窗 $version · $buildLabel';
  static String switchToThemeSemantics(String label) => '切换到$label主题';

  static const String glassTitle = '背景模糊（可选）';
  static const String glassEnabledSub = '默认关闭以保障高帧率；仅「深海夜幕」深色下可按需开启';
  static const String glassDisabledSub = '当前主题使用纯色扁平表面，零毛玻璃开销';

  static const String privacyCookieTitle = '校务会话仅存本机';
  static const String privacyCookieSub = 'WebView 登录态保留在本地私有目录，不上传云端';
  static const String privacyDbTitle = '统一本地数据库';
  static const String privacyDbSub = '对话、学习记忆、笔记与加密知识包均本地 SQLite 托管';

  static const String coreStatusTitle = '端侧核心';
  static const String dataDirTitle = '数据目录';
  static const String portableModeTitle = '便携/隔离模式';
  static const String versionTitle = '版本';
  static const String checkUpdate = 'v2 纯 Dart 架构';

  static const String addProvider = '添加供应商';
  static const String editProvider = '编辑供应商';
  static const String builtinPresets = '内置预设';
  static const String orCustom = '或自定义';
  static const String fieldName = '名称';
  static const String fieldBaseUrl = 'Base URL';
  static const String fieldApiKey = 'API Key';
  static const String keepBlankIfSaved = '已保存则留空不改';
  static const String fieldModels = '自定义模型（可选，逗号分隔）';
  static const String cancel = '取消';
  static const String save = '保存';
  static const String delete = '删除';
  static const String edit = '编辑';
  static const String alreadyAdded = '已添加';
  static const String selected = '已选择';
  static const String deleteConfirmBody = '只删除本机保存的配置与 Key，不影响账号。';
  static const String keySaved = 'Key 已保存';
  static const String keyBroken = 'Key 密文损坏，请重填';
  static const String keyMissing = '未配置 Key';
  static const String coreUnavailableSuffix = '端侧核心不可用';

  static String saveFailed(Object? failure) => '保存失败：$failure';

  static String deleteProviderTitle(String name) => '删除供应商「$name」？';

  static String providerSubtitle(
    String baseUrl, {
    required bool hasKey,
    required bool broken,
  }) =>
      '$baseUrl · ${!hasKey ? keyMissing : (broken ? keyBroken : keySaved)}';

  static String providerSubtitleCoreUnavailable(String baseUrl) =>
      '$baseUrl · $coreUnavailableSuffix';

  // security M3：清除校务登录态
  static const String clearCampusSession = '清除校务登录态';
  static const String schoolLoginStateTitle = '学校登录态（课表导入获得）';
  static const String schoolLoginStateSubtitle = '当前使用：从校务 WebView 会话取出，只存本机';
  static const String clearCampusSessionConfirm = '清除';
  static const String clearCampusSessionTitle = '清除校务登录态？';
  static const String clearCampusSessionBody =
      '会退出校务登录，下次抓取需重新登录；已入库的课表数据不受影响。';
  static const String clearingCampusSession = '清除中…';
  static const String clearCampusSessionSuccess = '校务登录态已清除';
  static const String clearSessionBadPath = '拒绝清除：会话目录不在数据根下';

  static String clearCampusSessionFailure(Object? error) => '清除失败：$error';
}

class CommonS {
  const CommonS._();

  static const String buildDev = '构建 dev';
  static const String localSaveFailed = '本地课表保存失败';

  static String buildCommit(String commit) => '构建 $commit';

  static String paperTextureLoadFailed(Object? error) => '纸纹加载失败，退回纯色：$error';
}

class ProtocolS {
  const ProtocolS._();

  static const String upstreamError = '上游返回错误';
  static const String geminiUnsupportedBaseUrl = '当前 base_url 不支持 Google Gemini 协议';
  static const String geminiUnsupportedUpstreamHint =
      '该上游不支持 Google Gemini 协议，请改用 OpenAI Completions 或配置 Gemini 端点';
}

class ShellS {
  const ShellS._();

  static const String drawerSectionFeatures = '功能';

  static String drawerSectionCampusCount(int count) => '校园 · $count';
}
