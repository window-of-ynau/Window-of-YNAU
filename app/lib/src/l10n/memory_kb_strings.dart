// Localized strings (zh-CN) for DSH-DCP compaction, L1/L2/L3 learner memory,
// and commercial encrypted KB pack management UI.
//
// All user-visible Chinese strings and Chinese extraction keywords for Wave 3
// Track 3A live here to keep `lib/src/**` strictly compliant with
// `test/t7_i18n_strings_test.dart`.

/// Chinese keyword tables and user-facing labels for DSH-DCP compaction.
class DcpS {
  const DcpS._();

  static const List<String> pendingKeywordsZh = <String>[
    '待办',
    '下一步',
    '需要继续',
    '后续处理',
    '尚未完成',
  ];

  static const List<String> errorKeywordsZh = <String>[
    '错误',
    '失败',
    '异常',
    '报错',
    '超时',
  ];

  static String compactionNotice({
    required int prunedCount,
    required int savedTokens,
    required String triggerReason,
  }) =>
      'dcp: 已压缩 $prunedCount 条历史（约省 $savedTokens tokens，触发：$triggerReason，0 次 LLM 调用）';

  static const String memoryRestoreDescription =
      '按 memory://<blob_id> 或 blob_id 恢复被 DCP 上下文压缩归档的完整工具输出或历史片段（支持分页读取）。';
  static const String memoryRestoreRefParam =
      '需要恢复的引用标识，例如 memory://dcp_xxxxxxxxxxxx 或裸 blob_id（必填）';
  static const String memoryRestoreOffsetParam = '起始字符偏移量（>= 0，默认 0）';
  static const String memoryRestoreMaxCharsParam = '本次最多返回的字符数（1-16000，默认 4000）';
  static const String memoryRestoreBadRef = 'memory_restore 缺少有效的 ref 参数';
  static const String memoryRestoreBadOffset = 'memory_restore 的 offset 必须为非负整数';
  static const String memoryRestoreBadMaxChars =
      'memory_restore 的 max_chars 必须为 1-16000 的整数';
  static const String memoryRestoreNoStore = '当前会话未配置本地数据库，无法恢复归档片段';

  static String memoryRestoreNotFound(String blobId) => '未找到归档片段：$blobId';

  static String memoryRestoreOkSummary({
    required String blobId,
    required int returnedChars,
    required int totalChars,
    required bool truncated,
  }) =>
      truncated
          ? '已恢复片段 $blobId（$returnedChars/$totalChars 字符，可继续分页读取）'
          : '已完整恢复片段 $blobId（$returnedChars/$totalChars 字符）';
}

/// User-facing strings for the L1/L2/L3 Learner Memory engine and profile UI.
class LearnerMemoryS {
  const LearnerMemoryS._();

  static const String sectionProfileTitle = 'L3 学习画像';
  static const String sectionProfileSubtitle =
      '记录你的专业背景、偏好与从 L2 汇总出的强弱项，仅存本机。';
  static const String sectionL2Title = 'L2 学习记忆条目';
  static const String sectionL2Subtitle =
      '按分类沉淀长期记忆，支持手动增删并一键汇总至 L3 画像。';
  static const String sectionL1Title = 'L1 近期学习活动';
  static const String sectionL1Subtitle =
      '记录近期自动汇总与学习事件，默认折叠以保持清爽。';

  static const String fieldMajor = '专业方向';
  static const String fieldMajorHint = '例如：农学 / 植物保护 / 计算机科学';
  static const String fieldFocusCourses = '重点课程';
  static const String fieldFocusCoursesHint = '例如：遗传学、高等数学、土壤学';
  static const String fieldStudyStyle = '学习风格';
  static const String fieldStudyStyleHint = '例如：先看公式推导，再配例题练习';
  static const String fieldCitationPreference = '引用偏好';
  static const String fieldCitationPreferenceHint = '例如：GB/T 7714 / APA / 标明教材页码';

  static const String consolidatedSummaryTitle = 'L2 自动汇总摘要';
  static const String consolidatedMasterySummary = '综合掌握摘要';
  static const String consolidatedWeakTopics = '薄弱知识点';
  static const String consolidatedMasteredTopics = '已掌握主题';
  static const String consolidatedPreferences = '学习偏好';
  static const String consolidatedGoals = '当前目标';

  static const String saveProfile = '保存画像';
  static const String consolidateFromL2 = '从 L2 汇总画像';
  static const String addItem = '新增条目';
  static const String delete = '删除';
  static const String cancel = '取消';
  static const String save = '保存';
  static const String confirmDeleteTitle = '删除这条学习记忆？';

  static const String profileSaved = '学习画像已保存到本机';
  static const String emptyL2Title = '暂无学习记忆条目';
  static const String emptyL2 = '当前分类下还没有学习记忆条目';
  static const String emptyL1 = '暂无近期学习活动记录';
  static const String untitled = '（无标题）';

  static const String dialogAddTitle = '新增学习记忆';
  static const String dialogKindLabel = '分类';
  static const String dialogTitleLabel = '主题 / 标题';
  static const String dialogContentLabel = '内容详情';
  static const String dialogTagsLabel = '标签（逗号分隔，可选）';
  static const String dialogConfidenceLabel = '置信度';

  static const String kindAll = '全部';
  static const String kindFact = '事实';
  static const String kindPreference = '偏好';
  static const String kindWeakness = '薄弱点';
  static const String kindMastery = '已掌握';
  static const String kindMistake = '错题/误区';
  static const String kindGoal = '学习目标';

  static String kindLabel(String kind) {
    switch (kind) {
      case 'fact':
        return kindFact;
      case 'preference':
        return kindPreference;
      case 'weakness':
        return kindWeakness;
      case 'mastery':
        return kindMastery;
      case 'mistake':
        return kindMistake;
      case 'goal':
        return kindGoal;
      default:
        return kindAll;
    }
  }

  static String profileConsolidated(int totalMatched) =>
      '已从 L2 汇总更新画像（涵盖 $totalMatched 条要点）';

  static String confidenceLabel(double confidence) =>
      '置信度 ${(confidence.clamp(0.0, 1.0) * 100).round()}%';

  static String eventsCountLabel(int count) => '共 $count 条活动';

  static String itemsCountLabel(int count) => '$count 条';
}

/// User-facing strings for the Commercial Encrypted KB Pack UI.
class KbPackS {
  const KbPackS._();

  static const String sectionRedeemTitle = '权益兑换';
  static const String sectionRedeemSubtitle = '输入激活码开通或续期商业加密知识包权限。';
  static const String sectionPacksTitle = '加密商业知识包';
  static const String sectionPacksSubtitle = '本地加密存储，按租约自动校验并按需解锁内存索引。';
  static const String sectionSearchTitle = '本地加密知识库检索';
  static const String sectionSearchSubtitle = '仅在当前已解锁的本地加密知识包内离线检索。';

  static const String redeemHint = '输入激活/兑换码';
  static const String redeemButton = '兑换';
  static const String redeeming = '兑换中…';
  static const String refreshTooltip = '刷新知识包状态';
  static const String emptyCodeError = '请输入有效的兑换码';
  static const String serverNotConfigured = '尚未配置知识包同步服务地址';

  static const String entitlementActive = '权益有效';
  static const String entitlementInactive = '未开通或已过期';

  static const String statusUnlocked = '已解锁';
  static const String statusLocked = '已锁定';
  static const String statusExpired = '租约已过期';
  static const String statusUninstalled = '未安装';
  static const String statusSignatureInvalid = '签名校验失败';

  static const String actionSync = '同步';
  static const String actionUnlock = '解锁';
  static const String actionLock = '锁定';

  static const String noPacksTitle = '暂无加密知识包';
  static const String noPacksInstalled = '暂无已安装或可用的加密知识包';
  static const String leaseExpired = '租约已过期，请同步续租';
  static const String leaseNone = '尚未获取租约';

  static const String searchHint = '在已解锁的加密知识包中检索…';
  static const String searchButton = '检索';
  static const String searchEmptyQuery = '请输入检索关键词';
  static const String noUnlockedPacksNotice =
      '当前没有已解锁的知识包。请先兑换激活码或同步解锁知识包后再进行本地检索。';
  static const String leaseExpiredSearchNotice =
      '本地知识包租约已过期，已自动锁定。请重新同步续租后再检索。';
  static const String noSearchHitsTitle = '未检索到匹配条目';
  static const String noSearchHits = '未在已解锁的知识包中检索到匹配条目';

  static const String signInToSyncTitle = '登录自有账号以兑换或同步商业知识包';
  static const String signInToSyncSubtitle = '免费本地功能无需登录；登录后可兑换激活码并获取 24–72h 本地解密租约。';
  static const String signInToSyncButton = '登录 / 注册';

  static const String toolKbSearchDescription =
      '检索本地已解锁的加密商业知识包（离线 FTS5，不上传云端）。当用户询问教材、课程笔记或专业知识包内容时优先调用。';
  static const String toolKbSearchQueryParam = '要检索的关键词或问题短语（必填，不能为空）';
  static const String toolKbSearchPackIdParam = '可选：限定只在指定 pack_id 的知识包内检索';
  static const String toolKbSearchLimitParam = '返回的最大结果条数（1-20，默认 5）';
  static const String toolKbSearchBadQuery = 'kb_search 缺少有效的 query 参数';
  static const String toolKbSearchBadPackId = 'kb_search 的 pack_id 必须是字符串';
  static const String toolKbSearchBadLimit = 'kb_search 的 limit 必须为 1-20 的整数';
  static const String toolKbSearchNoEngine = '当前会话未挂载本地加密知识包引擎';
  static const String toolKbSearchNoUnlocked =
      '当前没有已解锁的本地商业知识包；请先在「记忆与知识包」页解锁后再检索。';

  static String redeemSuccess(String planCode, String? expiryLabel) {
    final String plan = planCode.isEmpty ? '标准权益' : planCode;
    if (expiryLabel == null || expiryLabel.isEmpty) {
      return '兑换成功：$plan 已激活';
    }
    return '兑换成功：$plan（有效期至 $expiryLabel）';
  }

  static String syncSuccess(String packId, int version, int entryCount) =>
      '同步完成：$packId（v$version，共 $entryCount 条）';

  static String packLockedNotice(String packId) => '已锁定知识包 $packId，内存索引已清除';

  static String packUnlockedNotice(String packId) => '已解锁知识包 $packId';

  static String versionBadge(int version) => 'v$version';

  static String leaseRemainingDays(int days, int hours) =>
      '剩余租约 $days 天 $hours 小时';

  static String leaseRemainingHours(int hours, int minutes) =>
      '剩余租约 $hours 小时 $minutes 分钟';

  static String leaseRemainingMinutes(int minutes) => '剩余租约 $minutes 分钟';

  static String packAttribution(String packId) => '来源包：$packId';

  static String searchHitCount(int count) => '找到 $count 条相关结果';

  static String errorForCode(String code, String fallbackMessage) {
    switch (code) {
      case 'ENTITLEMENT_EXPIRED':
        return '订阅权益已过期，请重新兑换激活码';
      case 'LEASE_EXPIRED':
        return '知识包租约已过期，请重新同步续租';
      case 'SIGNATURE_INVALID':
        return '知识包签名校验失败，已拒绝写入';
      case 'PACK_LOCKED':
        return '知识包处于锁定状态，请先解锁或同步';
      case 'PACK_NOT_FOUND':
        return '未找到指定的知识包';
      case 'DECRYPT_FAILED':
        return '知识包解密失败，请重新同步';
      case 'UNAUTHORIZED':
        return '登录凭据无效或缺失，请重新登录';
      case 'BAD_INPUT':
        return fallbackMessage.isNotEmpty ? '输入参数无效：$fallbackMessage' : '输入参数无效';
      case 'NETWORK_ERROR':
        return '网络请求失败，请检查网络连接';
      case 'SERVER_ERROR':
        return '知识包服务暂时不可用，请稍后重试';
      default:
        return fallbackMessage.isNotEmpty ? fallbackMessage : '操作失败（$code）';
    }
  }
}

/// Tab labels and fallback messages for the 3-tab MemoryPage hub.
class MemoryHubS {
  const MemoryHubS._();

  static const String tabMemory = '记忆条目';
  static const String tabLearnerProfile = '学习画像';
  static const String tabKbPacks = '商业知识包';
  static const String unavailableLearnerProfile = '本地学习画像暂不可用';
  static const String unavailableKbPacks = '本地商业知识包引擎暂不可用';
}
