// Companion reading page: adaptive desktop split-pane reader & mobile quick
// handout/note reader. Strictly uses [YunongTokens] (`context.tokens`),
// shared workbench primitives, and localized strings from
// `l10n/learning_strings.dart`.

import 'package:flutter/material.dart';

import '../../core/db/personal_database.dart';
import '../../l10n/learning_strings.dart';
import '../../theme/yunong_tokens.dart';
import '../../ui/markdown_view.dart';
import '../../ui/workbench_chrome.dart';
import 'reading_file_importer.dart';
import 'reading_service.dart';

/// Adaptive companion reading UI backed by [ReadingService].
class ReadingPage extends StatefulWidget {
  const ReadingPage({
    super.key,
    required this.service,
    required this.isDesktop,
    this.onAskAi,
    this.statusLeading,
    this.statusTrailing,
    this.filePicker,
  });

  final ReadingService service;
  final bool isDesktop;
  final void Function(String promptContext)? onAskAi;
  final Widget? statusLeading;
  final Widget? statusTrailing;
  final Future<PickedReadingFile?> Function()? filePicker;

  @override
  State<ReadingPage> createState() => _ReadingPageState();
}

class _ReadingPageState extends State<ReadingPage> {
  static const double _leftRailWidth = 264;
  static const double _rightRailWidth = 300;
  static const double _threeColumnBreakpoint = 1080;
  static const double _readingMaxWidth = 740;

  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _inlineNoteController = TextEditingController();
  final TextEditingController _inlineQuoteController = TextEditingController();

  // Targeted notifiers keep search typing isolated from rebuilding the reader.
  final ValueNotifier<String> _searchQueryNotifier = ValueNotifier<String>('');
  final ValueNotifier<List<PersonalSearchHit>> _searchHitsNotifier =
      ValueNotifier<List<PersonalSearchHit>>(const <PersonalSearchHit>[]);

  List<ReadingDocument> _documents = const <ReadingDocument>[];
  List<ReadingAnnotation> _annotations = const <ReadingAnnotation>[];

  int? _selectedDocId;
  int _selectedSectionIndex = 0;
  bool _mobileReadingOpen = false;
  bool _searchVisible = false;
  bool _notesPanelOpen = true;
  bool _loading = true;
  bool _importingFile = false;
  String? _error;

  ReadingDocument? get _selectedDoc {
    final int? id = _selectedDocId;
    if (id == null) {
      return null;
    }
    for (final ReadingDocument doc in _documents) {
      if (doc.id == id) {
        return doc;
      }
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _searchController.dispose();
    _inlineNoteController.dispose();
    _inlineQuoteController.dispose();
    _searchQueryNotifier.dispose();
    _searchHitsNotifier.dispose();
    super.dispose();
  }

  void _reload({int? selectDocId}) {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<ReadingDocument> docs = widget.service.listDocuments();
      int? nextId = selectDocId ?? _selectedDocId;
      if (nextId != null && !docs.any((ReadingDocument d) => d.id == nextId)) {
        nextId = null;
      }
      if (nextId == null && docs.isNotEmpty && widget.isDesktop) {
        nextId = docs.first.id;
      }
      final List<ReadingAnnotation> notes = nextId == null
          ? const <ReadingAnnotation>[]
          : widget.service.listAnnotations(nextId);

      setState(() {
        _documents = docs;
        _selectedDocId = nextId;
        _selectedSectionIndex = 0;
        _annotations = notes;
        if (nextId == null) {
          _mobileReadingOpen = false;
        }
        _loading = false;
      });
    } on Object {
      setState(() {
        _error = ReadingS.loadError;
        _loading = false;
      });
    }
  }

  void _selectDocument(ReadingDocument doc, {bool openMobileReader = false}) {
    final List<ReadingAnnotation> notes = widget.service.listAnnotations(doc.id);
    setState(() {
      _selectedDocId = doc.id;
      _selectedSectionIndex = 0;
      _annotations = notes;
      if (openMobileReader) {
        _mobileReadingOpen = true;
      }
    });
  }

  void _runSearch(String query) {
    final String trimmed = query.trim();
    _searchQueryNotifier.value = trimmed;
    if (trimmed.isEmpty) {
      _searchHitsNotifier.value = const <PersonalSearchHit>[];
      return;
    }
    _searchHitsNotifier.value = widget.service.searchDocumentsAndNotes(trimmed);
  }

  void _clearSearch() {
    _searchController.clear();
    _searchQueryNotifier.value = '';
    _searchHitsNotifier.value = const <PersonalSearchHit>[];
  }

  void _openSearchHit(PersonalSearchHit hit) {
    int? targetDocId;
    if (hit.sourceType == ReadingService.docSourceType) {
      targetDocId = hit.numericId;
    } else if (hit.sourceType == ReadingService.noteSourceType) {
      for (final ReadingDocument doc in _documents) {
        final List<ReadingAnnotation> notes =
            widget.service.listAnnotations(doc.id);
        if (notes.any((ReadingAnnotation n) => n.id == hit.numericId)) {
          targetDocId = doc.id;
          break;
        }
      }
    }
    if (targetDocId == null) {
      return;
    }
    for (final ReadingDocument doc in _documents) {
      if (doc.id == targetDocId) {
        _selectDocument(doc, openMobileReader: !widget.isDesktop);
        _clearSearch();
        setState(() => _searchVisible = false);
        break;
      }
    }
  }

  Future<void> _openAddHandoutDialog() async {
    final _HandoutDraft? draft = await showDialog<_HandoutDraft>(
      context: context,
      builder: (BuildContext context) => const _AddHandoutDialog(),
    );
    if (draft == null || !mounted) {
      return;
    }
    final ReadingDocument created = widget.service.addDocument(
      title: draft.title,
      courseTag: draft.courseTag,
      body: draft.body,
    );
    _reload(selectDocId: created.id);
    if (!widget.isDesktop) {
      setState(() => _mobileReadingOpen = true);
    }
  }

  Future<void> _importLocalFile() async {
    if (_importingFile) {
      return;
    }
    setState(() => _importingFile = true);
    try {
      final Future<PickedReadingFile?> Function() picker =
          widget.filePicker ?? ReadingFileImporter.pickFromSystem;
      final PickedReadingFile? picked = await picker();
      if (picked == null || !mounted) {
        return;
      }
      final ReadingImportResult parsed =
          ReadingFileImporter.parsePickedFile(picked);
      final ReadingDocument created = widget.service.addDocument(
        title: parsed.title,
        courseTag: '',
        body: parsed.body,
      );
      if (!mounted) {
        return;
      }
      _reload(selectDocId: created.id);
      if (!widget.isDesktop) {
        setState(() => _mobileReadingOpen = true);
      }
      if (parsed.hadMalformedUtf8) {
        _showSnackBar(
          ReadingS.importFileUtf8Warning(created.title),
          isWarning: true,
        );
      } else {
        _showSnackBar(ReadingS.importFileSuccess(created.title));
      }
    } on ReadingImportException catch (err) {
      if (mounted) {
        _showSnackBar(_importErrorMessage(err.reason), isError: true);
      }
    } on Object {
      if (mounted) {
        _showSnackBar(ReadingS.importErrorIo, isError: true);
      }
    } finally {
      if (mounted) {
        setState(() => _importingFile = false);
      }
    }
  }

  String _importErrorMessage(ReadingImportReason reason) {
    switch (reason) {
      case ReadingImportReason.unsupportedExtension:
        return ReadingS.importErrorUnsupportedExtension;
      case ReadingImportReason.fileTooLarge:
        return ReadingS.importErrorFileTooLarge;
      case ReadingImportReason.emptyFile:
        return ReadingS.importErrorEmptyFile;
      case ReadingImportReason.binaryOrUnreadable:
        return ReadingS.importErrorBinaryOrUnreadable;
      case ReadingImportReason.ioError:
        return ReadingS.importErrorIo;
    }
  }

  void _showSnackBar(
    String message, {
    bool isError = false,
    bool isWarning = false,
  }) {
    final ScaffoldMessengerState? messenger =
        ScaffoldMessenger.maybeOf(context);
    if (messenger == null) {
      return;
    }
    final YunongTokens t = context.tokens;
    final ThemeData theme = Theme.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: isError
              ? TextStyle(color: theme.colorScheme.onError)
              : (isWarning ? TextStyle(color: t.warnFg) : null),
        ),
        backgroundColor: isError
            ? theme.colorScheme.error
            : (isWarning ? t.warnBg : null),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: isError || isWarning ? 4 : 3),
      ),
    );
  }

  Future<void> _confirmDeleteDocument(ReadingDocument doc) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text(ReadingS.confirmDeleteDocTitle),
        content: Text('${doc.title}\n\n${ReadingS.confirmDeleteDocBody}'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text(ReadingS.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text(ReadingS.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    widget.service.deleteDocument(doc.id);
    _reload();
  }

  void _addNoteForCurrentSection({
    required String noteText,
    String quoteText = '',
  }) {
    final ReadingDocument? doc = _selectedDoc;
    if (doc == null || noteText.trim().isEmpty) {
      return;
    }
    final String sectionTitle = doc.sections.isNotEmpty
        ? doc.sections[_selectedSectionIndex.clamp(0, doc.sections.length - 1)]
            .heading
        : ReadingS.defaultSectionHeading;

    widget.service.addAnnotation(
      documentId: doc.id,
      sectionTitle: sectionTitle,
      quote: quoteText.trim(),
      note: noteText.trim(),
    );
    final List<ReadingAnnotation> refreshed =
        widget.service.listAnnotations(doc.id);
    setState(() {
      _annotations = refreshed;
    });
  }

  void _submitInlineNote() {
    final String note = _inlineNoteController.text.trim();
    if (note.isEmpty) {
      return;
    }
    _addNoteForCurrentSection(
      noteText: note,
      quoteText: _inlineQuoteController.text.trim(),
    );
    _inlineNoteController.clear();
    _inlineQuoteController.clear();
  }

  void _deleteAnnotation(int annotationId) {
    final ReadingDocument? doc = _selectedDoc;
    if (doc == null) {
      return;
    }
    widget.service.deleteAnnotation(annotationId);
    setState(() {
      _annotations = widget.service.listAnnotations(doc.id);
    });
  }

  void _askAiForCurrentSection() {
    final void Function(String)? callback = widget.onAskAi;
    final ReadingDocument? doc = _selectedDoc;
    if (callback == null || doc == null) {
      return;
    }
    final String promptContext = widget.service.buildSectionPromptContext(
      doc.id,
      _selectedSectionIndex,
    );
    callback(promptContext);
  }

  Future<void> _openMobileNotesSheet() async {
    final ReadingDocument? doc = _selectedDoc;
    if (doc == null) {
      return;
    }
    final YunongTokens t = context.tokens;
    final String sectionHeading = doc.sections.isNotEmpty
        ? doc.sections[_selectedSectionIndex.clamp(0, doc.sections.length - 1)]
            .heading
        : ReadingS.defaultSectionHeading;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: t.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(t.radiusL)),
      ),
      builder: (BuildContext sheetContext) {
        return _MobileNotesSheet(
          sectionHeading: sectionHeading,
          annotations: _annotations,
          onAdd: (String note, String quote) {
            _addNoteForCurrentSection(noteText: note, quoteText: quote);
          },
          onDelete: _deleteAnnotation,
          loadAnnotations: () => widget.service.listAnnotations(doc.id),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    final bool showMobileBack = !widget.isDesktop && _mobileReadingOpen;

    final Widget body = SafeArea(
      bottom: false,
      child: Column(
        children: <Widget>[
          WorkbenchHeader(
            leading: showMobileBack
                ? IconButton(
                    key: const Key('reading-mobile-back'),
                    tooltip: ReadingS.backToList,
                    icon: const Icon(Icons.arrow_back, size: 20),
                    constraints:
                        const BoxConstraints.tightFor(width: 38, height: 38),
                    padding: EdgeInsets.zero,
                    onPressed: () =>
                        setState(() => _mobileReadingOpen = false),
                  )
                : widget.statusLeading,
            title: showMobileBack && _selectedDoc != null
                ? _selectedDoc!.title
                : ReadingS.pageTitle,
            actions: <Widget>[
              IconButton(
                key: const Key('reading-search-toggle'),
                tooltip: ReadingS.searchAction,
                icon: Icon(
                  _searchVisible ? Icons.close : Icons.search,
                  size: 20,
                  color: _searchVisible ? t.accent : t.inkSoft,
                ),
                constraints:
                    const BoxConstraints.tightFor(width: 38, height: 38),
                padding: EdgeInsets.zero,
                onPressed: () {
                  setState(() {
                    _searchVisible = !_searchVisible;
                    if (!_searchVisible) {
                      _clearSearch();
                    }
                  });
                },
              ),
              if (widget.isDesktop && _documents.isNotEmpty)
                IconButton(
                  key: const Key('reading-notes-toggle'),
                  tooltip: _notesPanelOpen
                      ? ReadingS.hideNotesPanel
                      : ReadingS.showNotesPanel,
                  icon: Icon(
                    _notesPanelOpen
                        ? Icons.view_sidebar
                        : Icons.view_sidebar_outlined,
                    size: 19,
                    color: _notesPanelOpen ? t.accent : t.inkSoft,
                  ),
                  constraints:
                      const BoxConstraints.tightFor(width: 38, height: 38),
                  padding: EdgeInsets.zero,
                  onPressed: () =>
                      setState(() => _notesPanelOpen = !_notesPanelOpen),
                ),
              _buildImportFileHeaderAction(t),
              IconButton(
                key: const Key('reading-add-handout'),
                tooltip: ReadingS.addHandout,
                icon: Icon(Icons.add, size: 21, color: t.ink),
                constraints:
                    const BoxConstraints.tightFor(width: 38, height: 38),
                padding: EdgeInsets.zero,
                onPressed: _openAddHandoutDialog,
              ),
            ],
            trailing: widget.statusTrailing,
          ),
          if (_searchVisible)
            _ReadingSearchPanel(
              controller: _searchController,
              queryNotifier: _searchQueryNotifier,
              hitsNotifier: _searchHitsNotifier,
              onChanged: _runSearch,
              onClear: _clearSearch,
              onOpenHit: _openSearchHit,
            ),
          Expanded(child: _buildBody(context, t)),
        ],
      ),
    );

    if (Scaffold.maybeOf(context) == null) {
      return Scaffold(
        backgroundColor:
            t.canvasGradient == null ? t.canvas : Colors.transparent,
        body: body,
      );
    }

    return Material(
      color: t.canvasGradient == null ? t.canvas : Colors.transparent,
      child: body,
    );
  }

  Widget _buildImportFileHeaderAction(YunongTokens t) {
    if (widget.isDesktop) {
      return Padding(
        padding: const EdgeInsets.only(right: 4),
        child: Tooltip(
          message: ReadingS.importLocalFileHint,
          child: OutlinedButton.icon(
            key: const Key('reading-import-file-btn'),
            onPressed: _importingFile ? null : _importLocalFile,
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              side: BorderSide(color: t.hairline, width: t.borderWidth),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(t.radiusS),
              ),
            ),
            icon: _importingFile
                ? SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: t.accent,
                    ),
                  )
                : Icon(Icons.upload_file_outlined, size: 16, color: t.ink),
            label: Text(
              _importingFile
                  ? ReadingS.importingLocalFile
                  : ReadingS.importLocalFile,
              style: TextStyle(fontSize: 12.5, color: t.ink),
            ),
          ),
        ),
      );
    }

    return IconButton(
      key: const Key('reading-import-file-btn'),
      tooltip: ReadingS.importLocalFile,
      icon: _importingFile
          ? SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: t.accent,
              ),
            )
          : Icon(Icons.upload_file_outlined, size: 20, color: t.ink),
      constraints: const BoxConstraints.tightFor(width: 38, height: 38),
      padding: EdgeInsets.zero,
      onPressed: _importingFile ? null : _importLocalFile,
    );
  }

  Widget _buildBody(BuildContext context, YunongTokens t) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return EmptyStateView(
        icon: Icons.error_outline,
        title: _error!,
      );
    }
    if (_documents.isEmpty) {
      return _buildEmptyState();
    }

    if (widget.isDesktop) {
      return _buildDesktopSplit(context, t);
    }
    return _mobileReadingOpen && _selectedDoc != null
        ? _buildMobileReader(context, t, _selectedDoc!)
        : _buildMobileDocList(context, t);
  }

  Widget _buildEmptyState() {
    return EmptyStateView(
      icon: Icons.menu_book_outlined,
      title: ReadingS.emptyDocumentsTitle,
      subtitle: ReadingS.emptyDocumentsBody,
      action: Wrap(
        spacing: 10,
        runSpacing: 10,
        alignment: WrapAlignment.center,
        children: <Widget>[
          FilledButton.icon(
            key: const Key('reading-empty-import-file'),
            onPressed: _importingFile ? null : _importLocalFile,
            icon: _importingFile
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.upload_file_outlined, size: 18),
            label: Text(
              _importingFile
                  ? ReadingS.importingLocalFile
                  : ReadingS.importLocalFile,
            ),
          ),
          OutlinedButton.icon(
            key: const Key('reading-empty-add'),
            onPressed: _openAddHandoutDialog,
            icon: const Icon(Icons.add, size: 18),
            label: const Text(ReadingS.addHandout),
          ),
        ],
      ),
    );
  }

  Widget _buildDesktopSplit(BuildContext context, YunongTokens t) {
    final ReadingDocument? doc = _selectedDoc;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool showSideNotesRail =
            doc != null && _notesPanelOpen && constraints.maxWidth >= _threeColumnBreakpoint;
        final bool showStackedNotes =
            doc != null && _notesPanelOpen && constraints.maxWidth < _threeColumnBreakpoint;

        return Row(
          key: const Key('reading-desktop-split'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildLeftRail(context, t, doc),
            Expanded(
              child: doc == null
                  ? const EmptyStateView(
                      icon: Icons.menu_book_outlined,
                      title: ReadingS.noDocumentSelected,
                    )
                  : _buildReaderCanvas(
                      context,
                      t,
                      doc,
                      showAskAiButton: true,
                      showStackedAnnotations: showStackedNotes,
                    ),
            ),
            if (showSideNotesRail) _buildRightNotesRail(t),
          ],
        );
      },
    );
  }

  Widget _buildLeftRail(
    BuildContext context,
    YunongTokens t,
    ReadingDocument? doc,
  ) {
    return SizedBox(
      width: _leftRailWidth,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: t.surface,
          border: Border(
            right: BorderSide(color: t.hairline, width: t.borderWidth),
          ),
        ),
        child: ListView(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: _sectionLabel(t, ReadingS.documentsHeader),
            ),
            const SizedBox(height: 8),
            for (final ReadingDocument item in _documents)
              RepaintBoundary(
                child: _buildDocumentTile(
                  context,
                  t,
                  item,
                  selected: item.id == _selectedDocId,
                  onTap: () => _selectDocument(item),
                ),
              ),
            if (doc != null && doc.sections.isNotEmpty) ...<Widget>[
              const SizedBox(height: 18),
              Divider(color: t.hairline, height: 1, thickness: t.borderWidth),
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: _sectionLabel(t, ReadingS.outlineHeader),
              ),
              const SizedBox(height: 8),
              for (final ReadingSection sec in doc.sections)
                RepaintBoundary(child: _buildOutlineTile(t, sec)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildRightNotesRail(YunongTokens t) {
    return SizedBox(
      width: _rightRailWidth,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: t.surface,
          border: Border(
            left: BorderSide(color: t.hairline, width: t.borderWidth),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: _sectionLabel(t, ReadingS.annotationsHeader),
                  ),
                  StatusPill(
                    label: ReadingS.noteCount(_annotations.length),
                    tone: StatusTone.neutral,
                    showDot: false,
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: _buildInlineNoteComposer(t, compactStacked: true),
            ),
            Divider(color: t.hairline, height: 1, thickness: t.borderWidth),
            Expanded(
              child: _annotations.isEmpty
                  ? const EmptyStateView(
                      icon: Icons.edit_note_outlined,
                      title: ReadingS.emptyNotesTitle,
                      subtitle: ReadingS.emptyNotes,
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(14),
                      itemCount: _annotations.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 10),
                      itemBuilder: (BuildContext context, int index) {
                        return RepaintBoundary(
                          child: _buildAnnotationCard(
                            t,
                            _annotations[index],
                            onSurfaceRail: true,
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

  Widget _buildMobileDocList(BuildContext context, YunongTokens t) {
    return ListView.separated(
      key: const Key('reading-mobile-list'),
      padding: const EdgeInsets.all(16),
      itemCount: _documents.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (BuildContext context, int index) {
        final ReadingDocument doc = _documents[index];
        return RepaintBoundary(
          child: _buildDocumentTile(
            context,
            t,
            doc,
            selected: doc.id == _selectedDocId,
            bordered: true,
            onTap: () => _selectDocument(doc, openMobileReader: true),
          ),
        );
      },
    );
  }

  Widget _buildMobileReader(
    BuildContext context,
    YunongTokens t,
    ReadingDocument doc,
  ) {
    return Column(
      key: const Key('reading-mobile-reader'),
      children: <Widget>[
        Expanded(
          child: _buildReaderCanvas(
            context,
            t,
            doc,
            showAskAiButton: false,
            showStackedAnnotations: false,
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: t.surface,
            border: Border(
              top: BorderSide(color: t.hairline, width: t.borderWidth),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: <Widget>[
                OutlinedButton.icon(
                  key: const Key('reading-mobile-notes-btn'),
                  onPressed: _openMobileNotesSheet,
                  icon: const Icon(Icons.edit_note_outlined, size: 18),
                  label: Text(
                    '${ReadingS.annotationsHeader} (${_annotations.length})',
                  ),
                ),
                const Spacer(),
                if (widget.onAskAi != null)
                  FilledButton.tonalIcon(
                    key: const Key('reading-ask-ai-btn'),
                    onPressed: _askAiForCurrentSection,
                    icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                    label: const Text(ReadingS.askAi),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDocumentTile(
    BuildContext context,
    YunongTokens t,
    ReadingDocument doc, {
    required bool selected,
    bool bordered = false,
    required VoidCallback onTap,
  }) {
    final String courseLabel =
        doc.courseTag.isEmpty ? ReadingS.uncategorizedCourse : doc.courseTag;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(t.radiusS),
          onTap: onTap,
          child: AnimatedContainer(
            duration: t.fast,
            curve: t.ease,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              color: selected
                  ? t.accentWash
                  : (bordered ? t.surface : Colors.transparent),
              borderRadius: BorderRadius.circular(t.radiusS),
              border: bordered
                  ? Border.all(
                      color: selected ? t.accent.withValues(alpha: 0.35) : t.hairline,
                      width: t.borderWidth,
                    )
                  : null,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        doc.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: t.bodySize - 0.5,
                          fontWeight:
                              selected ? t.strongWeight : FontWeight.w500,
                          color: selected ? t.accent : t.ink,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '$courseLabel · ${ReadingS.sectionCount(doc.sections.length)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: t.metaSize,
                          color: t.inkSoft,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: ReadingS.deleteDocument,
                  icon: Icon(Icons.delete_outline, size: 17, color: t.inkFaint),
                  constraints:
                      const BoxConstraints.tightFor(width: 30, height: 30),
                  padding: EdgeInsets.zero,
                  onPressed: () => _confirmDeleteDocument(doc),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildOutlineTile(YunongTokens t, ReadingSection section) {
    final bool active = section.index == _selectedSectionIndex;
    final double leftIndent =
        section.level <= 1 ? 10 : (section.level == 2 ? 20 : 28);
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(t.radiusS),
          onTap: () => setState(() => _selectedSectionIndex = section.index),
          child: AnimatedContainer(
            duration: t.fast,
            curve: t.ease,
            width: double.infinity,
            padding: EdgeInsets.fromLTRB(leftIndent, 7, 10, 7),
            decoration: BoxDecoration(
              color: active ? t.accentWash : Colors.transparent,
              borderRadius: BorderRadius.circular(t.radiusS),
            ),
            child: Text(
              section.heading,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: t.bodySize - 1,
                fontWeight: active ? t.strongWeight : FontWeight.w400,
                color: active ? t.accent : t.inkSoft,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildReaderCanvas(
    BuildContext context,
    YunongTokens t,
    ReadingDocument doc, {
    required bool showAskAiButton,
    required bool showStackedAnnotations,
  }) {
    final ReadingSection? section = doc.sections.isEmpty
        ? null
        : doc.sections[_selectedSectionIndex.clamp(0, doc.sections.length - 1)];
    final List<String> terms = section != null && section.keyTerms.isNotEmpty
        ? section.keyTerms
        : doc.keyTerms;
    final String bodyMarkdown = section != null && section.content.isNotEmpty
        ? section.content
        : doc.body;

    return SingleChildScrollView(
      child: CenteredContentColumn(
        maxWidth: _readingMaxWidth,
        padding: EdgeInsets.symmetric(
          horizontal: widget.isDesktop ? 32 : 18,
          vertical: widget.isDesktop ? 26 : 18,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // Section navigation pills when document has multiple sections
            if (doc.sections.length > 1) ...<Widget>[
              _buildSectionNavPills(t, doc.sections),
              const SizedBox(height: 20),
            ],
            // Reading header row
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (doc.courseTag.isNotEmpty) ...<Widget>[
                        StatusPill(
                          label: doc.courseTag,
                          tone: StatusTone.neutral,
                          showDot: false,
                        ),
                        const SizedBox(height: 10),
                      ],
                      Text(
                        section?.heading ?? doc.title,
                        style: TextStyle(
                          fontSize: t.titleSize + 4,
                          fontWeight: t.titleWeight,
                          fontFamily: t.displayFontFamily,
                          height: 1.3,
                          color: t.ink,
                        ),
                      ),
                    ],
                  ),
                ),
                if (showAskAiButton && widget.onAskAi != null) ...<Widget>[
                  const SizedBox(width: 14),
                  FilledButton.tonalIcon(
                    key: const Key('reading-ask-ai-btn'),
                    onPressed: _askAiForCurrentSection,
                    style: FilledButton.styleFrom(
                      backgroundColor: t.accentWash,
                      foregroundColor: t.accent,
                      elevation: 0,
                    ),
                    icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                    label: const Text(ReadingS.askAi),
                  ),
                ],
              ],
            ),
            if (terms.isNotEmpty) ...<Widget>[
              const SizedBox(height: 18),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    ReadingS.keyTermsHeader,
                    style: TextStyle(
                      fontSize: t.metaSize,
                      fontWeight: FontWeight.w600,
                      color: t.inkFaint,
                    ),
                  ),
                  for (final String term in terms)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: t.surfaceAlt,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        term,
                        style: TextStyle(
                          fontSize: t.metaSize + 0.5,
                          fontWeight: FontWeight.w500,
                          color: t.ink,
                        ),
                      ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 22),
            Divider(color: t.hairline, height: 1, thickness: t.borderWidth),
            const SizedBox(height: 22),
            RepaintBoundary(
              child: LiteMarkdownView(
                data: bodyMarkdown,
                selectable: true,
                baseStyle: TextStyle(
                  fontSize: t.bodySize + 0.5,
                  height: t.bodyHeight + 0.08,
                  color: t.bodyText,
                ),
              ),
            ),
            if (showStackedAnnotations) ...<Widget>[
              const SizedBox(height: 32),
              Divider(color: t.hairline, height: 1, thickness: t.borderWidth),
              const SizedBox(height: 20),
              Row(
                children: <Widget>[
                  Expanded(
                    child: _sectionLabel(t, ReadingS.annotationsHeader),
                  ),
                  StatusPill(
                    label: ReadingS.noteCount(_annotations.length),
                    tone: StatusTone.neutral,
                    showDot: false,
                  ),
                ],
              ),
              const SizedBox(height: 14),
              _buildInlineNoteComposer(t, compactStacked: false),
              const SizedBox(height: 16),
              if (_annotations.isEmpty)
                const EmptyStateView(
                  icon: Icons.edit_note_outlined,
                  title: ReadingS.emptyNotesTitle,
                  subtitle: ReadingS.emptyNotes,
                )
              else
                for (final ReadingAnnotation item in _annotations)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: RepaintBoundary(
                      child: _buildAnnotationCard(
                        t,
                        item,
                        onSurfaceRail: false,
                      ),
                    ),
                  ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSectionNavPills(YunongTokens t, List<ReadingSection> sections) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: <Widget>[
          for (int i = 0; i < sections.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: 8),
            RepaintBoundary(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => setState(() => _selectedSectionIndex = i),
                  child: AnimatedContainer(
                    duration: t.fast,
                    curve: t.ease,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: i == _selectedSectionIndex
                          ? t.accentWash
                          : t.surfaceAlt,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      sections[i].heading,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: t.metaSize + 1,
                        fontWeight: i == _selectedSectionIndex
                            ? t.strongWeight
                            : FontWeight.w500,
                        color: i == _selectedSectionIndex
                            ? t.accent
                            : t.inkSoft,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildInlineNoteComposer(
    YunongTokens t, {
    required bool compactStacked,
  }) {
    if (compactStacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          TextField(
            key: const Key('reading-inline-quote-input'),
            controller: _inlineQuoteController,
            style: TextStyle(fontSize: t.bodySize - 1, color: t.ink),
            decoration: const InputDecoration(
              hintText: ReadingS.fieldQuote,
              isDense: true,
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('reading-inline-note-input'),
            controller: _inlineNoteController,
            minLines: 2,
            maxLines: 4,
            style: TextStyle(fontSize: t.bodySize - 0.5, color: t.ink),
            decoration: const InputDecoration(
              hintText: ReadingS.fieldNoteHint,
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              key: const Key('reading-inline-note-save'),
              onPressed: _submitInlineNote,
              child: const Text(ReadingS.addNote),
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        TextField(
          key: const Key('reading-inline-quote-input'),
          controller: _inlineQuoteController,
          decoration: const InputDecoration(
            hintText: ReadingS.fieldQuote,
            isDense: true,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                key: const Key('reading-inline-note-input'),
                controller: _inlineNoteController,
                decoration: const InputDecoration(
                  hintText: ReadingS.fieldNoteHint,
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: 10),
            FilledButton(
              key: const Key('reading-inline-note-save'),
              onPressed: _submitInlineNote,
              child: const Text(ReadingS.addNote),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildAnnotationCard(
    YunongTokens t,
    ReadingAnnotation item, {
    required bool onSurfaceRail,
  }) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: onSurfaceRail ? t.canvas : t.surface,
        borderRadius: BorderRadius.circular(t.radiusM),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    item.sectionTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: t.metaSize,
                      color: t.inkFaint,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (item.quote.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                      decoration: BoxDecoration(
                        color: t.surfaceAlt.withValues(alpha: 0.7),
                        border: Border(
                          left: BorderSide(color: t.accent, width: 2.5),
                        ),
                        borderRadius: const BorderRadius.only(
                          topRight: Radius.circular(6),
                          bottomRight: Radius.circular(6),
                        ),
                      ),
                      child: Text(
                        item.quote,
                        style: TextStyle(
                          fontSize: t.bodySize - 1,
                          fontStyle: FontStyle.italic,
                          height: 1.45,
                          color: t.inkSoft,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Text(
                    item.note,
                    style: TextStyle(
                      fontSize: t.bodySize - 0.5,
                      height: t.bodyHeight,
                      color: t.ink,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 4),
            IconButton(
              tooltip: ReadingS.deleteNote,
              icon: Icon(Icons.close, size: 15, color: t.inkFaint),
              constraints: const BoxConstraints.tightFor(width: 28, height: 28),
              padding: EdgeInsets.zero,
              onPressed: () => _deleteAnnotation(item.id),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionLabel(YunongTokens t, String label) {
    return Text(
      label,
      style: TextStyle(
        fontSize: t.overlineSize + 1,
        fontWeight: FontWeight.w600,
        letterSpacing: t.metaLetterSpacing,
        color: t.inkSoft,
      ),
    );
  }
}

/// Isolated search panel driven by [ValueNotifier]s so typing never triggers
/// rebuilds of the reading canvas or document list.
class _ReadingSearchPanel extends StatelessWidget {
  const _ReadingSearchPanel({
    required this.controller,
    required this.queryNotifier,
    required this.hitsNotifier,
    required this.onChanged,
    required this.onClear,
    required this.onOpenHit,
  });

  final TextEditingController controller;
  final ValueNotifier<String> queryNotifier;
  final ValueNotifier<List<PersonalSearchHit>> hitsNotifier;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;
  final ValueChanged<PersonalSearchHit> onOpenHit;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: t.surface,
        border: Border(
          bottom: BorderSide(color: t.hairline, width: t.borderWidth),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: ValueListenableBuilder<String>(
          valueListenable: queryNotifier,
          builder: (BuildContext context, String query, _) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  key: const Key('reading-search-input'),
                  controller: controller,
                  onChanged: onChanged,
                  decoration: InputDecoration(
                    hintText: ReadingS.searchHint,
                    isDense: true,
                    prefixIcon: Icon(Icons.search, size: 18, color: t.inkSoft),
                    suffixIcon: query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: ReadingS.clearSearch,
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: onClear,
                          ),
                  ),
                ),
                if (query.isNotEmpty)
                  ValueListenableBuilder<List<PersonalSearchHit>>(
                    valueListenable: hitsNotifier,
                    builder: (
                      BuildContext context,
                      List<PersonalSearchHit> hits,
                      _,
                    ) {
                      if (hits.isEmpty) {
                        return Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: Text(
                            ReadingS.emptySearchResult,
                            style: TextStyle(
                              fontSize: t.metaSize + 1,
                              color: t.inkSoft,
                            ),
                          ),
                        );
                      }
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const SizedBox(height: 10),
                          Text(
                            ReadingS.searchResultCount(hits.length),
                            style: TextStyle(
                              fontSize: t.metaSize,
                              color: t.inkFaint,
                            ),
                          ),
                          const SizedBox(height: 6),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 190),
                            child: ListView.separated(
                              shrinkWrap: true,
                              itemCount: hits.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(height: 4),
                              itemBuilder: (BuildContext context, int index) {
                                final PersonalSearchHit hit = hits[index];
                                final bool isNote = hit.sourceType ==
                                    ReadingService.noteSourceType;
                                return RepaintBoundary(
                                  child: InkWell(
                                    borderRadius:
                                        BorderRadius.circular(t.radiusS),
                                    onTap: () => onOpenHit(hit),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 7,
                                      ),
                                      child: Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          StatusPill(
                                            label: isNote
                                                ? ReadingS.searchHitNoteBadge
                                                : ReadingS.searchHitDocBadge,
                                            tone: isNote
                                                ? StatusTone.neutral
                                                : StatusTone.accent,
                                            showDot: false,
                                          ),
                                          const SizedBox(width: 10),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: <Widget>[
                                                Text(
                                                  hit.title,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: t.bodySize - 1,
                                                    fontWeight: t.strongWeight,
                                                    color: t.ink,
                                                  ),
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  hit.snippet,
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: t.metaSize + 1,
                                                    color: t.inkSoft,
                                                  ),
                                                ),
                                              ],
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
                      );
                    },
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _HandoutDraft {
  const _HandoutDraft({
    required this.title,
    required this.courseTag,
    required this.body,
  });

  final String title;
  final String courseTag;
  final String body;
}

class _AddHandoutDialog extends StatefulWidget {
  const _AddHandoutDialog();

  @override
  State<_AddHandoutDialog> createState() => _AddHandoutDialogState();
}

class _AddHandoutDialogState extends State<_AddHandoutDialog> {
  final TextEditingController _titleController = TextEditingController();
  final TextEditingController _courseController = TextEditingController();
  final TextEditingController _bodyController = TextEditingController();
  String? _validationError;

  @override
  void dispose() {
    _titleController.dispose();
    _courseController.dispose();
    _bodyController.dispose();
    super.dispose();
  }

  void _submit() {
    final String title = _titleController.text.trim();
    final String body = _bodyController.text.trim();
    if (title.isEmpty || body.isEmpty) {
      setState(() => _validationError = ReadingS.validationRequired);
      return;
    }
    Navigator.of(context).pop(
      _HandoutDraft(
        title: title,
        courseTag: _courseController.text.trim(),
        body: body,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return AlertDialog(
      title: const Text(ReadingS.addHandout),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                key: const Key('handout-title-input'),
                controller: _titleController,
                decoration: const InputDecoration(
                  labelText: ReadingS.fieldTitle,
                  hintText: ReadingS.fieldTitleHint,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('handout-course-input'),
                controller: _courseController,
                decoration: const InputDecoration(
                  labelText: ReadingS.fieldCourse,
                  hintText: ReadingS.fieldCourseHint,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('handout-body-input'),
                controller: _bodyController,
                minLines: 6,
                maxLines: 12,
                decoration: const InputDecoration(
                  labelText: ReadingS.fieldBody,
                  hintText: ReadingS.fieldBodyHint,
                  alignLabelWithHint: true,
                ),
              ),
              if (_validationError != null) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  _validationError!,
                  style: TextStyle(
                    fontSize: t.metaSize + 1,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text(ReadingS.cancel),
        ),
        FilledButton(
          key: const Key('handout-save-btn'),
          onPressed: _submit,
          child: const Text(ReadingS.save),
        ),
      ],
    );
  }
}

class _MobileNotesSheet extends StatefulWidget {
  const _MobileNotesSheet({
    required this.sectionHeading,
    required this.annotations,
    required this.onAdd,
    required this.onDelete,
    required this.loadAnnotations,
  });

  final String sectionHeading;
  final List<ReadingAnnotation> annotations;
  final void Function(String note, String quote) onAdd;
  final void Function(int annotationId) onDelete;
  final List<ReadingAnnotation> Function() loadAnnotations;

  @override
  State<_MobileNotesSheet> createState() => _MobileNotesSheetState();
}

class _MobileNotesSheetState extends State<_MobileNotesSheet> {
  final TextEditingController _noteController = TextEditingController();
  late List<ReadingAnnotation> _items;
  String? _error;

  @override
  void initState() {
    super.initState();
    _items = widget.annotations;
  }

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  void _saveNote() {
    final String text = _noteController.text.trim();
    if (text.isEmpty) {
      setState(() => _error = ReadingS.validationNoteRequired);
      return;
    }
    widget.onAdd(text, '');
    _noteController.clear();
    setState(() {
      _error = null;
      _items = widget.loadAnnotations();
    });
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        18,
        10,
        18,
        MediaQuery.of(context).viewInsets.bottom + 18,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Center(
            child: Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: t.hairline,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '${ReadingS.quickNoteSheetTitle} · ${widget.sectionHeading}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: t.bodySize + 1.5,
                    fontWeight: t.titleWeight,
                    color: t.ink,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              StatusPill(
                label: ReadingS.noteCount(_items.length),
                tone: StatusTone.neutral,
                showDot: false,
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('mobile-note-input'),
                  controller: _noteController,
                  decoration: const InputDecoration(
                    hintText: ReadingS.fieldNoteHint,
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const Key('mobile-note-save'),
                onPressed: _saveNote,
                child: const Text(ReadingS.save),
              ),
            ],
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              _error!,
              style: TextStyle(
                fontSize: t.metaSize + 1,
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ],
          const SizedBox(height: 14),
          if (_items.isEmpty)
            const EmptyStateView(
              icon: Icons.edit_note_outlined,
              title: ReadingS.emptyNotesTitle,
              subtitle: ReadingS.emptyNotes,
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: _items.length,
                separatorBuilder: (_, __) => const SizedBox(height: 8),
                itemBuilder: (BuildContext context, int index) {
                  final ReadingAnnotation item = _items[index];
                  return RepaintBoundary(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: t.canvas,
                        borderRadius: BorderRadius.circular(t.radiusS),
                        border: Border.all(
                          color: t.hairline,
                          width: t.borderWidth,
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                item.note,
                                style: TextStyle(
                                  fontSize: t.bodySize,
                                  height: t.bodyHeight,
                                  color: t.ink,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: ReadingS.deleteNote,
                              icon: Icon(
                                Icons.close,
                                size: 15,
                                color: t.inkFaint,
                              ),
                              constraints: const BoxConstraints.tightFor(
                                width: 28,
                                height: 28,
                              ),
                              padding: EdgeInsets.zero,
                              onPressed: () {
                                widget.onDelete(item.id);
                                setState(
                                  () => _items = widget.loadAnnotations(),
                                );
                              },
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
}
