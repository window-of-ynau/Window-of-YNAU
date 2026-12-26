// Companion reading page: adaptive desktop split-pane reader & mobile quick
// handout/note reader. Strictly uses [YunongTokens] (`context.tokens`) and
// localized strings from `l10n/learning_strings.dart`.

import 'package:flutter/material.dart';

import '../../core/db/personal_database.dart';
import '../../l10n/learning_strings.dart';
import '../../theme/yunong_tokens.dart';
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
  });

  final ReadingService service;
  final bool isDesktop;
  final void Function(String promptContext)? onAskAi;
  final Widget? statusLeading;
  final Widget? statusTrailing;

  @override
  State<ReadingPage> createState() => _ReadingPageState();
}

class _ReadingPageState extends State<ReadingPage> {
  static const double _topBarHeight = 44;

  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _inlineNoteController = TextEditingController();
  final TextEditingController _inlineQuoteController = TextEditingController();

  List<ReadingDocument> _documents = const <ReadingDocument>[];
  List<ReadingAnnotation> _annotations = const <ReadingAnnotation>[];
  List<PersonalSearchHit> _searchHits = const <PersonalSearchHit>[];

  int? _selectedDocId;
  int _selectedSectionIndex = 0;
  bool _mobileReadingOpen = false;
  bool _searchVisible = false;
  bool _loading = true;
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
    if (trimmed.isEmpty) {
      setState(() => _searchHits = const <PersonalSearchHit>[]);
      return;
    }
    final List<PersonalSearchHit> hits =
        widget.service.searchDocumentsAndNotes(trimmed);
    setState(() => _searchHits = hits);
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
        setState(() {
          _searchVisible = false;
          _searchController.clear();
          _searchHits = const <PersonalSearchHit>[];
        });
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
    final String sectionHeading = doc.sections.isNotEmpty
        ? doc.sections[_selectedSectionIndex.clamp(0, doc.sections.length - 1)]
            .heading
        : ReadingS.defaultSectionHeading;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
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
    return Material(
      color: t.canvasGradient == null ? t.canvas : Colors.transparent,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            _buildTopBar(context, t),
            Divider(height: t.borderWidth, thickness: t.borderWidth, color: t.hairline),
            if (_searchVisible) _buildSearchPanel(context, t),
            Expanded(child: _buildBody(context, t)),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(BuildContext context, YunongTokens t) {
    final bool showMobileBack = !widget.isDesktop && _mobileReadingOpen;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: SizedBox(
        height: _topBarHeight,
        child: Row(
          children: <Widget>[
            if (showMobileBack)
              IconButton(
                key: const Key('reading-mobile-back'),
                tooltip: ReadingS.backToList,
                icon: const Icon(Icons.arrow_back, size: 20),
                constraints: const BoxConstraints.tightFor(width: 40, height: 40),
                padding: EdgeInsets.zero,
                onPressed: () => setState(() => _mobileReadingOpen = false),
              )
            else if (widget.statusLeading != null) ...<Widget>[
              widget.statusLeading!,
              const SizedBox(width: 6),
            ],
            Expanded(
              child: Text(
                showMobileBack && _selectedDoc != null
                    ? _selectedDoc!.title
                    : ReadingS.pageTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: t.bodySize + 2,
                  fontWeight: t.titleWeight,
                  color: t.ink,
                ),
              ),
            ),
            IconButton(
              key: const Key('reading-search-toggle'),
              tooltip: ReadingS.searchAction,
              icon: Icon(
                _searchVisible ? Icons.close : Icons.search,
                size: 20,
                color: t.inkSoft,
              ),
              constraints: const BoxConstraints.tightFor(width: 40, height: 40),
              padding: EdgeInsets.zero,
              onPressed: () {
                setState(() {
                  _searchVisible = !_searchVisible;
                  if (!_searchVisible) {
                    _searchController.clear();
                    _searchHits = const <PersonalSearchHit>[];
                  }
                });
              },
            ),
            IconButton(
              key: const Key('reading-add-handout'),
              tooltip: ReadingS.addHandout,
              icon: Icon(Icons.add, size: 22, color: t.ink),
              constraints: const BoxConstraints.tightFor(width: 40, height: 40),
              padding: EdgeInsets.zero,
              onPressed: _openAddHandoutDialog,
            ),
            if (widget.statusTrailing != null) ...<Widget>[
              const SizedBox(width: 4),
              widget.statusTrailing!,
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSearchPanel(BuildContext context, YunongTokens t) {
    final String query = _searchController.text.trim();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      decoration: BoxDecoration(
        color: t.surface,
        border: Border(
          bottom: BorderSide(color: t.hairline, width: t.borderWidth),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          TextField(
            key: const Key('reading-search-input'),
            controller: _searchController,
            onChanged: _runSearch,
            decoration: InputDecoration(
              hintText: ReadingS.searchHint,
              prefixIcon: Icon(Icons.search, size: 18, color: t.inkSoft),
              suffixIcon: query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: ReadingS.clearSearch,
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () {
                        _searchController.clear();
                        _runSearch('');
                      },
                    ),
            ),
          ),
          if (query.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            if (_searchHits.isEmpty)
              Text(
                ReadingS.emptySearchResult,
                style: TextStyle(fontSize: t.metaSize + 1, color: t.inkSoft),
              )
            else ...<Widget>[
              Text(
                ReadingS.searchResultCount(_searchHits.length),
                style: TextStyle(fontSize: t.metaSize, color: t.inkFaint),
              ),
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 180),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: _searchHits.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (BuildContext context, int index) {
                    final PersonalSearchHit hit = _searchHits[index];
                    final String badge =
                        hit.sourceType == ReadingService.noteSourceType
                            ? ReadingS.searchHitNoteBadge
                            : ReadingS.searchHitDocBadge;
                    return InkWell(
                      borderRadius: BorderRadius.circular(t.radiusS),
                      onTap: () => _openSearchHit(hit),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: t.accentWash,
                                borderRadius: BorderRadius.circular(t.radiusS),
                              ),
                              child: Text(
                                badge,
                                style: TextStyle(
                                  fontSize: t.metaSize,
                                  color: t.ink,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    hit.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: t.bodySize - 1,
                                      fontWeight: t.strongWeight,
                                      color: t.ink,
                                    ),
                                  ),
                                  Text(
                                    hit.snippet,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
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
                    );
                  },
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context, YunongTokens t) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _error!,
            style: TextStyle(
              color: Theme.of(context).colorScheme.error,
              fontSize: t.bodySize,
            ),
          ),
        ),
      );
    }
    if (_documents.isEmpty) {
      return _buildEmptyState(context, t);
    }

    if (widget.isDesktop) {
      return _buildDesktopSplit(context, t);
    }
    return _mobileReadingOpen && _selectedDoc != null
        ? _buildMobileReader(context, t, _selectedDoc!)
        : _buildMobileDocList(context, t);
  }

  Widget _buildEmptyState(BuildContext context, YunongTokens t) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.menu_book_outlined, size: 40, color: t.inkFaint),
              const SizedBox(height: 16),
              Text(
                ReadingS.emptyDocumentsTitle,
                style: TextStyle(
                  fontSize: t.titleSize,
                  fontWeight: t.titleWeight,
                  color: t.ink,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                ReadingS.emptyDocumentsBody,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: t.bodySize,
                  height: t.bodyHeight,
                  color: t.inkSoft,
                ),
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                key: const Key('reading-empty-add'),
                onPressed: _openAddHandoutDialog,
                icon: const Icon(Icons.add, size: 18),
                label: const Text(ReadingS.addHandout),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDesktopSplit(BuildContext context, YunongTokens t) {
    final ReadingDocument? doc = _selectedDoc;
    return Row(
      key: const Key('reading-desktop-split'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(
          width: 280,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: t.surface,
              border: Border(
                right: BorderSide(color: t.hairline, width: t.borderWidth),
              ),
            ),
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
              children: <Widget>[
                _sectionLabel(t, ReadingS.documentsHeader),
                const SizedBox(height: 8),
                for (final ReadingDocument item in _documents)
                  _buildDocumentTile(
                    context,
                    t,
                    item,
                    selected: item.id == _selectedDocId,
                    onTap: () => _selectDocument(item),
                  ),
                if (doc != null && doc.sections.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 18),
                  Divider(color: t.hairline, height: 1, thickness: t.borderWidth),
                  const SizedBox(height: 14),
                  _sectionLabel(t, ReadingS.outlineHeader),
                  const SizedBox(height: 8),
                  for (final ReadingSection sec in doc.sections)
                    _buildOutlineTile(t, sec),
                ],
              ],
            ),
          ),
        ),
        Expanded(
          child: doc == null
              ? _buildEmptyState(context, t)
              : _buildReaderPane(context, t, doc, showInlineAnnotations: true),
        ),
      ],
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
        return _buildDocumentTile(
          context,
          t,
          doc,
          selected: doc.id == _selectedDocId,
          bordered: true,
          onTap: () => _selectDocument(doc, openMobileReader: true),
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
        if (doc.sections.length > 1)
          SizedBox(
            height: 44,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              itemCount: doc.sections.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (BuildContext context, int index) {
                final ReadingSection sec = doc.sections[index];
                final bool active = index == _selectedSectionIndex;
                return ChoiceChip(
                  label: Text(sec.heading),
                  selected: active,
                  onSelected: (_) =>
                      setState(() => _selectedSectionIndex = index),
                );
              },
            ),
          ),
        Expanded(
          child: _buildReaderPane(context, t, doc, showInlineAnnotations: false),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: t.surface,
            border: Border(
              top: BorderSide(color: t.hairline, width: t.borderWidth),
            ),
          ),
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
                FilledButton.icon(
                  key: const Key('reading-ask-ai-btn'),
                  onPressed: _askAiForCurrentSection,
                  icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                  label: const Text(ReadingS.askAi),
                ),
            ],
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
      child: InkWell(
        borderRadius: BorderRadius.circular(t.radiusS),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          decoration: BoxDecoration(
            color: selected
                ? t.accentWash
                : (bordered ? t.surface : Colors.transparent),
            borderRadius: BorderRadius.circular(t.radiusS),
            border: bordered
                ? Border.all(color: t.hairline, width: t.borderWidth)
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
                        fontSize: t.bodySize,
                        fontWeight: selected ? t.strongWeight : FontWeight.w500,
                        color: t.ink,
                      ),
                    ),
                    const SizedBox(height: 2),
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
                icon: Icon(Icons.delete_outline, size: 18, color: t.inkFaint),
                constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                padding: EdgeInsets.zero,
                onPressed: () => _confirmDeleteDocument(doc),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOutlineTile(YunongTokens t, ReadingSection section) {
    final bool active = section.index == _selectedSectionIndex;
    final double leftIndent =
        section.level <= 1 ? 8 : (section.level == 2 ? 18 : 26);
    return InkWell(
      borderRadius: BorderRadius.circular(t.radiusS),
      onTap: () => setState(() => _selectedSectionIndex = section.index),
      child: Container(
        width: double.infinity,
        padding: EdgeInsets.fromLTRB(leftIndent, 7, 8, 7),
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
            color: active ? t.ink : t.inkSoft,
          ),
        ),
      ),
    );
  }

  Widget _buildReaderPane(
    BuildContext context,
    YunongTokens t,
    ReadingDocument doc, {
    required bool showInlineAnnotations,
  }) {
    final ReadingSection? section = doc.sections.isEmpty
        ? null
        : doc.sections[_selectedSectionIndex.clamp(0, doc.sections.length - 1)];
    final List<String> terms = section != null && section.keyTerms.isNotEmpty
        ? section.keyTerms
        : doc.keyTerms;

    return SingleChildScrollView(
      padding: EdgeInsets.symmetric(
        horizontal: widget.isDesktop ? 28 : 16,
        vertical: 20,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // Header row
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.spaceBetween,
              children: <Widget>[
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (doc.courseTag.isNotEmpty)
                      Text(
                        doc.courseTag,
                        style: TextStyle(
                          fontSize: t.metaSize,
                          letterSpacing: t.metaLetterSpacing,
                          color: t.inkSoft,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    const SizedBox(height: 4),
                    Text(
                      section?.heading ?? doc.title,
                      style: TextStyle(
                        fontSize: t.titleSize + 2,
                        fontWeight: t.titleWeight,
                        fontFamily: t.displayFontFamily,
                        color: t.ink,
                      ),
                    ),
                  ],
                ),
                if (showInlineAnnotations && widget.onAskAi != null)
                  FilledButton.icon(
                    key: const Key('reading-ask-ai-btn'),
                    onPressed: _askAiForCurrentSection,
                    icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                    label: const Text(ReadingS.askAi),
                  ),
              ],
            ),
            if (terms.isNotEmpty) ...<Widget>[
              const SizedBox(height: 16),
              _sectionLabel(t, ReadingS.keyTermsHeader),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  for (final String term in terms)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: t.surface,
                        borderRadius: BorderRadius.circular(t.radiusS),
                        border: Border.all(
                          color: t.hairline,
                          width: t.borderWidth,
                        ),
                      ),
                      child: Text(
                        term,
                        style: TextStyle(
                          fontSize: t.metaSize + 1,
                          color: t.ink,
                        ),
                      ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 20),
            SelectableText(
              section != null && section.content.isNotEmpty
                  ? section.content
                  : doc.body,
              style: TextStyle(
                fontSize: t.bodySize + 0.5,
                height: t.bodyHeight,
                color: t.bodyText,
              ),
            ),
            if (showInlineAnnotations) ...<Widget>[
              const SizedBox(height: 28),
              Divider(color: t.hairline, thickness: t.borderWidth),
              const SizedBox(height: 16),
              _sectionLabel(
                t,
                '${ReadingS.annotationsHeader} · ${ReadingS.noteCount(_annotations.length)}',
              ),
              const SizedBox(height: 12),
              _buildInlineNoteComposer(t),
              const SizedBox(height: 14),
              if (_annotations.isEmpty)
                Text(
                  ReadingS.emptyNotes,
                  style: TextStyle(fontSize: t.bodySize - 1, color: t.inkSoft),
                )
              else
                for (final ReadingAnnotation item in _annotations)
                  _buildAnnotationRow(t, item),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildInlineNoteComposer(YunongTokens t) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        TextField(
          key: const Key('reading-inline-quote-input'),
          controller: _inlineQuoteController,
          decoration: const InputDecoration(
            hintText: ReadingS.fieldQuote,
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
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              key: const Key('reading-inline-note-save'),
              onPressed: () {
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
              },
              child: const Text(ReadingS.addNote),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildAnnotationRow(YunongTokens t, ReadingAnnotation item) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(t.radiusS),
        border: Border.all(color: t.hairline, width: t.borderWidth),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  item.sectionTitle,
                  style: TextStyle(
                    fontSize: t.metaSize,
                    color: t.inkSoft,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (item.quote.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    item.quote,
                    style: TextStyle(
                      fontSize: t.bodySize - 1,
                      fontStyle: FontStyle.italic,
                      color: t.inkSoft,
                    ),
                  ),
                ],
                const SizedBox(height: 4),
                Text(
                  item.note,
                  style: TextStyle(
                    fontSize: t.bodySize,
                    height: t.bodyHeight,
                    color: t.ink,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: ReadingS.deleteNote,
            icon: Icon(Icons.close, size: 16, color: t.inkFaint),
            constraints: const BoxConstraints.tightFor(width: 30, height: 30),
            padding: EdgeInsets.zero,
            onPressed: () => _deleteAnnotation(item.id),
          ),
        ],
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
        16,
        16,
        16,
        MediaQuery.of(context).viewInsets.bottom + 16,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '${ReadingS.quickNoteSheetTitle} · ${widget.sectionHeading}',
            style: TextStyle(
              fontSize: t.bodySize + 2,
              fontWeight: t.titleWeight,
              color: t.ink,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('mobile-note-input'),
                  controller: _noteController,
                  decoration: const InputDecoration(
                    hintText: ReadingS.fieldNoteHint,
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
          const SizedBox(height: 12),
          if (_items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                ReadingS.emptyNotes,
                style: TextStyle(fontSize: t.bodySize - 1, color: t.inkSoft),
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: _items.length,
                separatorBuilder: (_, __) => const SizedBox(height: 8),
                itemBuilder: (BuildContext context, int index) {
                  final ReadingAnnotation item = _items[index];
                  return Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: t.surface,
                      borderRadius: BorderRadius.circular(t.radiusS),
                      border: Border.all(
                        color: t.hairline,
                        width: t.borderWidth,
                      ),
                    ),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            item.note,
                            style: TextStyle(
                              fontSize: t.bodySize,
                              color: t.ink,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: ReadingS.deleteNote,
                          icon: Icon(Icons.close, size: 16, color: t.inkFaint),
                          constraints: const BoxConstraints.tightFor(
                            width: 30,
                            height: 30,
                          ),
                          padding: EdgeInsets.zero,
                          onPressed: () {
                            widget.onDelete(item.id);
                            setState(() => _items = widget.loadAnnotations());
                          },
                        ),
                      ],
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
