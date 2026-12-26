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

  static String navSectionCampusCount(int count) => '$navSectionCampus · $count';
}

class ChatS {
  const ChatS._();

  static const String statusTooltip = '状态与联网搜索';
  static const String more = '更多';
  static const String menuLocalSearch = '搜索本地资料（不联网）';
  static const String menuMemory = '记忆与知识库';
  static const String menuDiagnostics = '对话诊断';
  static const String menuClear = '清空当前对话历史';
  static const String inputHint = '输入问题，Enter 发送，Shift + Enter 换行…';
  static const String providerPlaceholder = '选择或配置模型供应商';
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

  static String captureCacheSummary(String maskedCardId, String capturedAtLabel, String years) =>
      'cardId: $maskedCardId（来自上次抓取，缓存于 $capturedAtLabel） · 学期: $years';

  static String studentIdMasked(String masked) => '学号：$masked';

  static String nameMasked() => '姓名：$redacted';
}

class SettingsS {
  const SettingsS._();

  static const String pageTitle = '设置';
  static const String groupProviders = '模型供应商';
  static const String groupAccount = '账号与会话';
  static const String groupAppearance = '外观与主题';
  static const String groupPrivacy = '隐私与数据';
  static const String groupAbout = '关于';

  static const String cloudAccountTitle = '套餐账号';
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

  static const String coreStatusTitle = '端侧引擎';
  static const String dataDirTitle = '数据目录';
  static const String portableModeTitle = '隔离数据模式';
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
