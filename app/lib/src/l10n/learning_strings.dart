// Learning / Reading / Tutor / Capability localized strings (zh-CN).
//
// Single source of truth for all user-visible Chinese strings in
// `lib/src/capabilities/**` (enforced by `test/t7_i18n_strings_test.dart`).

/// Capability registry labels and descriptions.
class CapabilityS {
  const CapabilityS._();

  static const String categoryCore = '核心对话';
  static const String categoryLearning = '伴学与记忆';
  static const String categoryAcademic = '学术研究';
  static const String categoryCampus = '校园与日程';

  static const String chatTitle = '智能对话';
  static const String chatSubtitle = '多模型本地优先对话与工具调用';

  static const String readingTitle = '伴读讲义';
  static const String readingSubtitle = '双栏讲义精读、要点提取与批注检索';
  static const String readingMobileSubtitle = '讲义速览与随手批注';

  static const String tutorTitle = '分步助教';
  static const String tutorSubtitle = '苏格拉底分步引导、自测出题与错题掌握度';
  static const String tutorMobileSubtitle = '错题复习队列与轻量速测';

  static const String paperWorkbenchTitle = '论文工作台';
  static const String paperWorkbenchSubtitle = '文献检索、引文管理与协作写作（桌面端专属）';

  static const String memoryKbTitle = '记忆与知识包';
  static const String memoryKbSubtitle = '三层学习记忆与本地加密知识包检索';

  static const String timetableTitle = '本地课表';
  static const String timetableSubtitle = '学期课程表与日程管理';

  static const String campusPortalTitle = '教务门户';
  static const String campusPortalSubtitle = '校务入口与课表同步适配器';
}

/// Companion reading strings.
class ReadingS {
  const ReadingS._();

  static const String pageTitle = '伴读讲义';
  static const String addHandout = '导入讲义';
  static const String importLocalFile = '导入本地文件';
  static const String importingLocalFile = '正在读取…';
  static const String importLocalFileHint = '导入本地 .md、.markdown 或 .txt 文件（最大 2 MB）';
  static const String searchHint = '搜索讲义与批注…';
  static const String searchAction = '搜索';
  static const String clearSearch = '清除搜索';
  static const String documentsHeader = '讲义列表';
  static const String outlineHeader = '章节大纲';
  static const String keyTermsHeader = '核心术语';
  static const String annotationsHeader = '伴读批注';
  static const String addNote = '写批注';
  static const String askAi = '问助教';
  static const String backToList = '返回列表';
  static const String deleteDocument = '删除讲义';
  static const String deleteNote = '删除批注';
  static const String cancel = '取消';
  static const String save = '保存';
  static const String delete = '删除';
  static const String confirmDeleteDocTitle = '删除这份讲义？';
  static const String confirmDeleteDocBody = '将同时删除关联的伴读批注与本地检索索引。';
  static const String emptyDocumentsTitle = '还没有导入讲义';
  static const String emptyDocumentsBody = '导入 Markdown 或纯文本课件，即可自动拆解目录、提取术语并记录批注。';
  static const String emptySearchResult = '没有找到匹配的讲义或批注';
  static const String emptyNotes = '本节暂无批注，记录一条思考或疑问吧。';
  static const String defaultSectionHeading = '全文内容';
  static const String untitledDocument = '未命名讲义';
  static const String uncategorizedCourse = '未分类课程';

  static const String fieldTitle = '讲义标题';
  static const String fieldTitleHint = '例如：植物生理学第 3 章光合作用';
  static const String fieldCourse = '课程标签（可选）';
  static const String fieldCourseHint = '例如：植物生理学';
  static const String fieldBody = '讲义正文（支持 Markdown 标题与加粗）';
  static const String fieldBodyHint = '# 第一节 概述\n**光合作用**：植物利用光能合成有机物的过程…';
  static const String fieldQuote = '摘录原文（可选）';
  static const String fieldNote = '你的批注或疑问';
  static const String fieldNoteHint = '记录重点、推导步骤或想向 AI 提问的困惑…';
  static const String validationRequired = '请填写标题和讲义正文';
  static const String validationNoteRequired = '请填写批注内容';
  static const String loadError = '读取讲义失败，请稍后重试';
  static const String quickNoteSheetTitle = '本节批注';
  static const String showNotesPanel = '显示批注栏';
  static const String hideNotesPanel = '收起批注栏';
  static const String emptyNotesTitle = '暂无伴读批注';
  static const String noDocumentSelected = '请选择一份讲义开始阅读';

  static String importFileSuccess(String title) => '已导入本地讲义《$title》';
  static String importFileUtf8Warning(String title) =>
      '已导入《$title》（检测到非 UTF-8 字符，已容错替换）';
  static const String importErrorUnsupportedExtension =
      '仅支持导入 .md、.markdown 或 .txt 文本文件';
  static const String importErrorFileTooLarge = '文件大小超过 2 MB 上限，无法导入';
  static const String importErrorEmptyFile = '文件内容为空，无法导入';
  static const String importErrorBinaryOrUnreadable =
      '检测到二进制或不可读内容，无法作为讲义导入';
  static const String importErrorIo = '读取本地文件失败，请重试';

  static String sectionCount(int count) => '$count 节';
  static String noteCount(int count) => '$count 条批注';
  static String searchResultCount(int count) => '找到 $count 条结果';
  static String searchHitDocBadge = '讲义';
  static String searchHitNoteBadge = '批注';

  static String promptContextHeader(String title, String courseTag, String sectionHeading) {
    final String coursePart = courseTag.isEmpty ? '' : '（课程：$courseTag）';
    return '【伴读上下文】讲义：《$title》$coursePart · 章节：$sectionHeading';
  }

  static String promptKeyTermsLine(List<String> terms) => '【核心术语】${terms.join('、')}';
  static String promptExcerptHeader = '【当前章节正文】';
  static String promptNotesHeader = '【我的伴读批注】';
  static String promptAskFooter = '请基于以上讲义片段为我讲解重点、指出易错点，并先提出一个检验理解的小问题。';
}

/// DeepTutor-inspired guided solver, quiz & mastery strings.
class TutorS {
  const TutorS._();

  static const String pageTitle = '分步助教';
  static const String refreshTooltip = '刷新数据';
  static const String tabGuided = '分步解题';
  static const String tabQuiz = '互动自测';
  static const String tabMistakes = '错题与掌握度';
  static const String tabReviewQueue = '复习队列';
  static const String tabQuickQuiz = '轻量速测';
  static const String mobileDesktopHint = '移动端聚焦错题复习与轻量速测；完整四步引导工作台请在桌面端使用。';

  // Guided solver
  static const String guidedSetupTitle = '提出问题';
  static const String guidedStepsTitle = '四阶段启发引导';
  static const String guidedIntro = '输入知识点与题目，系统按四阶段循序渐进给出提示，先思考再揭示下一步。';
  static const String fieldTopic = '知识点 / 课程主题';
  static const String fieldTopicHint = '例如：光合作用光反应 / 线性代数特征值';
  static const String fieldQuestion = '待解决的问题或题干';
  static const String fieldQuestionHint = '粘贴题目或描述卡住的地方…';
  static const String startGuided = '生成四步引导';
  static const String revealNextStep = '揭示下一步提示';
  static const String allStepsRevealed = '全部四步已展开';
  static const String resetSession = '新题目';
  static const String askAiFollowUp = '发给 AI 追问';
  static const String validationGuidedRequired = '请先填写知识点和题目内容';
  static const String lockedStepPlaceholder = '完成当前思考后，点击「揭示下一步提示」解锁此阶段。';

  static const String stage1Title = '1. 拆解已知与目标';
  static const String stage2Title = '2. 定位核心概念与公式';
  static const String stage3Title = '3. 分步推导与验证';
  static const String stage4Title = '4. 自检复盘与常见误区';

  static String stageProgress(int revealed, int total) => '已解锁 $revealed / $total 步';

  static String stage1Prompt(String topic) => '先不急着计算：列出题干中与「$topic」相关的所有已知条件、约束边界以及最终求解目标。';
  static String stage1Hint(String question) => '圈出题干关键词：「$question」，区分哪些是直接给定值，哪些是隐含前提。';

  static String stage2Prompt(String topic) => '回想「$topic」的核心定义、守恒关系或判定定理，哪一条正好连接已知量与目标量？';
  static String stage2Hint(String topic) => '尝试用一句话复述「$topic」的成立条件，确认本题是否满足适用前提。';

  static String stage3Prompt() => '将上一步选定的原理写成清晰步骤，每一步只做一个等价变换或推理，并核对单位与符号。';
  static String stage3Hint() => '如果某一步卡住，先用最简单的特例或极限情形试算，验证方向是否正确。';

  static String stage4Prompt(String topic) => '将结果代回原题检验合理性，并总结一道同类「$topic」题最容易踩的坑。';
  static String stage4Hint(String topic) => '记录本次易错点：边界条件、符号正负或「$topic」概念混淆，便于后续复习。';

  static String guidedAiPrompt(String topic, String question, int revealedCount) =>
      '我正在使用四步引导法学习「$topic」，当前已展开前 $revealedCount 步。题目是：$question。'
      '请继续以苏格拉底启发式方式提问，不要一次性直接给最终答案，先根据我的思路给出下一步微提示。';

  // Quiz
  static const String quizSourceFromReading = '从已导入讲义出题';
  static const String quizSelectHandout = '选择讲义';
  static const String quizGenerateButton = '生成练习题';
  static const String quizDefaultSampleButton = '开始内置示例自测';
  static const String quizEmptyTitle = '还没有练习题';
  static const String quizEmptyBody = '可以从伴读讲义一键生成自测题，或先体验一组内置示例题检验掌握度。';
  static const String quizSubmit = '提交答案';
  static const String quizNext = '下一题';
  static const String quizRestart = '重新练习';
  static const String quizCorrect = '回答正确';
  static const String quizIncorrect = '回答有误，已记入错题本';
  static const String quizExplanationLabel = '解析：';
  static const String quizCompletedTitle = '本轮自测已完成';
  static const String quizNoReadingDocs = '暂无已导入讲义，可先点击下方示例自测。';
  static const String defaultTopic = '综合学习';

  static String quizQuestionProgress(int current, int total) => '第 $current / $total 题';
  static String quizScoreSummary(int correct, int total) => '答对 $correct / $total 题';
  static String quizMasteryChange(double mastery, double delta) {
    final int pct = (mastery * 100).round();
    final int deltaPct = (delta * 100).round();
    final String sign = deltaPct >= 0 ? '+' : '';
    return '当前掌握度 $pct%（$sign$deltaPct%）';
  }

  static String generatedTermPrompt(String heading, String term) =>
      '在「$heading」中，关于核心概念「$term」的表述哪一项最准确？';
  static String generatedSectionPrompt(String heading) =>
      '以下哪一项最准确概括了「$heading」的核心内容？';
  static String generatedFallbackOptionA(String topic) => '与「$topic」无关的孤立背景信息，不参与主要推导';
  static String generatedFallbackOptionB(String topic) => '仅在完全忽略「$topic」前提条件时才成立的经验猜测';
  static String generatedFallbackOptionC(String topic) => '与「$topic」定义方向相反的常见混淆说法';
  static String generatedExplanation(String heading, String excerpt) =>
      '依据章节「$heading」：$excerpt';

  // Built-in quick sample quiz (zero network dependency)
  static const String sampleTopic = '高效学习法';
  static const String sampleQ1Prompt = '使用间隔重复（Spaced Repetition）复习错题时，最合理的安排是？';
  static const List<String> sampleQ1Options = <String>[
    '优先复习掌握度低且距离上次复习最久的题目',
    '只重复刷已经完全熟练的简单题目',
    '考前一天一次性连续背诵 10 遍不再回顾',
    '做错后直接背诵选项字母而不看原因',
  ];
  static const String sampleQ1Explanation = '优先安排低掌握度与最久未复习的条目，能在遗忘临界点前最有效巩固记忆。';

  static const String sampleQ2Prompt = '苏格拉底分步引导解题的核心价值在于？';
  static const List<String> sampleQ2Options = <String>[
    '直接跳过审题立刻索取最终答案',
    '逐阶段拆解已知、原理、推导与自检，暴露真正的薄弱环节',
    '把所有公式抄写一遍但不验证适用条件',
    '只看结论不核对边界条件',
  ];
  static const String sampleQ2Explanation = '分步揭示提示能促使学习者主动回忆与检验每一步前提，避免「看懂答案却不会做题」。';

  // Mistake book & Mastery
  static const String masterySectionTitle = '知识点掌握度';
  static const String reviewQueueTitle = '间隔复习队列';
  static const String mistakeBookTitle = '错题本';
  static const String markMastered = '已掌握';
  static const String markReviewAgain = '仍需复习';
  static const String emptyMasteryTitle = '暂无掌握度记录';
  static const String emptyMastery = '完成一次自测后，这里会展示各知识点掌握度与薄弱主题。';
  static const String emptyMistakesTitle = '暂无待复习错题';
  static const String emptyMistakes = '当前没有待复习错题，保持得很好。';
  static const String reviewKindMistake = '错题';
  static const String reviewKindWeakTopic = '薄弱点';

  static String masteryTopicsSummary(int count) => '已追踪 $count 个知识点';
  static String pendingMistakesSummary(int count) => '待复习 $count 题';
  static String averageMasteryLabel(int pct) => '平均掌握度 $pct%';

  static String masteryStats(int pct, int correct, int attempts) =>
      '掌握度 $pct% · 正确 $correct/$attempts';
  static String mistakeChosenVsCorrect(String chosen, String correct) =>
      '当时选择：$chosen · 正确答案：$correct';
  static String mistakeConfidenceLabel(int pct, int wrongCount) =>
      '熟练度 $pct% · 错 $wrongCount 次';
  static String mistakeAskAiPrompt(String topic, String prompt, String chosen, String correct) =>
      '我在「$topic」这道题上做错了：$prompt。我选了「$chosen」，正确答案是「$correct」。'
      '请帮我分析错误根源，并出一道同类型巩固小题。';

  // L3 profile summaries
  static const String profileNoMastery = '暂无掌握度记录';
  static const String profileNoWeakTopics = '暂无明显薄弱知识点';
  static String profileMasteryEntry(String topic, int pct, int attempts) =>
      '$topic:$pct%($attempts次)';
  static String weakTopicReviewDetail(int pct, int attempts) =>
      '当前掌握度 $pct%（已练习 $attempts 次），建议补充一次自测巩固。';
}
