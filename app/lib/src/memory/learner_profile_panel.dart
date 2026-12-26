// L1 / L2 / L3 Learner Profile & Memory Management Panel.
//
// Displays:
// - Editable L3 Learner Profile fields (major, focus_courses, study_style,
//   citation_preference) + deterministic "Consolidate from L2" action
// - Filterable L2 memory items across all 6 learner kinds with quick add,
//   delete, and visual confidence indicators
// - Collapsible L1 recent learner activity events
//
// Uses `context.tokens` exclusively for light/dark theme fidelity and
// `LearnerMemoryS` for all user-visible zh-CN copy.

import 'dart:convert';

import 'package:flutter/material.dart';

import '../core/db/personal_database.dart';
import '../core/memory/learner_memory_engine.dart';
import '../l10n/memory_kb_strings.dart';
import '../theme/yunong_tokens.dart';

/// Stateful panel exposing L3 learner profile, L2 typed items, and L1 events.
class LearnerProfilePanel extends StatefulWidget {
  const LearnerProfilePanel({
    super.key,
    required this.engine,
    this.onChanged,
  });

  final LearnerMemoryEngine engine;
  final VoidCallback? onChanged;

  @override
  State<LearnerProfilePanel> createState() => _LearnerProfilePanelState();
}

class _LearnerProfilePanelState extends State<LearnerProfilePanel> {
  final TextEditingController _majorCtrl = TextEditingController();
  final TextEditingController _focusCoursesCtrl = TextEditingController();
  final TextEditingController _studyStyleCtrl = TextEditingController();
  final TextEditingController _citationCtrl = TextEditingController();

  Map<String, String> _profile = const <String, String>{};
  List<MemoryItemRecord> _items = const <MemoryItemRecord>[];
  List<LearnerMemoryEvent> _events = const <LearnerMemoryEvent>[];
  String? _selectedKind; // null == all
  bool _eventsExpanded = false;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    _loadAll(syncControllers: true);
  }

  @override
  void didUpdateWidget(covariant LearnerProfilePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.engine != widget.engine) {
      _loadAll(syncControllers: true);
    }
  }

  @override
  void dispose() {
    _majorCtrl.dispose();
    _focusCoursesCtrl.dispose();
    _studyStyleCtrl.dispose();
    _citationCtrl.dispose();
    super.dispose();
  }

  void _loadAll({bool syncControllers = false}) {
    final Map<String, String> profile = widget.engine.getProfile();
    final List<MemoryItemRecord> items =
        widget.engine.listItems(kind: _selectedKind, limit: 200);
    final List<LearnerMemoryEvent> events =
        widget.engine.listRecentEvents(limit: 40);

    if (syncControllers) {
      _majorCtrl.text = profile[LearnerProfileKeys.major] ?? '';
      _focusCoursesCtrl.text = profile[LearnerProfileKeys.focusCourses] ?? '';
      _studyStyleCtrl.text = profile[LearnerProfileKeys.studyStyle] ?? '';
      _citationCtrl.text = profile[LearnerProfileKeys.citationPreference] ?? '';
    }

    setState(() {
      _profile = profile;
      _items = items;
      _events = events;
    });
  }

  void _saveProfile() {
    widget.engine.setProfileField(LearnerProfileKeys.major, _majorCtrl.text);
    widget.engine.setProfileField(
      LearnerProfileKeys.focusCourses,
      _focusCoursesCtrl.text,
    );
    widget.engine.setProfileField(
      LearnerProfileKeys.studyStyle,
      _studyStyleCtrl.text,
    );
    widget.engine.setProfileField(
      LearnerProfileKeys.citationPreference,
      _citationCtrl.text,
    );
    _statusMessage = LearnerMemoryS.profileSaved;
    _loadAll(syncControllers: false);
    widget.onChanged?.call();
  }

  void _consolidateFromL2() {
    final ProfileConsolidationResult res = widget.engine.consolidateProfile();
    _statusMessage =
        LearnerMemoryS.profileConsolidated(res.totalConsolidatedItems);
    _loadAll(syncControllers: false);
    widget.onChanged?.call();
  }

  Future<void> _openAddItemDialog() async {
    final _L2ItemDraft? draft = await showDialog<_L2ItemDraft>(
      context: context,
      builder: (BuildContext context) => _AddLearnerItemDialog(
        initialKind: _selectedKind ?? LearnerMemoryKinds.fact,
      ),
    );
    if (draft == null) {
      return;
    }
    widget.engine.saveItem(
      kind: draft.kind,
      title: draft.title,
      content: draft.content,
      tags: draft.tags,
      confidence: draft.confidence,
    );
    _loadAll(syncControllers: false);
    widget.onChanged?.call();
  }

  void _deleteItem(MemoryItemRecord item) {
    widget.engine.deleteItem(item.id);
    _loadAll(syncControllers: false);
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        _buildProfileSection(tokens),
        const SizedBox(height: 16),
        _buildL2Section(tokens),
        const SizedBox(height: 16),
        _buildL1Section(tokens),
      ],
    );
  }

  Widget _buildProfileSection(YunongTokens tokens) {
    final List<MapEntry<String, String>> consolidatedEntries =
        <MapEntry<String, String>>[
      MapEntry<String, String>(
        LearnerMemoryS.consolidatedWeakTopics,
        _profile[LearnerProfileKeys.weakTopics] ?? '',
      ),
      MapEntry<String, String>(
        LearnerMemoryS.consolidatedMasteredTopics,
        _profile[LearnerProfileKeys.masteredTopics] ?? '',
      ),
      MapEntry<String, String>(
        LearnerMemoryS.consolidatedPreferences,
        _profile[LearnerProfileKeys.learningPreferences] ?? '',
      ),
      MapEntry<String, String>(
        LearnerMemoryS.consolidatedGoals,
        _profile[LearnerProfileKeys.activeGoals] ?? '',
      ),
    ].where((MapEntry<String, String> e) => e.value.trim().isNotEmpty).toList();

    return _PanelCard(
      tokens: tokens,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            LearnerMemoryS.sectionProfileTitle,
            style: TextStyle(
              fontSize: tokens.titleSize - 2,
              fontWeight: tokens.titleWeight,
              color: tokens.ink,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            LearnerMemoryS.sectionProfileSubtitle,
            style: TextStyle(
              fontSize: tokens.metaSize + 1,
              color: tokens.inkSoft,
            ),
          ),
          const SizedBox(height: 14),
          _buildProfileField(
            tokens: tokens,
            fieldKey: const Key('profile_field_major'),
            controller: _majorCtrl,
            label: LearnerMemoryS.fieldMajor,
            hint: LearnerMemoryS.fieldMajorHint,
          ),
          const SizedBox(height: 10),
          _buildProfileField(
            tokens: tokens,
            fieldKey: const Key('profile_field_focus_courses'),
            controller: _focusCoursesCtrl,
            label: LearnerMemoryS.fieldFocusCourses,
            hint: LearnerMemoryS.fieldFocusCoursesHint,
          ),
          const SizedBox(height: 10),
          _buildProfileField(
            tokens: tokens,
            fieldKey: const Key('profile_field_study_style'),
            controller: _studyStyleCtrl,
            label: LearnerMemoryS.fieldStudyStyle,
            hint: LearnerMemoryS.fieldStudyStyleHint,
          ),
          const SizedBox(height: 10),
          _buildProfileField(
            tokens: tokens,
            fieldKey: const Key('profile_field_citation_preference'),
            controller: _citationCtrl,
            label: LearnerMemoryS.fieldCitationPreference,
            hint: LearnerMemoryS.fieldCitationPreferenceHint,
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: <Widget>[
              FilledButton(
                key: const Key('profile_save_button'),
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.ctaBg,
                  foregroundColor: tokens.ctaFg,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                  ),
                ),
                onPressed: _saveProfile,
                child: const Text(LearnerMemoryS.saveProfile),
              ),
              OutlinedButton.icon(
                key: const Key('profile_consolidate_button'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.ink,
                  side: BorderSide(color: tokens.controlBorder),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                  ),
                ),
                onPressed: _consolidateFromL2,
                icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                label: const Text(LearnerMemoryS.consolidateFromL2),
              ),
            ],
          ),
          if (_statusMessage != null) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: tokens.accentWash,
                borderRadius: BorderRadius.circular(tokens.radiusS),
                border: Border.all(
                  color: tokens.hairline,
                  width: tokens.borderWidth,
                ),
              ),
              child: Text(
                _statusMessage!,
                style: TextStyle(
                  fontSize: tokens.bodySize - 1,
                  color: tokens.ink,
                ),
              ),
            ),
          ],
          if (consolidatedEntries.isNotEmpty) ...<Widget>[
            const SizedBox(height: 14),
            Divider(height: 1, color: tokens.hairline),
            const SizedBox(height: 12),
            Text(
              LearnerMemoryS.consolidatedSummaryTitle,
              style: TextStyle(
                fontSize: tokens.metaSize + 1,
                fontWeight: tokens.strongWeight,
                color: tokens.inkSoft,
              ),
            ),
            const SizedBox(height: 8),
            for (final MapEntry<String, String> entry
                in consolidatedEntries) ...<Widget>[
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: 88,
                      child: Text(
                        entry.key,
                        style: TextStyle(
                          fontSize: tokens.metaSize + 1,
                          color: tokens.inkSoft,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        entry.value,
                        style: TextStyle(
                          fontSize: tokens.bodySize - 1,
                          color: tokens.bodyText,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildProfileField({
    required YunongTokens tokens,
    required Key fieldKey,
    required TextEditingController controller,
    required String label,
    required String hint,
  }) {
    return TextField(
      key: fieldKey,
      controller: controller,
      style: TextStyle(color: tokens.ink, fontSize: tokens.bodySize),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: TextStyle(color: tokens.inkSoft),
        hintText: hint,
        hintStyle: TextStyle(color: tokens.inkFaint),
        isDense: true,
        filled: true,
        fillColor: tokens.canvas,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(tokens.radiusS),
          borderSide: BorderSide(color: tokens.controlBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(tokens.radiusS),
          borderSide: BorderSide(color: tokens.focusRing),
        ),
      ),
    );
  }

  Widget _buildL2Section(YunongTokens tokens) {
    return _PanelCard(
      tokens: tokens,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Row(
                  children: <Widget>[
                    Text(
                      LearnerMemoryS.sectionL2Title,
                      style: TextStyle(
                        fontSize: tokens.titleSize - 2,
                        fontWeight: tokens.titleWeight,
                        color: tokens.ink,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      LearnerMemoryS.itemsCountLabel(_items.length),
                      style: TextStyle(
                        fontSize: tokens.metaSize,
                        color: tokens.inkSoft,
                      ),
                    ),
                  ],
                ),
              ),
              FilledButton.icon(
                key: const Key('l2_add_button'),
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.ctaBg,
                  foregroundColor: tokens.ctaFg,
                  visualDensity: VisualDensity.compact,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                  ),
                ),
                onPressed: _openAddItemDialog,
                icon: const Icon(Icons.add, size: 16),
                label: const Text(LearnerMemoryS.addItem),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              _buildFilterChip(tokens, null, LearnerMemoryS.kindAll),
              for (final String kind in LearnerMemoryKinds.all)
                _buildFilterChip(tokens, kind, LearnerMemoryS.kindLabel(kind)),
            ],
          ),
          const SizedBox(height: 12),
          if (_items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                LearnerMemoryS.emptyL2,
                style: TextStyle(
                  color: tokens.inkSoft,
                  fontSize: tokens.bodySize,
                ),
              ),
            )
          else
            Column(
              children: <Widget>[
                for (int i = 0; i < _items.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(height: 8),
                  _buildL2ItemCard(tokens, _items[i]),
                ],
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildFilterChip(YunongTokens tokens, String? kind, String label) {
    final bool selected = _selectedKind == kind;
    return ChoiceChip(
      key: Key(kind == null ? 'l2_filter_all' : 'l2_filter_$kind'),
      label: Text(
        label,
        style: TextStyle(
          fontSize: tokens.metaSize + 1,
          color: selected ? tokens.onAccent : tokens.ink,
        ),
      ),
      selected: selected,
      selectedColor: tokens.accent,
      backgroundColor: tokens.surfaceAlt,
      side: BorderSide(
        color: selected ? tokens.accent : tokens.hairline,
        width: tokens.borderWidth,
      ),
      visualDensity: VisualDensity.compact,
      onSelected: (_) {
        _selectedKind = kind;
        _loadAll(syncControllers: false);
      },
    );
  }

  Widget _buildL2ItemCard(YunongTokens tokens, MemoryItemRecord item) {
    final String titleText =
        item.title.trim().isNotEmpty ? item.title.trim() : LearnerMemoryS.untitled;
    final double conf = item.confidence.clamp(0.0, 1.0);

    return Container(
      key: Key('l2_item_${item.id}'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.canvas,
        borderRadius: BorderRadius.circular(tokens.radiusS),
        border: Border.all(color: tokens.hairline, width: tokens.borderWidth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: tokens.surfaceAlt,
                  borderRadius: BorderRadius.circular(tokens.radiusS),
                  border: Border.all(
                    color: tokens.hairline,
                    width: tokens.borderWidth,
                  ),
                ),
                child: Text(
                  LearnerMemoryS.kindLabel(item.kind),
                  style: TextStyle(
                    fontSize: tokens.metaSize,
                    fontWeight: FontWeight.w600,
                    color: tokens.ink,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  titleText,
                  style: TextStyle(
                    fontSize: tokens.bodySize,
                    fontWeight: tokens.strongWeight,
                    color: tokens.ink,
                  ),
                ),
              ),
              IconButton(
                key: Key('l2_delete_${item.id}'),
                tooltip: LearnerMemoryS.delete,
                visualDensity: VisualDensity.compact,
                onPressed: () => _deleteItem(item),
                icon: Icon(
                  Icons.delete_outline,
                  size: 18,
                  color: tokens.inkSoft,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            item.content,
            style: TextStyle(
              fontSize: tokens.bodySize - 1,
              color: tokens.bodyText,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              Text(
                LearnerMemoryS.confidenceLabel(conf),
                style: TextStyle(
                  fontSize: tokens.metaSize,
                  color: tokens.inkSoft,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: conf,
                    minHeight: 5,
                    backgroundColor: tokens.surfaceAlt,
                    valueColor: AlwaysStoppedAnimation<Color>(tokens.accent),
                  ),
                ),
              ),
              if (item.tags.trim().isNotEmpty) ...<Widget>[
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    item.tags,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: tokens.metaSize,
                      color: tokens.inkFaint,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildL1Section(YunongTokens tokens) {
    return _PanelCard(
      tokens: tokens,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          InkWell(
            key: const Key('l1_events_toggle'),
            borderRadius: BorderRadius.circular(tokens.radiusS),
            onTap: () => setState(() => _eventsExpanded = !_eventsExpanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      LearnerMemoryS.sectionL1Title,
                      style: TextStyle(
                        fontSize: tokens.titleSize - 2,
                        fontWeight: tokens.titleWeight,
                        color: tokens.ink,
                      ),
                    ),
                  ),
                  Text(
                    LearnerMemoryS.eventsCountLabel(_events.length),
                    style: TextStyle(
                      fontSize: tokens.metaSize,
                      color: tokens.inkSoft,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    _eventsExpanded
                        ? Icons.expand_less
                        : Icons.expand_more,
                    color: tokens.inkSoft,
                  ),
                ],
              ),
            ),
          ),
          if (_eventsExpanded) ...<Widget>[
            const SizedBox(height: 10),
            Divider(height: 1, color: tokens.hairline),
            const SizedBox(height: 10),
            if (_events.isEmpty)
              Text(
                LearnerMemoryS.emptyL1,
                style: TextStyle(
                  color: tokens.inkSoft,
                  fontSize: tokens.bodySize,
                ),
              )
            else
              Column(
                children: <Widget>[
                  for (int i = 0; i < _events.length; i++) ...<Widget>[
                    if (i > 0) Divider(height: 14, color: tokens.hairline),
                    _buildEventRow(tokens, _events[i]),
                  ],
                ],
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildEventRow(YunongTokens tokens, LearnerMemoryEvent event) {
    final String payloadSummary = jsonEncode(event.payload);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: tokens.surfaceAlt,
            borderRadius: BorderRadius.circular(tokens.radiusS),
          ),
          child: Text(
            event.kind,
            style: TextStyle(
              fontSize: tokens.metaSize,
              color: tokens.ink,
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
                payloadSummary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: tokens.metaSize + 1,
                  color: tokens.bodyText,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                event.createdAt,
                style: TextStyle(
                  fontSize: tokens.metaSize,
                  color: tokens.inkFaint,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _PanelCard extends StatelessWidget {
  const _PanelCard({
    required this.tokens,
    required this.child,
  });

  final YunongTokens tokens;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tokens.surface,
        borderRadius: BorderRadius.circular(tokens.radiusM),
        border: Border.all(color: tokens.hairline, width: tokens.borderWidth),
      ),
      child: child,
    );
  }
}

class _L2ItemDraft {
  const _L2ItemDraft({
    required this.kind,
    required this.title,
    required this.content,
    required this.tags,
    required this.confidence,
  });

  final String kind;
  final String title;
  final String content;
  final String tags;
  final double confidence;
}

class _AddLearnerItemDialog extends StatefulWidget {
  const _AddLearnerItemDialog({required this.initialKind});

  final String initialKind;

  @override
  State<_AddLearnerItemDialog> createState() => _AddLearnerItemDialogState();
}

class _AddLearnerItemDialogState extends State<_AddLearnerItemDialog> {
  late String _kind = LearnerMemoryKinds.isValid(widget.initialKind)
      ? widget.initialKind
      : LearnerMemoryKinds.fact;
  final TextEditingController _titleCtrl = TextEditingController();
  final TextEditingController _contentCtrl = TextEditingController();
  final TextEditingController _tagsCtrl = TextEditingController();
  double _confidence = 0.85;

  @override
  void dispose() {
    _titleCtrl.dispose();
    _contentCtrl.dispose();
    _tagsCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    return AlertDialog(
      backgroundColor: tokens.surface,
      title: Text(
        LearnerMemoryS.dialogAddTitle,
        style: TextStyle(color: tokens.ink),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            DropdownButtonFormField<String>(
              key: const Key('l2_dialog_kind'),
              initialValue: _kind,
              decoration: const InputDecoration(
                labelText: LearnerMemoryS.dialogKindLabel,
              ),
              items: <DropdownMenuItem<String>>[
                for (final String k in LearnerMemoryKinds.all)
                  DropdownMenuItem<String>(
                    value: k,
                    child: Text(LearnerMemoryS.kindLabel(k)),
                  ),
              ],
              onChanged: (String? value) {
                if (value != null) {
                  setState(() => _kind = value);
                }
              },
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('l2_dialog_title'),
              controller: _titleCtrl,
              decoration: const InputDecoration(
                labelText: LearnerMemoryS.dialogTitleLabel,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('l2_dialog_content'),
              controller: _contentCtrl,
              minLines: 2,
              maxLines: 5,
              decoration: const InputDecoration(
                labelText: LearnerMemoryS.dialogContentLabel,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('l2_dialog_tags'),
              controller: _tagsCtrl,
              decoration: const InputDecoration(
                labelText: LearnerMemoryS.dialogTagsLabel,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '${LearnerMemoryS.dialogConfidenceLabel}: ${(_confidence * 100).round()}%',
              style: TextStyle(
                fontSize: tokens.metaSize + 1,
                color: tokens.inkSoft,
              ),
            ),
            Slider(
              key: const Key('l2_dialog_confidence'),
              value: _confidence,
              min: 0.1,
              max: 1.0,
              divisions: 9,
              onChanged: (double v) => setState(() => _confidence = v),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text(LearnerMemoryS.cancel),
        ),
        FilledButton(
          key: const Key('l2_dialog_save'),
          onPressed: () {
            final String content = _contentCtrl.text.trim();
            if (content.isEmpty) {
              return;
            }
            Navigator.of(context).pop(
              _L2ItemDraft(
                kind: _kind,
                title: _titleCtrl.text.trim(),
                content: content,
                tags: _tagsCtrl.text.trim(),
                confidence: _confidence,
              ),
            );
          },
          child: const Text(LearnerMemoryS.save),
        ),
      ],
    );
  }
}
