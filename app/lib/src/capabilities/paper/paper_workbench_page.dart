// PC-first Academic Paper Search, Local Literature & Notes, and Anti-Hallucination
// Writing Workbench UI (Wave 3 Track 3B).

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/paper_strings.dart';
import '../../theme/yunong_tokens.dart';
import '../../ui/workbench_chrome.dart';
import 'academic_search_client.dart';
import 'citation_engine.dart';
import 'docx_exporter.dart';
import 'paper_models.dart';
import 'paper_repository.dart';

enum _WorkbenchTab { search, library, writing }

final RegExp _unsafeFilenameChars = RegExp(r'[\\/:*?"<>|\s]+');

/// PC-first academic paper search, literature management, and verified writing workbench.
class PaperWorkbenchPage extends StatefulWidget {
  const PaperWorkbenchPage({
    super.key,
    required this.repository,
    required this.searchClient,
    this.statusLeading,
    this.statusTrailing,
    this.pickExportPath,
    this.defaultExportDir,
  });

  final PaperRepository repository;
  final AcademicSearchClient searchClient;
  final Widget? statusLeading;
  final Widget? statusTrailing;

  /// Optional host file-save dialog callback receiving `(defaultFilename, extension)`.
  /// When null, files are saved under `${defaultExportDir ?? Directory.current}/exports/`.
  final Future<String?> Function(String defaultFilename, String extension)?
      pickExportPath;

  /// Optional base directory used when [pickExportPath] is omitted.
  final Directory? defaultExportDir;

  static const double kTopBarHeight = 52;

  @override
  State<PaperWorkbenchPage> createState() => _PaperWorkbenchPageState();
}

class _PaperWorkbenchPageState extends State<PaperWorkbenchPage> {
  _WorkbenchTab _activeTab = _WorkbenchTab.search;

  // Search tab state
  final TextEditingController _searchController = TextEditingController();
  final Set<AcademicSource> _enabledSources = <AcademicSource>{
    AcademicSource.openAlex,
    AcademicSource.crossref,
    AcademicSource.arxiv,
  };
  bool _searching = false;
  bool _hasSearched = false;
  PaperSearchResult? _searchResult;

  // Library & Notes tab state
  final TextEditingController _libraryFilterController =
      TextEditingController();
  final TextEditingController _noteSectionController = TextEditingController();
  final TextEditingController _notePageController = TextEditingController();
  final TextEditingController _noteContentController = TextEditingController();
  List<PaperRecord> _libraryPapers = const <PaperRecord>[];
  String? _selectedPaperId;
  List<PaperNoteRecord> _selectedPaperNotes = const <PaperNoteRecord>[];

  // Writing & Citations tab state
  final TextEditingController _outlineController = TextEditingController();
  final TextEditingController _draftController = TextEditingController();
  List<WritingProjectRecord> _projects = const <WritingProjectRecord>[];
  String? _selectedProjectId;
  List<WritingCitationRecord> _projectCitations =
      const <WritingCitationRecord>[];
  bool _exporting = false;

  @override
  void initState() {
    super.initState();
    _draftController.addListener(_onDraftChanged);
    _reloadLibrary();
    _reloadProjects();
  }

  @override
  void dispose() {
    _draftController.removeListener(_onDraftChanged);
    _searchController.dispose();
    _libraryFilterController.dispose();
    _noteSectionController.dispose();
    _notePageController.dispose();
    _noteContentController.dispose();
    _outlineController.dispose();
    _draftController.dispose();
    super.dispose();
  }

  void _onDraftChanged() {
    if (mounted && _activeTab == _WorkbenchTab.writing) {
      setState(() {});
    }
  }

  void _showToast(String message, {bool isError = false}) {
    if (!mounted) {
      return;
    }
    final ThemeData theme = Theme.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? theme.colorScheme.error : null,
        duration: const Duration(seconds: 3),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Data loading helpers
  // ---------------------------------------------------------------------------

  void _reloadLibrary() {
    final String filter = _libraryFilterController.text.trim();
    final List<PaperRecord> papers = widget.repository.listPapers(
      query: filter.isEmpty ? null : filter,
    );
    String? nextSelected = _selectedPaperId;
    if (nextSelected == null ||
        !papers.any((PaperRecord p) => p.id == nextSelected)) {
      nextSelected = papers.isNotEmpty ? papers.first.id : null;
    }
    final List<PaperNoteRecord> notes = nextSelected != null
        ? widget.repository.listNotes(nextSelected)
        : const <PaperNoteRecord>[];

    setState(() {
      _libraryPapers = papers;
      _selectedPaperId = nextSelected;
      _selectedPaperNotes = notes;
    });
  }

  void _selectPaper(String paperId) {
    final List<PaperNoteRecord> notes = widget.repository.listNotes(paperId);
    setState(() {
      _selectedPaperId = paperId;
      _selectedPaperNotes = notes;
    });
  }

  bool _isPaperSaved(PaperRecord hit) {
    if (widget.repository.getPaper(hit.id) != null) {
      return true;
    }
    if (hit.normalizedDoi.isNotEmpty &&
        widget.repository.findByDoi(hit.normalizedDoi) != null) {
      return true;
    }
    if (hit.normalizedArxivId.isNotEmpty &&
        widget.repository.findByArxivId(hit.normalizedArxivId) != null) {
      return true;
    }
    return false;
  }

  void _reloadProjects({String? selectProjectId}) {
    final List<WritingProjectRecord> projects =
        widget.repository.listProjects();
    String? nextId = selectProjectId ?? _selectedProjectId;
    if (nextId == null ||
        !projects.any((WritingProjectRecord p) => p.id == nextId)) {
      nextId = projects.isNotEmpty ? projects.first.id : null;
    }
    WritingProjectRecord? active;
    for (final WritingProjectRecord p in projects) {
      if (p.id == nextId) {
        active = p;
        break;
      }
    }
    final List<WritingCitationRecord> citations = active != null
        ? widget.repository.listProjectCitations(active.id)
        : const <WritingCitationRecord>[];

    final bool projectSwitched = nextId != _selectedProjectId ||
        (active != null &&
            _outlineController.text.isEmpty &&
            _draftController.text.isEmpty);

    setState(() {
      _projects = projects;
      _selectedProjectId = nextId;
      _projectCitations = citations;
    });

    if (active != null && projectSwitched) {
      _outlineController.text = active.outlineMd;
      _draftController.text = active.draftMd;
    } else if (active == null) {
      _outlineController.clear();
      _draftController.clear();
    }
  }

  WritingProjectRecord? get _activeProject {
    final String? id = _selectedProjectId;
    if (id == null) {
      return null;
    }
    for (final WritingProjectRecord p in _projects) {
      if (p.id == id) {
        return p;
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Search actions
  // ---------------------------------------------------------------------------

  Future<void> _runSearch() async {
    final String query = _searchController.text.trim();
    if (query.isEmpty || _enabledSources.isEmpty) {
      return;
    }
    setState(() {
      _searching = true;
      _hasSearched = true;
    });
    try {
      final PaperSearchResult result = await widget.searchClient.search(
        query,
        sources: Set<AcademicSource>.from(_enabledSources),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _searchResult = result;
        _searching = false;
      });
    } catch (err) {
      if (!mounted) {
        return;
      }
      setState(() {
        _searching = false;
      });
      _showToast(PaperS.errorPrefix(err.toString()), isError: true);
    }
  }

  void _saveSearchHit(PaperRecord hit) {
    try {
      widget.repository.upsertPaper(hit);
      _reloadLibrary();
      _showToast(PaperS.savedPaperToast);
    } catch (err) {
      _showToast(PaperS.errorPrefix(err.toString()), isError: true);
    }
  }

  // ---------------------------------------------------------------------------
  // Library & Notes actions
  // ---------------------------------------------------------------------------

  void _deleteSelectedPaper(PaperRecord paper) {
    widget.repository.deletePaper(paper.id);
    _reloadLibrary();
    _reloadProjects();
    _showToast(PaperS.paperDeletedToast);
  }

  Future<void> _copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    _showToast(PaperS.copiedToast);
  }

  void _addNote(String paperId) {
    final String content = _noteContentController.text.trim();
    if (content.isEmpty) {
      return;
    }
    try {
      widget.repository.addNote(
        paperId,
        section: _noteSectionController.text.trim(),
        pageRef: _notePageController.text.trim(),
        content: content,
      );
      _noteSectionController.clear();
      _notePageController.clear();
      _noteContentController.clear();
      _selectPaper(paperId);
    } catch (err) {
      _showToast(PaperS.errorPrefix(err.toString()), isError: true);
    }
  }

  void _deleteNote(String paperId, int noteId) {
    widget.repository.deleteNote(noteId);
    _selectPaper(paperId);
  }

  // ---------------------------------------------------------------------------
  // Writing & Citations actions
  // ---------------------------------------------------------------------------

  Future<void> _openCreateProjectDialog() async {
    final String? title = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => const _NewProjectDialog(),
    );
    if (title == null || title.isEmpty || !mounted) {
      return;
    }
    final WritingProjectRecord created = widget.repository.createProject(
      title: title,
    );
    _outlineController.text = created.outlineMd;
    _draftController.text = created.draftMd;
    _reloadProjects(selectProjectId: created.id);
  }

  void _switchProject(String projectId) {
    final WritingProjectRecord? target = widget.repository.getProject(projectId);
    if (target == null) {
      return;
    }
    _outlineController.text = target.outlineMd;
    _draftController.text = target.draftMd;
    _reloadProjects(selectProjectId: target.id);
  }

  void _updateCitationStyle(CitationStyle style) {
    final WritingProjectRecord? active = _activeProject;
    if (active == null) {
      return;
    }
    final WritingProjectRecord updated = widget.repository.updateProject(
      active.copyWith(
        citationStyle: style,
        outlineMd: _outlineController.text,
        draftMd: _draftController.text,
      ),
    );
    _reloadProjects(selectProjectId: updated.id);
  }

  void _saveActiveDraft({bool showFeedback = true}) {
    final WritingProjectRecord? active = _activeProject;
    if (active == null) {
      return;
    }
    final WritingProjectRecord updated = widget.repository.updateProject(
      active.copyWith(
        outlineMd: _outlineController.text,
        draftMd: _draftController.text,
      ),
    );
    _reloadProjects(selectProjectId: updated.id);
    if (showFeedback) {
      _showToast(PaperS.draftSaved);
    }
  }

  void _deleteActiveProject() {
    final WritingProjectRecord? active = _activeProject;
    if (active == null) {
      return;
    }
    widget.repository.deleteProject(active.id);
    _reloadProjects();
  }

  Future<void> _openBindPaperDialog() async {
    final WritingProjectRecord? active = _activeProject;
    if (active == null) {
      return;
    }
    final Set<String> boundPaperIds =
        _projectCitations.map((WritingCitationRecord c) => c.paperId).toSet();
    final List<PaperRecord> available = widget.repository
        .listPapers()
        .where((PaperRecord p) => !boundPaperIds.contains(p.id))
        .toList(growable: false);

    final PaperRecord? picked = await showDialog<PaperRecord>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text(PaperS.selectPaperToBind),
          content: SizedBox(
            width: 460,
            height: 320,
            child: available.isEmpty
                ? const Center(child: Text(PaperS.allPapersBound))
                : ListView.separated(
                    itemCount: available.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (BuildContext ctx, int index) {
                      final PaperRecord p = available[index];
                      return ListTile(
                        title: Text(
                          p.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${p.authors.isNotEmpty ? p.authors.join(', ') : PaperS.authorsUnknown}'
                          '${p.year != null ? ' · ${p.year}' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () => Navigator.of(dialogContext).pop(p),
                      );
                    },
                  ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text(PaperS.cancel),
            ),
          ],
        );
      },
    );

    if (picked == null || !mounted) {
      return;
    }
    try {
      widget.repository.bindCitation(
        projectId: active.id,
        paperId: picked.id,
      );
      _reloadProjects(selectProjectId: active.id);
    } catch (err) {
      _showToast(PaperS.errorPrefix(err.toString()), isError: true);
    }
  }

  void _insertCiteKeyAtCursor(String citeKey) {
    final String token = '[@$citeKey]';
    final TextEditingValue value = _draftController.value;
    final TextSelection selection = value.selection;
    final String text = value.text;
    final int start =
        selection.isValid && selection.start >= 0 ? selection.start : text.length;
    final int end =
        selection.isValid && selection.end >= 0 ? selection.end : text.length;
    final String updated = text.replaceRange(start, end, token);
    _draftController.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + token.length),
    );
  }

  void _unbindCitation(String paperId) {
    final WritingProjectRecord? active = _activeProject;
    if (active == null) {
      return;
    }
    widget.repository.unbindCitation(active.id, paperId);
    _reloadProjects(selectProjectId: active.id);
  }

  CitationValidationReport _computeValidation(
    WritingProjectRecord project,
    Map<String, PaperRecord> papersById,
  ) {
    return CitationValidator.validate(
      draftMd: _draftController.text,
      papersById: papersById,
      citations: _projectCitations,
      style: project.citationStyle,
    );
  }

  Future<void> _exportProject({required bool asDocx}) async {
    final WritingProjectRecord? active = _activeProject;
    if (active == null || _exporting) {
      return;
    }

    _saveActiveDraft(showFeedback: false);
    final WritingProjectRecord snapshot = active.copyWith(
      outlineMd: _outlineController.text,
      draftMd: _draftController.text,
    );
    final Map<String, PaperRecord> papersById = widget.repository.getPapersMap(
      _projectCitations.map((WritingCitationRecord c) => c.paperId),
    );
    final CitationValidationReport report = _computeValidation(
      snapshot,
      papersById,
    );
    if (!report.valid) {
      _showToast(PaperS.exportBlockedUnverified, isError: true);
      return;
    }

    final String extension = asDocx ? 'docx' : 'md';
    final String safeStem = snapshot.title
        .trim()
        .replaceAll(_unsafeFilenameChars, '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    final String defaultFilename =
        '${safeStem.isEmpty ? 'paper_draft' : safeStem}.$extension';

    setState(() {
      _exporting = true;
    });
    try {
      String? targetPath;
      if (widget.pickExportPath != null) {
        targetPath = await widget.pickExportPath!(defaultFilename, extension);
        if (targetPath == null || targetPath.trim().isEmpty) {
          if (mounted) {
            setState(() {
              _exporting = false;
            });
          }
          return;
        }
      } else {
        final Directory baseDir = widget.defaultExportDir ?? Directory.current;
        targetPath =
            '${baseDir.path}${Platform.pathSeparator}exports${Platform.pathSeparator}$defaultFilename';
      }

      final File targetFile = File(targetPath);
      if (asDocx) {
        await DocxExporter.exportDocxFile(
          targetFile,
          project: snapshot,
          papersById: papersById,
          citations: _projectCitations,
          strictCitations: true,
        );
      } else {
        await DocxExporter.exportMarkdownFile(
          targetFile,
          project: snapshot,
          papersById: papersById,
          citations: _projectCitations,
          strictCitations: true,
        );
      }
      if (!mounted) {
        return;
      }
      _showToast(PaperS.exportSuccess(targetFile.path));
    } catch (err) {
      if (!mounted) {
        return;
      }
      _showToast(PaperS.exportFailed(err.toString()), isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _exporting = false;
        });
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  void _selectTab(_WorkbenchTab tab) {
    if (_activeTab == tab) {
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    setState(() {
      _activeTab = tab;
    });
    if (tab == _WorkbenchTab.library) {
      _reloadLibrary();
    } else if (tab == _WorkbenchTab.writing) {
      _reloadProjects();
    }
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;

    return ColoredBox(
      color: tokens.canvas,
      child: Column(
        children: <Widget>[
          WorkbenchHeader(
            title: PaperS.workbenchTitle,
            leading: widget.statusLeading,
            trailing: widget.statusTrailing,
            height: PaperWorkbenchPage.kTopBarHeight,
            center: WorkbenchSegmentedTabs<_WorkbenchTab>(
              selected: _activeTab,
              onSelected: _selectTab,
              items: const <SegmentedTabItem<_WorkbenchTab>>[
                SegmentedTabItem<_WorkbenchTab>(
                  value: _WorkbenchTab.search,
                  label: PaperS.tabSearch,
                  icon: Icons.search,
                  itemKey: Key('paper-tab-search'),
                ),
                SegmentedTabItem<_WorkbenchTab>(
                  value: _WorkbenchTab.library,
                  label: PaperS.tabLibrary,
                  icon: Icons.library_books_outlined,
                  itemKey: Key('paper-tab-library'),
                ),
                SegmentedTabItem<_WorkbenchTab>(
                  value: _WorkbenchTab.writing,
                  label: PaperS.tabWriting,
                  icon: Icons.edit_note,
                  itemKey: Key('paper-tab-writing'),
                ),
              ],
            ),
          ),
          Expanded(
            child: switch (_activeTab) {
              _WorkbenchTab.search => _buildSearchTab(tokens),
              _WorkbenchTab.library => _buildLibraryTab(tokens),
              _WorkbenchTab.writing => _buildWritingTab(tokens),
            },
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 1: Search
  // ---------------------------------------------------------------------------

  Widget _buildSearchTab(YunongTokens tokens) {
    final PaperSearchResult? result = _searchResult;
    final List<PaperRecord> hits = result?.hits ?? const <PaperRecord>[];
    final Map<AcademicSource, String> sourceErrors =
        result?.sourceErrors ?? const <AcademicSource, String>{};

    return CenteredContentColumn(
      maxWidth: 920,
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('paper-search-input'),
                  controller: _searchController,
                  style: TextStyle(
                    color: tokens.ink,
                    fontSize: tokens.bodySize,
                  ),
                  decoration: _inputDecoration(
                    tokens,
                    hintText: PaperS.searchHint,
                    radius: tokens.radiusM,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 13,
                    ),
                    prefixIcon: Icon(
                      Icons.search,
                      size: 19,
                      color: tokens.inkSoft,
                    ),
                  ),
                  onSubmitted: (_) => _runSearch(),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                key: const Key('paper-search-submit'),
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.ctaBg,
                  foregroundColor: tokens.ctaFg,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 15,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusM),
                  ),
                ),
                onPressed: _searching ? null : _runSearch,
                child: const Text(PaperS.searchButton),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    _sourceChip(
                      tokens,
                      AcademicSource.openAlex,
                      PaperS.sourceOpenAlex,
                    ),
                    _sourceChip(
                      tokens,
                      AcademicSource.crossref,
                      PaperS.sourceCrossref,
                    ),
                    _sourceChip(
                      tokens,
                      AcademicSource.arxiv,
                      PaperS.sourceArxiv,
                    ),
                  ],
                ),
              ),
              if (_hasSearched && !_searching && result != null) ...<Widget>[
                const SizedBox(width: 12),
                Text(
                  PaperS.searchHitCount(hits.length),
                  style: TextStyle(
                    color: tokens.inkSoft,
                    fontSize: tokens.metaSize + 1,
                  ),
                ),
              ],
            ],
          ),
          if (sourceErrors.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            _buildWarnBanner(
              tokens,
              PaperS.sourcePartialError(
                sourceErrors.entries
                    .map((MapEntry<AcademicSource, String> e) => e.key.wireValue)
                    .join(', '),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Expanded(
            child: _searching
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        CircularProgressIndicator(
                          strokeWidth: 2,
                          color: tokens.accent,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          PaperS.searching,
                          style: TextStyle(
                            color: tokens.inkSoft,
                            fontSize: tokens.bodySize,
                          ),
                        ),
                      ],
                    ),
                  )
                : !_hasSearched
                    ? const EmptyStateView(
                        icon: Icons.manage_search_rounded,
                        title: PaperS.searchEmptyTitle,
                        subtitle: PaperS.searchEmptyPrompt,
                      )
                    : hits.isEmpty
                        ? const EmptyStateView(
                            icon: Icons.search_off_rounded,
                            title: PaperS.searchNoResultsTitle,
                            subtitle: PaperS.searchNoResults,
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.only(bottom: 16),
                            itemCount: hits.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 12),
                            itemBuilder: (BuildContext ctx, int index) {
                              return RepaintBoundary(
                                child: _buildSearchHitCard(tokens, hits[index]),
                              );
                            },
                          ),
          ),
        ],
      ),
    );
  }

  Widget _sourceChip(
    YunongTokens tokens,
    AcademicSource source,
    String label,
  ) {
    final bool selected = _enabledSources.contains(source);
    return InkWell(
      key: Key('paper-source-${source.wireValue}'),
      borderRadius: BorderRadius.circular(999),
      onTap: () {
        setState(() {
          if (!selected) {
            _enabledSources.add(source);
          } else if (_enabledSources.length > 1) {
            _enabledSources.remove(source);
          }
        });
      },
      child: AnimatedContainer(
        duration: tokens.fast,
        curve: tokens.ease,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? tokens.accentWash : tokens.surface,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? tokens.accent.withValues(alpha: 0.4) : tokens.hairline,
            width: tokens.borderWidth,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (selected) ...<Widget>[
              Icon(Icons.check, size: 13, color: tokens.accent),
              const SizedBox(width: 5),
            ],
            Text(
              label,
              style: TextStyle(
                color: selected ? tokens.accent : tokens.inkSoft,
                fontSize: tokens.metaSize + 1,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchHitCard(YunongTokens tokens, PaperRecord hit) {
    final bool saved = _isPaperSaved(hit);
    final String authorsText =
        hit.authors.isNotEmpty ? hit.authors.join(', ') : PaperS.authorsUnknown;
    final List<String> metaParts = <String>[
      authorsText,
      if (hit.year != null) '${hit.year}',
      if (hit.venue.isNotEmpty) hit.venue,
      if (hit.normalizedDoi.isNotEmpty) 'DOI: ${hit.normalizedDoi}',
      if (hit.normalizedArxivId.isNotEmpty) 'arXiv:${hit.normalizedArxivId}',
    ];

    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.surface,
        borderRadius: BorderRadius.circular(tokens.radiusM),
        border: Border.all(color: tokens.hairline, width: tokens.borderWidth),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Text(
                    hit.title,
                    style: TextStyle(
                      color: tokens.ink,
                      fontSize: tokens.bodySize + 1.5,
                      fontWeight: tokens.titleWeight,
                      height: 1.38,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                StatusPill(
                  label: hit.sourceLabel,
                  tone: StatusTone.neutral,
                  showDot: false,
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              metaParts.join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tokens.inkSoft,
                fontSize: tokens.metaSize + 1,
                height: 1.4,
              ),
            ),
            if (hit.abstractText.isNotEmpty) ...<Widget>[
              const SizedBox(height: 10),
              Text(
                hit.abstractText,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: tokens.bodyText,
                  fontSize: tokens.bodySize - 0.5,
                  height: 1.55,
                ),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                if (saved)
                  const StatusPill(
                    label: PaperS.savedInLibrary,
                    tone: StatusTone.accent,
                  )
                else
                  OutlinedButton.icon(
                    key: Key('paper-save-${hit.id}'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: tokens.ink,
                      side: BorderSide(
                        color: tokens.controlBorder,
                        width: tokens.borderWidth,
                      ),
                      visualDensity: VisualDensity.compact,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(tokens.radiusS),
                      ),
                    ),
                    onPressed: () => _saveSearchHit(hit),
                    icon: const Icon(Icons.bookmark_add_outlined, size: 15),
                    label: const Text(PaperS.saveToLibrary),
                  ),
                const SizedBox(width: 8),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    foregroundColor: tokens.inkSoft,
                    visualDensity: VisualDensity.compact,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(tokens.radiusS),
                    ),
                  ),
                  onPressed: () => _copyText(
                    CitationFormatter.formatGbT7714(hit, index: 1),
                  ),
                  icon: const Icon(Icons.copy_outlined, size: 15),
                  label: const Text(PaperS.copyCitation),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 2: Library & Notes
  // ---------------------------------------------------------------------------

  Widget _buildLibraryTab(YunongTokens tokens) {
    PaperRecord? selectedPaper;
    for (final PaperRecord p in _libraryPapers) {
      if (p.id == _selectedPaperId) {
        selectedPaper = p;
        break;
      }
    }

    return LayoutBuilder(
      builder: (BuildContext ctx, BoxConstraints constraints) {
        final bool wide = constraints.maxWidth >= 720;
        final Widget listPane = _buildLibraryListPane(tokens);
        final Widget detailPane = _buildLibraryDetailPane(tokens, selectedPaper);

        if (wide) {
          return Row(
            children: <Widget>[
              SizedBox(
                width: 320,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: tokens.surface,
                    border: Border(
                      right: BorderSide(
                        color: tokens.hairline,
                        width: tokens.borderWidth,
                      ),
                    ),
                  ),
                  child: listPane,
                ),
              ),
              Expanded(child: detailPane),
            ],
          );
        }
        return Column(
          children: <Widget>[
            SizedBox(
              height: 240,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: tokens.surface,
                  border: Border(
                    bottom: BorderSide(
                      color: tokens.hairline,
                      width: tokens.borderWidth,
                    ),
                  ),
                ),
                child: listPane,
              ),
            ),
            Expanded(child: detailPane),
          ],
        );
      },
    );
  }

  Widget _buildLibraryListPane(YunongTokens tokens) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          TextField(
            key: const Key('paper-library-filter'),
            controller: _libraryFilterController,
            style: TextStyle(color: tokens.ink, fontSize: tokens.bodySize - 0.5),
            decoration: _inputDecoration(
              tokens,
              hintText: PaperS.libraryFilterHint,
              fillColor: tokens.canvas,
              prefixIcon: Icon(
                Icons.search,
                size: 17,
                color: tokens.inkSoft,
              ),
            ),
            onChanged: (_) => _reloadLibrary(),
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              PaperS.libraryPaperCount(_libraryPapers.length),
              style: TextStyle(
                color: tokens.inkFaint,
                fontSize: tokens.metaSize,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _libraryPapers.isEmpty
                ? EmptyStateView(
                    icon: Icons.library_books_outlined,
                    title: _libraryFilterController.text.trim().isEmpty
                        ? PaperS.libraryEmptyTitle
                        : PaperS.libraryNoMatchTitle,
                    subtitle: _libraryFilterController.text.trim().isEmpty
                        ? PaperS.libraryEmpty
                        : PaperS.libraryNoMatch,
                  )
                : ListView.separated(
                    itemCount: _libraryPapers.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 4),
                    itemBuilder: (BuildContext ctx, int index) {
                      final PaperRecord paper = _libraryPapers[index];
                      final bool selected = paper.id == _selectedPaperId;
                      final String meta =
                          '${paper.authors.isNotEmpty ? paper.authors.first : PaperS.authorsUnknown}'
                          '${paper.year != null ? ' · ${paper.year}' : ''}'
                          '${paper.venue.isNotEmpty ? ' · ${paper.venue}' : ''}';
                      return RepaintBoundary(
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            key: Key('paper-lib-item-${paper.id}'),
                            borderRadius: BorderRadius.circular(tokens.radiusS),
                            onTap: () => _selectPaper(paper.id),
                            child: AnimatedContainer(
                              duration: tokens.fast,
                              curve: tokens.ease,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: selected
                                    ? tokens.accentWash
                                    : Colors.transparent,
                                borderRadius:
                                    BorderRadius.circular(tokens.radiusS),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    paper.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: selected
                                          ? tokens.accent
                                          : tokens.ink,
                                      fontSize: tokens.bodySize - 0.5,
                                      fontWeight: selected
                                          ? tokens.strongWeight
                                          : FontWeight.w500,
                                      height: 1.35,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    meta,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: tokens.inkSoft,
                                      fontSize: tokens.metaSize,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildLibraryDetailPane(YunongTokens tokens, PaperRecord? paper) {
    if (paper == null) {
      return const EmptyStateView(
        icon: Icons.menu_book_outlined,
        title: PaperS.selectPaperTitle,
        subtitle: PaperS.selectPaperHint,
      );
    }

    final String gbCitation = CitationFormatter.formatGbT7714(paper, index: 1);
    final String apaCitation = CitationFormatter.formatApa7(paper);
    final List<String> metaParts = <String>[
      if (paper.year != null) '${paper.year}',
      if (paper.venue.isNotEmpty) paper.venue,
      if (paper.normalizedDoi.isNotEmpty) 'DOI: ${paper.normalizedDoi}',
      if (paper.normalizedArxivId.isNotEmpty) 'arXiv:${paper.normalizedArxivId}',
    ];

    return SingleChildScrollView(
      child: CenteredContentColumn(
        maxWidth: 740,
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Text(
                    paper.title,
                    style: TextStyle(
                      color: tokens.ink,
                      fontSize: tokens.titleSize + 1,
                      fontWeight: tokens.titleWeight,
                      fontFamily: tokens.displayFontFamily,
                      height: 1.32,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  key: const Key('paper-delete-selected'),
                  tooltip: PaperS.deletePaper,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _deleteSelectedPaper(paper),
                  icon: Icon(
                    Icons.delete_outline,
                    color: tokens.inkSoft,
                    size: 20,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              paper.authors.isNotEmpty
                  ? paper.authors.join(', ')
                  : PaperS.authorsUnknown,
              style: TextStyle(
                color: tokens.inkSoft,
                fontSize: tokens.bodySize - 0.5,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 10,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                StatusPill(
                  label: paper.sourceLabel,
                  tone: StatusTone.neutral,
                  showDot: false,
                ),
                if (metaParts.isNotEmpty)
                  Text(
                    metaParts.join(' · '),
                    style: TextStyle(
                      color: tokens.inkFaint,
                      fontSize: tokens.metaSize + 1,
                    ),
                  ),
              ],
            ),
            if (paper.abstractText.isNotEmpty) ...<Widget>[
              const SizedBox(height: 16),
              Text(
                PaperS.abstractTitle,
                style: TextStyle(
                  color: tokens.inkSoft,
                  fontSize: tokens.metaSize + 1,
                  fontWeight: tokens.strongWeight,
                ),
              ),
              const SizedBox(height: 6),
              SelectableText(
                paper.abstractText,
                style: TextStyle(
                  color: tokens.bodyText,
                  fontSize: tokens.bodySize - 0.5,
                  height: 1.55,
                ),
              ),
            ],
            const SizedBox(height: 16),
            Divider(height: 1, color: tokens.hairline),
            const SizedBox(height: 14),
            Text(
              PaperS.citationPreviewTitle,
              style: TextStyle(
                color: tokens.inkSoft,
                fontSize: tokens.metaSize + 1,
                fontWeight: tokens.strongWeight,
              ),
            ),
            const SizedBox(height: 8),
            DecoratedBox(
              decoration: BoxDecoration(
                color: tokens.surface,
                borderRadius: BorderRadius.circular(tokens.radiusM),
                border: Border.all(
                  color: tokens.hairline,
                  width: tokens.borderWidth,
                ),
              ),
              child: Column(
                children: <Widget>[
                  _buildCitationRow(
                    tokens: tokens,
                    label: PaperS.citationStyleGbT7714,
                    citationText: gbCitation,
                  ),
                  Divider(height: 1, color: tokens.hairline),
                  _buildCitationRow(
                    tokens: tokens,
                    label: PaperS.citationStyleApa7,
                    citationText: apaCitation,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            Text(
              PaperS.notesTitle,
              style: TextStyle(
                color: tokens.inkSoft,
                fontSize: tokens.metaSize + 1,
                fontWeight: tokens.strongWeight,
              ),
            ),
            const SizedBox(height: 8),
            if (_selectedPaperNotes.isEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  PaperS.notesEmpty,
                  style: TextStyle(
                    color: tokens.inkFaint,
                    fontSize: tokens.bodySize - 0.5,
                  ),
                ),
              )
            else
              Column(
                children: <Widget>[
                  for (int i = 0; i < _selectedPaperNotes.length; i++) ...<Widget>[
                    if (i > 0) Divider(height: 18, color: tokens.hairline),
                    RepaintBoundary(
                      child: _buildNoteRow(
                        tokens,
                        paper.id,
                        _selectedPaperNotes[i],
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                ],
              ),
            SurfaceSection(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        flex: 2,
                        child: TextField(
                          key: const Key('paper-note-section-input'),
                          controller: _noteSectionController,
                          style: TextStyle(
                            color: tokens.ink,
                            fontSize: tokens.bodySize - 1,
                          ),
                          decoration: _inputDecoration(
                            tokens,
                            hintText: PaperS.noteSectionHint,
                            fillColor: tokens.canvas,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          key: const Key('paper-note-page-input'),
                          controller: _notePageController,
                          style: TextStyle(
                            color: tokens.ink,
                            fontSize: tokens.bodySize - 1,
                          ),
                          decoration: _inputDecoration(
                            tokens,
                            hintText: PaperS.notePageHint,
                            fillColor: tokens.canvas,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const Key('paper-note-content-input'),
                    controller: _noteContentController,
                    minLines: 2,
                    maxLines: 4,
                    style: TextStyle(
                      color: tokens.ink,
                      fontSize: tokens.bodySize,
                    ),
                    decoration: _inputDecoration(
                      tokens,
                      hintText: PaperS.noteContentHint,
                      fillColor: tokens.canvas,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.icon(
                      key: const Key('paper-note-add-btn'),
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.ctaBg,
                        foregroundColor: tokens.ctaFg,
                        visualDensity: VisualDensity.compact,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(tokens.radiusS),
                        ),
                      ),
                      onPressed: () => _addNote(paper.id),
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text(PaperS.addNote),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNoteRow(
    YunongTokens tokens,
    String paperId,
    PaperNoteRecord note,
  ) {
    final List<String> locParts = <String>[
      if (note.section.isNotEmpty) note.section,
      if (note.pageRef.isNotEmpty) note.pageRef,
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (locParts.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      locParts.join(' · '),
                      style: TextStyle(
                        color: tokens.accent,
                        fontSize: tokens.metaSize,
                        fontWeight: tokens.strongWeight,
                      ),
                    ),
                  ),
                SelectableText(
                  note.content,
                  style: TextStyle(
                    color: tokens.bodyText,
                    fontSize: tokens.bodySize - 0.5,
                    height: 1.55,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: PaperS.deleteNote,
            iconSize: 17,
            visualDensity: VisualDensity.compact,
            onPressed: () => _deleteNote(paperId, note.id),
            icon: Icon(Icons.close, color: tokens.inkFaint),
          ),
        ],
      ),
    );
  }

  Widget _buildCitationRow({
    required YunongTokens tokens,
    required String label,
    required String citationText,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  label,
                  style: TextStyle(
                    color: tokens.inkFaint,
                    fontSize: tokens.metaSize,
                    fontWeight: tokens.strongWeight,
                  ),
                ),
                const SizedBox(height: 4),
                SelectableText(
                  citationText,
                  style: TextStyle(
                    color: tokens.bodyText,
                    fontSize: tokens.bodySize - 1,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: PaperS.copyCitation,
            iconSize: 18,
            visualDensity: VisualDensity.compact,
            onPressed: () => _copyText(citationText),
            icon: Icon(Icons.copy_outlined, color: tokens.inkSoft),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 3: Writing & Citations
  // ---------------------------------------------------------------------------

  Widget _buildWritingTab(YunongTokens tokens) {
    final WritingProjectRecord? active = _activeProject;
    final Map<String, PaperRecord> boundPapersMap = active != null
        ? widget.repository.getPapersMap(
            _projectCitations.map((WritingCitationRecord c) => c.paperId),
          )
        : const <String, PaperRecord>{};
    final CitationValidationReport? validation =
        active != null ? _computeValidation(active, boundPapersMap) : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        DecoratedBox(
          decoration: BoxDecoration(
            color: tokens.surface,
            border: Border(
              bottom: BorderSide(
                color: tokens.hairline,
                width: tokens.borderWidth,
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: _buildWritingToolbar(tokens, active),
          ),
        ),
        if (active == null)
          Expanded(
            child: EmptyStateView(
              icon: Icons.edit_note_rounded,
              title: PaperS.noProjectsTitle,
              subtitle: PaperS.noProjects,
              action: FilledButton.icon(
                key: const Key('paper-empty-new-project'),
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.ctaBg,
                  foregroundColor: tokens.ctaFg,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                  ),
                ),
                onPressed: _openCreateProjectDialog,
                icon: const Icon(Icons.add, size: 18),
                label: const Text(PaperS.newProject),
              ),
            ),
          )
        else
          Expanded(
            child: LayoutBuilder(
              builder: (BuildContext ctx, BoxConstraints constraints) {
                final bool wide = constraints.maxWidth >= 760;
                final Widget editors = _buildEditorsPane(tokens);
                final Widget citationsPanel = _buildCitationsPane(
                  tokens,
                  boundPapersMap,
                  validation!,
                );
                if (wide) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Expanded(child: editors),
                      SizedBox(
                        width: 340,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: tokens.surface,
                            border: Border(
                              left: BorderSide(
                                color: tokens.hairline,
                                width: tokens.borderWidth,
                              ),
                            ),
                          ),
                          child: citationsPanel,
                        ),
                      ),
                    ],
                  );
                }
                return Column(
                  children: <Widget>[
                    Expanded(flex: 3, child: editors),
                    Expanded(
                      flex: 2,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: tokens.surface,
                          border: Border(
                            top: BorderSide(
                              color: tokens.hairline,
                              width: tokens.borderWidth,
                            ),
                          ),
                        ),
                        child: citationsPanel,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _buildWritingToolbar(
    YunongTokens tokens,
    WritingProjectRecord? active,
  ) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        if (_projects.isNotEmpty && active != null)
          DropdownButtonHideUnderline(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: tokens.canvas,
                borderRadius: BorderRadius.circular(tokens.radiusS),
                border: Border.all(
                  color: tokens.controlBorder,
                  width: tokens.borderWidth,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                child: DropdownButton<String>(
                  key: const Key('paper-project-selector'),
                  value: active.id,
                  isDense: true,
                  dropdownColor: tokens.surface,
                  style: TextStyle(
                    color: tokens.ink,
                    fontSize: tokens.bodySize - 0.5,
                    fontWeight: FontWeight.w500,
                  ),
                  items: _projects
                      .map(
                        (WritingProjectRecord p) => DropdownMenuItem<String>(
                          value: p.id,
                          child: Text(p.title),
                        ),
                      )
                      .toList(growable: false),
                  onChanged: (String? id) {
                    if (id != null) {
                      _switchProject(id);
                    }
                  },
                ),
              ),
            ),
          ),
        OutlinedButton.icon(
          key: const Key('paper-new-project-btn'),
          style: OutlinedButton.styleFrom(
            foregroundColor: tokens.ink,
            side: BorderSide(
              color: tokens.controlBorder,
              width: tokens.borderWidth,
            ),
            visualDensity: VisualDensity.compact,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(tokens.radiusS),
            ),
          ),
          onPressed: _openCreateProjectDialog,
          icon: const Icon(Icons.add, size: 16),
          label: const Text(PaperS.newProject),
        ),
        if (active != null) ...<Widget>[
          WorkbenchSegmentedTabs<CitationStyle>(
            key: const Key('paper-style-switcher'),
            compact: true,
            selected: active.citationStyle,
            onSelected: _updateCitationStyle,
            items: const <SegmentedTabItem<CitationStyle>>[
              SegmentedTabItem<CitationStyle>(
                value: CitationStyle.gbT7714,
                label: PaperS.citationStyleGbT7714,
              ),
              SegmentedTabItem<CitationStyle>(
                value: CitationStyle.apa7,
                label: PaperS.citationStyleApa7,
              ),
            ],
          ),
          OutlinedButton.icon(
            key: const Key('paper-save-draft-btn'),
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.ink,
              side: BorderSide(
                color: tokens.controlBorder,
                width: tokens.borderWidth,
              ),
              visualDensity: VisualDensity.compact,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(tokens.radiusS),
              ),
            ),
            onPressed: _saveActiveDraft,
            icon: const Icon(Icons.save_outlined, size: 15),
            label: const Text(PaperS.saveDraft),
          ),
          OutlinedButton.icon(
            key: const Key('paper-export-md-btn'),
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.ink,
              side: BorderSide(
                color: tokens.controlBorder,
                width: tokens.borderWidth,
              ),
              visualDensity: VisualDensity.compact,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(tokens.radiusS),
              ),
            ),
            onPressed: _exporting ? null : () => _exportProject(asDocx: false),
            icon: const Icon(Icons.description_outlined, size: 15),
            label: const Text(PaperS.exportMarkdown),
          ),
          FilledButton.icon(
            key: const Key('paper-export-docx-btn'),
            style: FilledButton.styleFrom(
              backgroundColor: tokens.ctaBg,
              foregroundColor: tokens.ctaFg,
              visualDensity: VisualDensity.compact,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(tokens.radiusS),
              ),
            ),
            onPressed: _exporting ? null : () => _exportProject(asDocx: true),
            icon: const Icon(Icons.article_outlined, size: 15),
            label: const Text(PaperS.exportDocx),
          ),
          IconButton(
            key: const Key('paper-delete-project-btn'),
            tooltip: PaperS.deleteProject,
            iconSize: 18,
            visualDensity: VisualDensity.compact,
            onPressed: _deleteActiveProject,
            icon: Icon(Icons.delete_outline, color: tokens.inkSoft),
          ),
        ],
      ],
    );
  }

  Widget _buildValidatorPill(CitationValidationReport report) {
    if (report.valid) {
      final int verifiedCount = report.orderedReferences.length;
      final String label = verifiedCount > 0
          ? PaperS.validatorVerified(verifiedCount)
          : PaperS.validatorCleanNoCitations;
      return KeyedSubtree(
        key: const Key('paper-validator-chip'),
        child: StatusPill(
          label: label,
          tone: verifiedCount > 0 ? StatusTone.accent : StatusTone.neutral,
        ),
      );
    }
    final int badCount =
        report.unboundKeys.length + report.missingPaperIds.length;
    return KeyedSubtree(
      key: const Key('paper-validator-chip'),
      child: StatusPill(
        label: PaperS.validatorUnverified(badCount),
        tone: StatusTone.danger,
      ),
    );
  }

  Widget _buildEditorsPane(YunongTokens tokens) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            PaperS.outlineLabel,
            style: TextStyle(
              color: tokens.inkSoft,
              fontSize: tokens.metaSize + 1,
              fontWeight: tokens.strongWeight,
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            flex: 2,
            child: TextField(
              key: const Key('paper-outline-editor'),
              controller: _outlineController,
              expands: true,
              maxLines: null,
              textAlignVertical: TextAlignVertical.top,
              style: TextStyle(
                color: tokens.bodyText,
                fontSize: tokens.bodySize,
                height: 1.55,
              ),
              decoration: _inputDecoration(
                tokens,
                hintText: PaperS.outlineHint,
                radius: tokens.radiusM,
                borderColor: tokens.hairline,
                contentPadding: const EdgeInsets.all(14),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            PaperS.draftLabel,
            style: TextStyle(
              color: tokens.inkSoft,
              fontSize: tokens.metaSize + 1,
              fontWeight: tokens.strongWeight,
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            flex: 4,
            child: TextField(
              key: const Key('paper-draft-editor'),
              controller: _draftController,
              expands: true,
              maxLines: null,
              textAlignVertical: TextAlignVertical.top,
              style: TextStyle(
                color: tokens.bodyText,
                fontSize: tokens.bodySize,
                height: tokens.bodyHeight,
              ),
              decoration: _inputDecoration(
                tokens,
                hintText: PaperS.draftHint,
                radius: tokens.radiusM,
                borderColor: tokens.hairline,
                contentPadding: const EdgeInsets.all(16),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCitationsPane(
    YunongTokens tokens,
    Map<String, PaperRecord> boundPapersMap,
    CitationValidationReport validation,
  ) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(child: _buildValidatorPill(validation)),
            ],
          ),
          if (!validation.valid) ...<Widget>[
            const SizedBox(height: 10),
            DecoratedBox(
              decoration: BoxDecoration(
                color: scheme.error.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(tokens.radiusS),
                border: Border.all(
                  color: scheme.error.withValues(alpha: 0.35),
                  width: tokens.borderWidth,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (validation.unboundKeys.isNotEmpty)
                      Text(
                        PaperS.validatorUnboundDetail(
                          validation.unboundKeys.join(', '),
                        ),
                        style: TextStyle(
                          color: scheme.error,
                          fontSize: tokens.metaSize + 0.5,
                          height: 1.4,
                        ),
                      ),
                    if (validation.missingPaperIds.isNotEmpty)
                      Text(
                        PaperS.validatorMissingPapersDetail(
                          validation.missingPaperIds.join(', '),
                        ),
                        style: TextStyle(
                          color: scheme.error,
                          fontSize: tokens.metaSize + 0.5,
                          height: 1.4,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 14),
          Divider(height: 1, color: tokens.hairline),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  PaperS.boundCitationsTitle,
                  style: TextStyle(
                    color: tokens.ink,
                    fontSize: tokens.bodySize - 0.5,
                    fontWeight: tokens.strongWeight,
                  ),
                ),
              ),
              TextButton.icon(
                key: const Key('paper-bind-citation-btn'),
                style: TextButton.styleFrom(
                  foregroundColor: tokens.accent,
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: _openBindPaperDialog,
                icon: const Icon(Icons.add_link, size: 16),
                label: const Text(PaperS.bindFromLibrary),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Expanded(
            child: ListView(
              children: <Widget>[
                if (_projectCitations.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                      PaperS.boundCitationsEmpty,
                      style: TextStyle(
                        color: tokens.inkFaint,
                        fontSize: tokens.bodySize - 1,
                        height: 1.55,
                      ),
                    ),
                  )
                else
                  for (int i = 0; i < _projectCitations.length; i++) ...<Widget>[
                    if (i > 0) Divider(height: 14, color: tokens.hairline),
                    RepaintBoundary(
                      child: _buildBoundCitationRow(
                        tokens,
                        _projectCitations[i],
                        boundPapersMap[_projectCitations[i].paperId],
                      ),
                    ),
                  ],
                if (validation.orderedReferences.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 18),
                  Divider(height: 1, color: tokens.hairline),
                  const SizedBox(height: 14),
                  Text(
                    PaperS.bibliographyPreviewTitle,
                    style: TextStyle(
                      color: tokens.inkSoft,
                      fontSize: tokens.metaSize + 1,
                      fontWeight: tokens.strongWeight,
                    ),
                  ),
                  const SizedBox(height: 8),
                  for (final ResolvedCitation ref
                      in validation.orderedReferences) ...<Widget>[
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: SelectableText(
                        ref.formattedReference,
                        style: TextStyle(
                          color: tokens.bodyText,
                          fontSize: tokens.metaSize + 0.5,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBoundCitationRow(
    YunongTokens tokens,
    WritingCitationRecord binding,
    PaperRecord? paper,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '[@${binding.citeKey}]',
                  style: TextStyle(
                    color: tokens.accent,
                    fontSize: tokens.metaSize + 1,
                    fontWeight: tokens.strongWeight,
                  ),
                ),
              ),
              TextButton(
                key: Key('paper-insert-cite-${binding.citeKey}'),
                style: TextButton.styleFrom(
                  foregroundColor: tokens.ink,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: () => _insertCiteKeyAtCursor(binding.citeKey),
                child: const Text(PaperS.insertCiteKey),
              ),
              IconButton(
                tooltip: PaperS.unbindCitation,
                iconSize: 16,
                visualDensity: VisualDensity.compact,
                onPressed: () => _unbindCitation(binding.paperId),
                icon: Icon(Icons.link_off, color: tokens.inkFaint),
              ),
            ],
          ),
          Text(
            paper?.title ?? binding.paperId,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tokens.inkSoft,
              fontSize: tokens.metaSize + 0.5,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Shared tokenized UI primitives
  // ---------------------------------------------------------------------------

  InputDecoration _inputDecoration(
    YunongTokens tokens, {
    required String hintText,
    Widget? prefixIcon,
    double? radius,
    Color? fillColor,
    Color? borderColor,
    EdgeInsetsGeometry contentPadding =
        const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
  }) {
    final double r = radius ?? tokens.radiusS;
    final OutlineInputBorder border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(r),
      borderSide: BorderSide(
        color: borderColor ?? tokens.controlBorder,
        width: tokens.borderWidth,
      ),
    );
    return InputDecoration(
      hintText: hintText,
      hintStyle: TextStyle(
        color: tokens.inkFaint,
        fontSize: tokens.bodySize - 0.5,
      ),
      prefixIcon: prefixIcon,
      filled: true,
      fillColor: fillColor ?? tokens.surface,
      isDense: true,
      contentPadding: contentPadding,
      border: border,
      enabledBorder: border,
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(r),
        borderSide: BorderSide(
          color: tokens.focusRing,
          width: tokens.borderWidth,
        ),
      ),
    );
  }

  Widget _buildWarnBanner(YunongTokens tokens, String text) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.warnBg,
        borderRadius: BorderRadius.circular(tokens.radiusS),
        border: Border.all(color: tokens.warnLine, width: tokens.borderWidth),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Row(
          children: <Widget>[
            Icon(Icons.warning_amber_rounded, size: 16, color: tokens.warnFg),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: TextStyle(
                  color: tokens.warnFg,
                  fontSize: tokens.metaSize + 1,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NewProjectDialog extends StatefulWidget {
  const _NewProjectDialog();

  @override
  State<_NewProjectDialog> createState() => _NewProjectDialogState();
}

class _NewProjectDialogState extends State<_NewProjectDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final String trimmed = _controller.text.trim();
    if (trimmed.isNotEmpty) {
      Navigator.of(context).pop(trimmed);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text(PaperS.newProjectDialogTitle),
      content: TextField(
        key: const Key('paper-new-project-title'),
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(
          hintText: PaperS.newProjectTitleHint,
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text(PaperS.cancel),
        ),
        FilledButton(
          key: const Key('paper-create-project-confirm'),
          onPressed: _submit,
          child: const Text(PaperS.create),
        ),
      ],
    );
  }
}
