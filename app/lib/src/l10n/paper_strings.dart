// Paper workbench & citation engine user-facing strings (zh-CN).
// All Chinese string literals for lib/src/capabilities/paper/** MUST live here
// to satisfy test/t7_i18n_strings_test.dart.

class PaperS {
  const PaperS._();

  // Citation formatting constants
  static const String gbEtAlZh = '等';
  static const String gbEtAlEn = 'et al';
  static const String referencesHeadingZh = '参考文献';
  static const String referencesHeadingEn = 'References';
  static const String untitledPaper = '无题文献';
  static const String unknownAuthorZh = '佚名';
  static const String unknownAuthorEn = 'Anonymous';
  static const String noDateEn = 'n.d.';
  static const String citationStyleGbT7714 = 'GB/T 7714-2015';
  static const String citationStyleApa7 = 'APA 7th';

  // Top bar & tabs
  static const String workbenchTitle = '论文与写作';
  static const String tabSearch = '文献检索';
  static const String tabLibrary = '文献库与笔记';
  static const String tabWriting = '写作与引用';

  // Search tab
  static const String searchHint = '输入关键词、DOI 或 arXiv 编号（支持中英文）';
  static const String searchButton = '检索';
  static const String searching = '正在检索多源学术库…';
  static const String sourceOpenAlex = 'OpenAlex';
  static const String sourceCrossref = 'Crossref';
  static const String sourceArxiv = 'arXiv';
  static const String searchEmptyTitle = '开始多源文献检索';
  static const String searchEmptyPrompt = '输入主题或关键词，并发检索 OpenAlex、Crossref 与 arXiv';
  static const String searchNoResultsTitle = '未找到匹配文献';
  static const String searchNoResults = '未检索到匹配文献，可尝试更换关键词或勾选更多数据源';
  static const String saveToLibrary = '收入文献库';
  static const String savedInLibrary = '已入库';
  static const String authorsUnknown = '作者未知';
  static const String noAbstract = '暂无摘要';
  static const String savedPaperToast = '已收入本地文献库';

  static String sourcePartialError(String detail) => '部分数据源暂不可用：$detail';

  static String searchHitCount(int count) => '共检索到 $count 篇去重文献';

  // Library & Notes tab
  static const String libraryFilterHint = '筛选本地文献（标题 / 作者 / 标签）';
  static const String libraryEmptyTitle = '文献库尚为空';
  static const String libraryEmpty = '文献库为空，请先在「文献检索」中收入文献';
  static const String libraryNoMatchTitle = '无匹配文献';
  static const String libraryNoMatch = '没有匹配的本地文献';
  static const String selectPaperTitle = '选择一篇文献';
  static const String selectPaperHint = '在左侧选择一篇文献查看详情、引文与阅读笔记';
  static const String deletePaper = '移除文献';
  static const String paperDeletedToast = '已从文献库移除';
  static const String abstractTitle = '摘要';
  static const String citationPreviewTitle = '规范引文';
  static const String copyCitation = '复制引文';
  static const String copiedToast = '已复制到剪贴板';
  static const String notesTitle = '阅读笔记';
  static const String notesEmpty = '还没有笔记，在下方记录要点或页码摘录';
  static const String noteSectionHint = '章节（如：方法）';
  static const String notePageHint = '页码（如：p.12）';
  static const String noteContentHint = '记录要点、核心结论或可引用句段…';
  static const String addNote = '添加笔记';
  static const String deleteNote = '删除笔记';

  static String libraryPaperCount(int count) => '共 $count 篇文献';

  // Writing & Citations tab
  static const String newProject = '新建项目';
  static const String newProjectDialogTitle = '新建写作项目';
  static const String newProjectTitleHint = '输入论文、综述或实验报告题目';
  static const String create = '创建';
  static const String cancel = '取消';
  static const String deleteProject = '删除项目';
  static const String noProjectsTitle = '开始你的学术写作';
  static const String noProjects = '尚无写作项目，点击「新建项目」开始学术写作';
  static const String outlineLabel = '大纲（Markdown）';
  static const String outlineHint = '# 1. 引言\n- 研究背景与问题定义…';
  static const String draftLabel = '正文草稿（使用 [@citeKey] 插入核验引用）';
  static const String draftHint = '例如：已有研究表明多模态特征融合可提升识别精度 [@smith2024]。';
  static const String saveDraft = '保存草稿';
  static const String draftSaved = '草稿已保存';
  static const String boundCitationsTitle = '已绑定引用';
  static const String boundCitationsEmpty = '尚未绑定文献。所有正文引用 [@key] 必须绑定自本地文献库，杜绝虚假引用。';
  static const String bibliographyPreviewTitle = '参考文献实时预览';
  static const String bibliographyPreviewEmpty = '在正文插入 [@citeKey] 后将自动生成规范参考文献条目';
  static const String bindFromLibrary = '绑定文献';
  static const String selectPaperToBind = '从本地文献库绑定到当前项目';
  static const String allPapersBound = '本地文献库中的文献均已绑定到当前项目';
  static const String insertCiteKey = '插入';
  static const String unbindCitation = '解绑';
  static const String exportMarkdown = '导出 Markdown';
  static const String exportDocx = '导出 Word (.docx)';
  static const String exportBlockedUnverified =
      '存在未核验引用，已阻止导出。请先绑定对应文献或修正无效 [@key]。';
  static const String validatorCleanNoCitations = '暂无引用（0 处未核验）';

  static String validatorVerified(int count) => '引用核验通过（$count 处）';

  static String validatorUnverified(int count) => '存在 $count 处未核验引用';

  static String validatorUnboundDetail(String keys) => '未绑定引用键：$keys';

  static String validatorMissingPapersDetail(String ids) => '文献库缺失条目：$ids';

  static String exportSuccess(String path) => '已导出至：$path';

  static String exportFailed(String err) => '导出失败：$err';

  static String errorPrefix(String err) => '操作失败：$err';
}
