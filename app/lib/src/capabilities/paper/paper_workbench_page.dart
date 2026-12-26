// PC-first Academic Paper Search, Local Literature & Notes, and Anti-Hallucination
// Writing Workbench UI (Wave 3 Track 3B).

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/paper_strings.dart';
import '../../theme/yunong_tokens.dart';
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

  static const double kTopBarHeight = 44;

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

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;

    return ColoredBox(
      color: tokens.canvas,
      child: Column(
        children: <Widget>[
          _buildTopBar(tokens),
          Divider(height: tokens.borderWidth, color: tokens.hairline),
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

  Widget _buildTopBar(YunongTokens tokens) {
    return SizedBox(
      height: PaperWorkbenchPage.kTopBarHeight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: <Widget>[
            if (widget.statusLeading != null) ...<Widget>[
              widget.statusLeading!,
              const SizedBox(width: 6),
            ],
            Text(
              PaperS.workbenchTitle,
              style: TextStyle(
                color: tokens.ink,
                fontSize: tokens.bodySize + 1,
                fontWeight: tokens.titleWeight,
                fontFamily: tokens.displayFontFamily,
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: _buildTabSwitcher(tokens),
                ),
              ),
            ),
            if (widget.statusTrailing != null) ...<Widget>[
              const SizedBox(width: 6),
              widget.statusTrailing!,
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTabSwitcher(YunongTokens tokens) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.surface,
        borderRadius: BorderRadius.circular(tokens.radiusS),
        border: Border.all(color: tokens.hairline, width: tokens.borderWidth),
      ),
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _tabPill(
              tokens: tokens,
              key: const Key('paper-tab-search'),
              tab: _WorkbenchTab.search,
              label: PaperS.tabSearch,
              icon: Icons.search,
            ),
            _tabPill(
              tokens: tokens,
              key: const Key('paper-tab-library'),
              tab: _WorkbenchTab.library,
              label: PaperS.tabLibrary,
              icon: Icons.library_books_outlined,
            ),
            _tabPill(
              tokens: tokens,
              key: const Key('paper-tab-writing'),
              tab: _WorkbenchTab.writing,
              label: PaperS.tabWriting,
              icon: Icons.edit_note,
            ),
          ],
        ),
      ),
    );
  }

  Widget _tabPill({
    required YunongTokens tokens,
    required Key key,
    required _WorkbenchTab tab,
    required String label,
    required IconData icon,
  }) {
    final bool selected = _activeTab == tab;
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(tokens.radiusS),
      onTap: () {
        if (_activeTab == tab) {
          return;
        }
        setState(() {
          _activeTab = tab;
        });
        if (tab == _WorkbenchTab.library) {
          _reloadLibrary();
        } else if (tab == _WorkbenchTab.writing) {
          _reloadProjects();
        }
      },
      child: AnimatedContainer(
        duration: tokens.fast,
        curve: tokens.ease,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? tokens.ctaBg : Colors.transparent,
          borderRadius: BorderRadius.circular(tokens.radiusS),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              icon,
              size: 15,
              color: selected ? tokens.ctaFg : tokens.inkSoft,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                color: selected ? tokens.ctaFg : tokens.inkSoft,
                fontSize: tokens.metaSize + 1,
                fontWeight: selected ? tokens.strongWeight : FontWeight.w500,
              ),
            ),
          ],
        ),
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

    return Padding(
      padding: const EdgeInsets.all(16),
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
                    prefixIcon: Icon(
                      Icons.search,
                      size: 18,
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
                    horizontal: 18,
                    vertical: 14,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                  ),
                ),
                onPressed: _searching ? null : _runSearch,
                child: const Text(PaperS.searchButton),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              _sourceChip(tokens, AcademicSource.openAlex, PaperS.sourceOpenAlex),
              _sourceChip(tokens, AcademicSource.crossref, PaperS.sourceCrossref),
              _sourceChip(tokens, AcademicSource.arxiv, PaperS.sourceArxiv),
              if (_hasSearched && !_searching && result != null)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Text(
                    PaperS.searchHitCount(hits.length),
                    style: TextStyle(
                      color: tokens.inkSoft,
                      fontSize: tokens.metaSize + 1,
                    ),
                  ),
                ),
            ],
          ),
          if (sourceErrors.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            _buildWarnBanner(
              tokens,
              PaperS.sourcePartialError(
                sourceErrors.entries
                    .map((MapEntry<AcademicSource, String> e) => e.key.wireValue)
                    .join(', '),
              ),
            ),
          ],
          const SizedBox(height: 12),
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
                        const SizedBox(height: 10),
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
                    ? Center(
                        child: Text(
                          PaperS.searchEmptyPrompt,
                          style: TextStyle(
                            color: tokens.inkSoft,
                            fontSize: tokens.bodySize,
                          ),
                        ),
                      )
                    : hits.isEmpty
                        ? Center(
                            child: Text(
                              PaperS.searchNoResults,
                              style: TextStyle(
                                color: tokens.inkSoft,
                                fontSize: tokens.bodySize,
                              ),
                            ),
                          )
                        : ListView.separated(
                            itemCount: hits.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 10),
                            itemBuilder: (BuildContext ctx, int index) {
                              return _buildSearchHitCard(tokens, hits[index]);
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
    return FilterChip(
      key: Key('paper-source-${source.wireValue}'),
      label: Text(
        label,
        style: TextStyle(
          color: selected ? tokens.ink : tokens.inkSoft,
          fontSize: tokens.metaSize + 1,
        ),
      ),
      selected: selected,
      selectedColor: tokens.accentWash,
      backgroundColor: tokens.surface,
      checkmarkColor: tokens.accent,
      side: BorderSide(
        color: selected ? tokens.accent : tokens.hairline,
        width: tokens.borderWidth,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(tokens.radiusS),
      ),
      onSelected: (bool next) {
        setState(() {
          if (next) {
            _enabledSources.add(source);
          } else if (_enabledSources.length > 1) {
            _enabledSources.remove(source);
          }
        });
      },
    );
  }

  Widget _buildSearchHitCard(YunongTokens tokens, PaperRecord hit) {
    final bool saved = _isPaperSaved(hit);
    final List<String> metaParts = <String>[
      hit.sourceLabel,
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
        boxShadow: tokens.shadowPanel,
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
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
                      fontSize: tokens.bodySize + 1,
                      fontWeight: tokens.titleWeight,
                      height: 1.35,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                saved
                    ? _statusPill(
                        tokens: tokens,
                        label: PaperS.savedInLibrary,
                        icon: Icons.check_circle_outline,
                        bg: tokens.accentWash,
                        fg: tokens.ink,
                        border: tokens.controlBorder,
                      )
                    : OutlinedButton.icon(
                        key: Key('paper-save-${hit.id}'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: tokens.ink,
                          side: BorderSide(
                            color: tokens.controlBorder,
                            width: tokens.borderWidth,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(tokens.radiusS),
                          ),
                        ),
                        onPressed: () => _saveSearchHit(hit),
                        icon: const Icon(Icons.bookmark_add_outlined, size: 16),
                        label: const Text(PaperS.saveToLibrary),
                      ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              hit.authors.isNotEmpty
                  ? hit.authors.join(', ')
                  : PaperS.authorsUnknown,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tokens.inkSoft,
                fontSize: tokens.metaSize + 1,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              metaParts.join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tokens.inkFaint,
                fontSize: tokens.metaSize,
              ),
            ),
            if (hit.abstractText.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                hit.abstractText,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: tokens.bodyText,
                  fontSize: tokens.bodySize - 1,
                  height: 1.5,
                ),
              ),
            ],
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
              SizedBox(width: 330, child: listPane),
              VerticalDivider(width: tokens.borderWidth, color: tokens.hairline),
              Expanded(child: detailPane),
            ],
          );
        }
        return Column(
          children: <Widget>[
            SizedBox(height: 240, child: listPane),
            Divider(height: tokens.borderWidth, color: tokens.hairline),
            Expanded(child: detailPane),
          ],
        );
      },
    );
  }

  Widget _buildLibraryListPane(YunongTokens tokens) {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          TextField(
            key: const Key('paper-library-filter'),
            controller: _libraryFilterController,
            style: TextStyle(color: tokens.ink, fontSize: tokens.bodySize),
            decoration: _inputDecoration(
              tokens,
              hintText: PaperS.libraryFilterHint,
              prefixIcon: Icon(
                Icons.filter_list,
                size: 18,
                color: tokens.inkSoft,
              ),
            ),
            onChanged: (_) => _reloadLibrary(),
          ),
          const SizedBox(height: 8),
          Text(
            PaperS.libraryPaperCount(_libraryPapers.length),
            style: TextStyle(
              color: tokens.inkFaint,
              fontSize: tokens.metaSize,
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _libraryPapers.isEmpty
                ? Center(
                    child: Text(
                      _libraryFilterController.text.trim().isEmpty
                          ? PaperS.libraryEmpty
                          : PaperS.libraryNoMatch,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: tokens.inkSoft,
                        fontSize: tokens.bodySize - 1,
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: _libraryPapers.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 6),
                    itemBuilder: (BuildContext ctx, int index) {
                      final PaperRecord paper = _libraryPapers[index];
                      final bool selected = paper.id == _selectedPaperId;
                      return InkWell(
                        key: Key('paper-lib-item-${paper.id}'),
                        borderRadius: BorderRadius.circular(tokens.radiusS),
                        onTap: () => _selectPaper(paper.id),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: selected ? tokens.accentWash : tokens.surface,
                            borderRadius: BorderRadius.circular(tokens.radiusS),
                            border: Border.all(
                              color: selected ? tokens.accent : tokens.hairline,
                              width: tokens.borderWidth,
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.all(10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  paper.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: tokens.ink,
                                    fontSize: tokens.bodySize - 0.5,
                                    fontWeight: selected
                                        ? tokens.strongWeight
                                        : FontWeight.w500,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '${paper.authors.isNotEmpty ? paper.authors.first : PaperS.authorsUnknown}'
                                  '${paper.year != null ? ' · ${paper.year}' : ''}'
                                  '${paper.venue.isNotEmpty ? ' · ${paper.venue}' : ''}',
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
      return Center(
        child: Text(
          PaperS.selectPaperHint,
          style: TextStyle(color: tokens.inkSoft, fontSize: tokens.bodySize),
        ),
      );
    }

    final String gbCitation = CitationFormatter.formatGbT7714(paper, index: 1);
    final String apaCitation = CitationFormatter.formatApa7(paper);

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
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
                    fontSize: tokens.titleSize,
                    fontWeight: tokens.titleWeight,
                    fontFamily: tokens.displayFontFamily,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                key: const Key('paper-delete-selected'),
                tooltip: PaperS.deletePaper,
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
            ),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            children: <Widget>[
              if (paper.year != null)
                Text(
                  '${paper.year}',
                  style: TextStyle(
                    color: tokens.inkFaint,
                    fontSize: tokens.metaSize + 1,
                  ),
                ),
              if (paper.venue.isNotEmpty)
                Text(
                  paper.venue,
                  style: TextStyle(
                    color: tokens.inkFaint,
                    fontSize: tokens.metaSize + 1,
                  ),
                ),
              if (paper.normalizedDoi.isNotEmpty)
                Text(
                  'DOI: ${paper.normalizedDoi}',
                  style: TextStyle(
                    color: tokens.inkFaint,
                    fontSize: tokens.metaSize + 1,
                  ),
                ),
              if (paper.normalizedArxivId.isNotEmpty)
                Text(
                  'arXiv:${paper.normalizedArxivId}',
                  style: TextStyle(
                    color: tokens.inkFaint,
                    fontSize: tokens.metaSize + 1,
                  ),
                ),
            ],
          ),
          if (paper.abstractText.isNotEmpty) ...<Widget>[
            const SizedBox(height: 14),
            Text(
              PaperS.abstractTitle,
              style: TextStyle(
                color: tokens.inkSoft,
                fontSize: tokens.metaSize + 1,
                fontWeight: tokens.strongWeight,
              ),
            ),
            const SizedBox(height: 4),
            SelectableText(
              paper.abstractText,
              style: TextStyle(
                color: tokens.bodyText,
                fontSize: tokens.bodySize,
                height: tokens.bodyHeight,
              ),
            ),
          ],
          const SizedBox(height: 16),
          Text(
            PaperS.citationPreviewTitle,
            style: TextStyle(
              color: tokens.inkSoft,
              fontSize: tokens.metaSize + 1,
              fontWeight: tokens.strongWeight,
            ),
          ),
          const SizedBox(height: 8),
          _buildCitationCopyBox(
            tokens: tokens,
            label: PaperS.citationStyleGbT7714,
            citationText: gbCitation,
          ),
          const SizedBox(height: 8),
          _buildCitationCopyBox(
            tokens: tokens,
            label: PaperS.citationStyleApa7,
            citationText: apaCitation,
          ),
          const SizedBox(height: 20),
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
            Text(
              PaperS.notesEmpty,
              style: TextStyle(
                color: tokens.inkFaint,
                fontSize: tokens.bodySize - 1,
              ),
            )
          else
            Column(
              children: _selectedPaperNotes.map((PaperNoteRecord note) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: tokens.surface,
                      borderRadius: BorderRadius.circular(tokens.radiusS),
                      border: Border.all(
                        color: tokens.hairline,
                        width: tokens.borderWidth,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                if (note.section.isNotEmpty ||
                                    note.pageRef.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 4),
                                    child: Text(
                                      <String>[
                                        if (note.section.isNotEmpty)
                                          note.section,
                                        if (note.pageRef.isNotEmpty)
                                          note.pageRef,
                                      ].join(' · '),
                                      style: TextStyle(
                                        color: tokens.inkSoft,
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
                                    height: 1.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: PaperS.deleteNote,
                            iconSize: 18,
                            onPressed: () => _deleteNote(paper.id, note.id),
                            icon: Icon(
                              Icons.close,
                              color: tokens.inkFaint,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(growable: false),
            ),
          const SizedBox(height: 10),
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
            style: TextStyle(color: tokens.ink, fontSize: tokens.bodySize),
            decoration: _inputDecoration(
              tokens,
              hintText: PaperS.noteContentHint,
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
    );
  }

  Widget _buildCitationCopyBox({
    required YunongTokens tokens,
    required String label,
    required String citationText,
  }) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.surface,
        borderRadius: BorderRadius.circular(tokens.radiusS),
        border: Border.all(color: tokens.hairline, width: tokens.borderWidth),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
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
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: PaperS.copyCitation,
              iconSize: 18,
              onPressed: () => _copyText(citationText),
              icon: Icon(Icons.copy_outlined, color: tokens.inkSoft),
            ),
          ],
        ),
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

    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildWritingToolbar(tokens, active, validation),
          const SizedBox(height: 12),
          if (active == null)
            Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      PaperS.noProjects,
                      style: TextStyle(
                        color: tokens.inkSoft,
                        fontSize: tokens.bodySize,
                      ),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      key: const Key('paper-empty-new-project'),
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.ctaBg,
                        foregroundColor: tokens.ctaFg,
                      ),
                      onPressed: _openCreateProjectDialog,
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text(PaperS.newProject),
                    ),
                  ],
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
                        const SizedBox(width: 14),
                        SizedBox(width: 310, child: citationsPanel),
                      ],
                    );
                  }
                  return Column(
                    children: <Widget>[
                      Expanded(flex: 3, child: editors),
                      const SizedBox(height: 10),
                      Expanded(flex: 2, child: citationsPanel),
                    ],
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildWritingToolbar(
    YunongTokens tokens,
    WritingProjectRecord? active,
    CitationValidationReport? validation,
  ) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        if (_projects.isNotEmpty && active != null)
          DropdownButtonHideUnderline(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: tokens.surface,
                borderRadius: BorderRadius.circular(tokens.radiusS),
                border: Border.all(
                  color: tokens.controlBorder,
                  width: tokens.borderWidth,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: DropdownButton<String>(
                  key: const Key('paper-project-selector'),
                  value: active.id,
                  isDense: true,
                  dropdownColor: tokens.surface,
                  style: TextStyle(
                    color: tokens.ink,
                    fontSize: tokens.bodySize - 0.5,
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
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(tokens.radiusS),
            ),
          ),
          onPressed: _openCreateProjectDialog,
          icon: const Icon(Icons.add, size: 16),
          label: const Text(PaperS.newProject),
        ),
        if (active != null) ...<Widget>[
          SegmentedButton<CitationStyle>(
            key: const Key('paper-style-switcher'),
            showSelectedIcon: false,
            style: ButtonStyle(
              visualDensity: VisualDensity.compact,
              side: WidgetStatePropertyAll<BorderSide>(
                BorderSide(
                  color: tokens.controlBorder,
                  width: tokens.borderWidth,
                ),
              ),
            ),
            segments: const <ButtonSegment<CitationStyle>>[
              ButtonSegment<CitationStyle>(
                value: CitationStyle.gbT7714,
                label: Text(PaperS.citationStyleGbT7714),
              ),
              ButtonSegment<CitationStyle>(
                value: CitationStyle.apa7,
                label: Text(PaperS.citationStyleApa7),
              ),
            ],
            selected: <CitationStyle>{active.citationStyle},
            onSelectionChanged: (Set<CitationStyle> next) {
              if (next.isNotEmpty) {
                _updateCitationStyle(next.first);
              }
            },
          ),
          if (validation != null)
            _buildValidatorChip(tokens, scheme, validation),
          OutlinedButton.icon(
            key: const Key('paper-save-draft-btn'),
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.ink,
              side: BorderSide(
                color: tokens.controlBorder,
                width: tokens.borderWidth,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(tokens.radiusS),
              ),
            ),
            onPressed: _saveActiveDraft,
            icon: const Icon(Icons.save_outlined, size: 16),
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
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(tokens.radiusS),
              ),
            ),
            onPressed: _exporting ? null : () => _exportProject(asDocx: false),
            icon: const Icon(Icons.description_outlined, size: 16),
            label: const Text(PaperS.exportMarkdown),
          ),
          FilledButton.icon(
            key: const Key('paper-export-docx-btn'),
            style: FilledButton.styleFrom(
              backgroundColor: tokens.ctaBg,
              foregroundColor: tokens.ctaFg,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(tokens.radiusS),
              ),
            ),
            onPressed: _exporting ? null : () => _exportProject(asDocx: true),
            icon: const Icon(Icons.article_outlined, size: 16),
            label: const Text(PaperS.exportDocx),
          ),
          IconButton(
            key: const Key('paper-delete-project-btn'),
            tooltip: PaperS.deleteProject,
            iconSize: 18,
            onPressed: _deleteActiveProject,
            icon: Icon(Icons.delete_outline, color: tokens.inkSoft),
          ),
        ],
      ],
    );
  }

  Widget _buildValidatorChip(
    YunongTokens tokens,
    ColorScheme scheme,
    CitationValidationReport report,
  ) {
    if (report.valid) {
      final int verifiedCount = report.orderedReferences.length;
      final String label = verifiedCount > 0
          ? PaperS.validatorVerified(verifiedCount)
          : PaperS.validatorCleanNoCitations;
      return KeyedSubtree(
        key: const Key('paper-validator-chip'),
        child: _statusPill(
          tokens: tokens,
          label: label,
          icon: Icons.verified_outlined,
          bg: tokens.accentWash,
          fg: tokens.ink,
          border: tokens.controlBorder,
        ),
      );
    }
    final int badCount =
        report.unboundKeys.length + report.missingPaperIds.length;
    return KeyedSubtree(
      key: const Key('paper-validator-chip'),
      child: _statusPill(
        tokens: tokens,
        label: PaperS.validatorUnverified(badCount),
        icon: Icons.error_outline,
        bg: scheme.errorContainer,
        fg: scheme.onErrorContainer,
        border: scheme.error,
      ),
    );
  }

  Widget _buildEditorsPane(YunongTokens tokens) {
    return Column(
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
        const SizedBox(height: 6),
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
              height: 1.5,
            ),
            decoration: _inputDecoration(tokens, hintText: PaperS.outlineHint),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          PaperS.draftLabel,
          style: TextStyle(
            color: tokens.inkSoft,
            fontSize: tokens.metaSize + 1,
            fontWeight: tokens.strongWeight,
          ),
        ),
        const SizedBox(height: 6),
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
            decoration: _inputDecoration(tokens, hintText: PaperS.draftHint),
          ),
        ),
      ],
    );
  }

  Widget _buildCitationsPane(
    YunongTokens tokens,
    Map<String, PaperRecord> boundPapersMap,
    CitationValidationReport validation,
  ) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.surface,
        borderRadius: BorderRadius.circular(tokens.radiusM),
        border: Border.all(color: tokens.hairline, width: tokens.borderWidth),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    PaperS.boundCitationsTitle,
                    style: TextStyle(
                      color: tokens.ink,
                      fontSize: tokens.bodySize,
                      fontWeight: tokens.strongWeight,
                    ),
                  ),
                ),
                TextButton.icon(
                  key: const Key('paper-bind-citation-btn'),
                  onPressed: _openBindPaperDialog,
                  icon: const Icon(Icons.add_link, size: 16),
                  label: const Text(PaperS.bindFromLibrary),
                ),
              ],
            ),
            if (!validation.valid) ...<Widget>[
              const SizedBox(height: 6),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(tokens.radiusS),
                  border: Border.all(
                    color: scheme.error,
                    width: tokens.borderWidth,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (validation.unboundKeys.isNotEmpty)
                        Text(
                          PaperS.validatorUnboundDetail(
                            validation.unboundKeys.join(', '),
                          ),
                          style: TextStyle(
                            color: scheme.onErrorContainer,
                            fontSize: tokens.metaSize + 0.5,
                          ),
                        ),
                      if (validation.missingPaperIds.isNotEmpty)
                        Text(
                          PaperS.validatorMissingPapersDetail(
                            validation.missingPaperIds.join(', '),
                          ),
                          style: TextStyle(
                            color: scheme.onErrorContainer,
                            fontSize: tokens.metaSize + 0.5,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: _projectCitations.isEmpty
                  ? Center(
                      child: Text(
                        PaperS.boundCitationsEmpty,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: tokens.inkFaint,
                          fontSize: tokens.bodySize - 1,
                          height: 1.5,
                        ),
                      ),
                    )
                  : ListView.separated(
                      itemCount: _projectCitations.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (BuildContext ctx, int index) {
                        final WritingCitationRecord binding =
                            _projectCitations[index];
                        final PaperRecord? paper =
                            boundPapersMap[binding.paperId];
                        return DecoratedBox(
                          decoration: BoxDecoration(
                            color: tokens.canvas,
                            borderRadius:
                                BorderRadius.circular(tokens.radiusS),
                            border: Border.all(
                              color: tokens.hairline,
                              width: tokens.borderWidth,
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.all(8),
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
                                      key: Key(
                                        'paper-insert-cite-${binding.citeKey}',
                                      ),
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                        ),
                                      ),
                                      onPressed: () =>
                                          _insertCiteKeyAtCursor(
                                        binding.citeKey,
                                      ),
                                      child: const Text(PaperS.insertCiteKey),
                                    ),
                                    IconButton(
                                      tooltip: PaperS.unbindCitation,
                                      iconSize: 16,
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () =>
                                          _unbindCitation(binding.paperId),
                                      icon: Icon(
                                        Icons.link_off,
                                        color: tokens.inkFaint,
                                      ),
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
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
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
  }) {
    final OutlineInputBorder border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(tokens.radiusS),
      borderSide: BorderSide(
        color: tokens.controlBorder,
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
      fillColor: tokens.surface,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: border,
      enabledBorder: border,
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(tokens.radiusS),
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
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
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

  Widget _statusPill({
    required YunongTokens tokens,
    required String label,
    required IconData icon,
    required Color bg,
    required Color fg,
    required Color border,
  }) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(tokens.radiusS),
        border: Border.all(color: border, width: tokens.borderWidth),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 15, color: fg),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: fg,
                fontSize: tokens.metaSize + 1,
                fontWeight: FontWeight.w500,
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
