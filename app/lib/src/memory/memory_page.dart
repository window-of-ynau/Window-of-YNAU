// 记忆管理页（W7）：列表 / 新增 / 编辑 / 删除 + 到期过滤 + 三标签学习记忆与商业知识包中心。
//
// 纯本地能力（ADR-19 原则 1）：不联网、不上云、不显示任何"同步"字样。

import 'dart:io';

import 'package:flutter/material.dart';

import '../core/app_paths.dart';
import '../core/db/personal_database.dart';
import '../core/kb/kb_engine.dart';
import '../core/memory/learner_memory_engine.dart';
import '../core/memory_service.dart';
import '../core/secrets/secure_secret_backend.dart';
import '../l10n/memory_kb_strings.dart';
import '../theme/yunong_tokens.dart';
import '../ui/workbench_chrome.dart';
import 'kb_pack_panel.dart';
import 'learner_profile_panel.dart';

/// 记忆管理页（Tab 0: 记忆条目 / Tab 1: 学习画像 / Tab 2: 商业知识包）。
class MemoryPage extends StatefulWidget {
  const MemoryPage({
    super.key,
    this.service,
    this.learnerEngine,
    this.kbController,
    this.initialTab = 0,
    this.statusLeading,
    this.statusTrailing,
    this.embedded = false,
  });

  final MemoryService? service;
  final LearnerMemoryEngine? learnerEngine;
  final KbPackController? kbController;
  final int initialTab;
  final Widget? statusLeading;
  final Widget? statusTrailing;
  final bool embedded;

  @override
  State<MemoryPage> createState() => _MemoryPageState();
}

class _MemoryPageState extends State<MemoryPage> {
  late final MemoryService _service = widget.service ?? MemoryService();
  late int _activeTab;

  List<MemoryEntry> _entries = const <MemoryEntry>[];
  bool _loading = true;
  bool _hideExpired = true;
  MemoryKind? _kindFilter;
  String? _error;

  LearnerMemoryEngine? _resolvedLearnerEngine;
  bool _learnerInitAttempted = false;

  KbPackController? _resolvedKbController;
  KbPackEngine? _ownedKbEngine;
  bool _ownsKbController = false;
  bool _kbInitAttempted = false;

  @override
  void initState() {
    super.initState();
    _activeTab = widget.initialTab.clamp(0, 2);
    _reload();
  }

  @override
  void didUpdateWidget(covariant MemoryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.learnerEngine != widget.learnerEngine) {
      _resolvedLearnerEngine = widget.learnerEngine;
      _learnerInitAttempted = widget.learnerEngine != null;
    }
    if (oldWidget.kbController != widget.kbController) {
      if (_ownsKbController) {
        _resolvedKbController?.dispose();
        _ownedKbEngine?.dispose();
        _ownsKbController = false;
        _ownedKbEngine = null;
      }
      _resolvedKbController = widget.kbController;
      _kbInitAttempted = widget.kbController != null;
    }
  }

  @override
  void dispose() {
    if (_ownsKbController) {
      _resolvedKbController?.dispose();
      _ownedKbEngine?.dispose();
    }
    super.dispose();
  }

  LearnerMemoryEngine? _ensureLearnerEngine() {
    if (widget.learnerEngine != null) {
      return widget.learnerEngine;
    }
    if (_learnerInitAttempted) {
      return _resolvedLearnerEngine;
    }
    _learnerInitAttempted = true;
    try {
      final PersonalDatabase db =
          PersonalDatabasePool.open(AppPaths.databasePath);
      _resolvedLearnerEngine = LearnerMemoryEngine(db);
    } on Object {
      _resolvedLearnerEngine = null;
    }
    return _resolvedLearnerEngine;
  }

  KbPackController? _ensureKbController() {
    if (widget.kbController != null) {
      return widget.kbController;
    }
    if (_kbInitAttempted) {
      return _resolvedKbController;
    }
    _kbInitAttempted = true;
    try {
      final PersonalDatabase db =
          PersonalDatabasePool.open(AppPaths.databasePath);
      final String kbDir =
          '${AppPaths.dataDir}${Platform.pathSeparator}kb_packs';
      final KbPackEngine engine = KbPackEngine(
        personalDb: db,
        secureStorage: FlutterSecureStorageClient(),
        kbDir: kbDir,
      );
      _ownedKbEngine = engine;
      _resolvedKbController = KbPackController(engine: engine);
      _ownsKbController = true;
    } on Object {
      _resolvedKbController = null;
      _ownedKbEngine = null;
      _ownsKbController = false;
    }
    return _resolvedKbController;
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final entries = await _service.list(kind: _kindFilter, hideExpired: _hideExpired);
      if (mounted) {
        setState(() => _entries = entries);
      }
    } on MemoryException catch (failure) {
      if (mounted) {
        setState(() => _error = failure.userHint);
      }
    } on Object {
      // 核心库不可用（测试环境等）：显示空态而不是崩
      if (mounted) {
        setState(() => _entries = const <MemoryEntry>[]);
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _edit({MemoryEntry? entry}) async {
    final draft = await showDialog<_MemoryDraft>(
      context: context,
      builder: (BuildContext context) => _MemoryEditDialog(entry: entry),
    );
    if (draft == null) {
      return;
    }
    try {
      await _service.save(
        entry: entry,
        kind: draft.kind,
        title: draft.title,
        content: draft.content,
      );
      await _reload();
    } on MemoryException catch (failure) {
      if (mounted) {
        setState(() => _error = failure.userHint);
      }
    }
  }

  Future<void> _delete(MemoryEntry entry) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('删除这条记忆？'),
        content: Text(entry.displayTitle),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('删除')),
        ],
      ),
    );
    if (confirmed != true) {
      return;
    }
    try {
      await _service.delete(entry);
      await _reload();
    } on MemoryException catch (failure) {
      if (mounted) {
        setState(() => _error = failure.userHint);
      }
    }
  }

  Widget _buildMemoryListTab(ThemeData theme, YunongTokens tokens) {
    return CenteredContentColumn(
      maxWidth: 880,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SurfaceSection(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Wrap(
              spacing: 16,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                DropdownButtonHideUnderline(
                  child: DropdownButton<MemoryKind?>(
                    value: _kindFilter,
                    isDense: true,
                    dropdownColor: tokens.surface,
                    hint: const Text('全部种类'),
                    items: <DropdownMenuItem<MemoryKind?>>[
                      const DropdownMenuItem<MemoryKind?>(
                        value: null,
                        child: Text('全部种类'),
                      ),
                      for (final kind in MemoryKind.values)
                        DropdownMenuItem<MemoryKind?>(
                          value: kind,
                          child: Text(kind.label),
                        ),
                    ],
                    onChanged: (MemoryKind? value) {
                      setState(() => _kindFilter = value);
                      _reload();
                    },
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '隐藏已到期',
                      style: TextStyle(
                        color: tokens.inkSoft,
                        fontSize: tokens.bodySize - 1,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Switch(
                      value: _hideExpired,
                      onChanged: (bool value) {
                        setState(() => _hideExpired = value);
                        _reload();
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                _error!,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.error),
              ),
            ),
          const SizedBox(height: 12),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : _entries.isEmpty
                    ? _EmptyState(onAdd: () => _edit())
                    : Material(
                        color: tokens.surface,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(tokens.radiusM),
                          side: BorderSide(
                            color: tokens.hairline,
                            width: tokens.borderWidth,
                          ),
                        ),
                        child: ListView.separated(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          itemCount: _entries.length,
                          separatorBuilder: (BuildContext context, int index) =>
                              Divider(height: 1, color: tokens.hairline),
                          itemBuilder: (BuildContext context, int index) {
                            final entry = _entries[index];
                            return RepaintBoundary(
                              child: ListTile(
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 6,
                                ),
                                title: Row(
                                  children: <Widget>[
                                    StatusPill(
                                      label: entry.kind.label,
                                      tone: StatusTone.neutral,
                                      showDot: false,
                                    ),
                                    if (entry.expired) ...<Widget>[
                                      const SizedBox(width: 6),
                                      const StatusPill(
                                        label: '已到期',
                                        tone: StatusTone.warning,
                                        showDot: false,
                                      ),
                                    ],
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Text(
                                        entry.displayTitle,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: tokens.ink,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                subtitle: Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: Text(
                                    entry.preview,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(color: tokens.inkSoft),
                                  ),
                                ),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: <Widget>[
                                    IconButton(
                                      tooltip: '编辑',
                                      onPressed: () => _edit(entry: entry),
                                      icon: Icon(
                                        Icons.edit_outlined,
                                        size: 19,
                                        color: tokens.inkSoft,
                                      ),
                                    ),
                                    IconButton(
                                      tooltip: '删除',
                                      onPressed: () => _delete(entry),
                                      icon: Icon(
                                        Icons.delete_outline,
                                        size: 19,
                                        color: tokens.inkSoft,
                                      ),
                                    ),
                                  ],
                                ),
                                onTap: () => _edit(entry: entry),
                              ),
                            );
                          },
                        ),
                      ),
          ),
        ],
      ),
    );
  }

  Widget _buildLearnerProfileTab() {
    final LearnerMemoryEngine? engine = _ensureLearnerEngine();
    if (engine == null) {
      return const EmptyStateView(
        icon: Icons.person_off_outlined,
        title: MemoryHubS.unavailableLearnerProfile,
      );
    }
    return LearnerProfilePanel(engine: engine);
  }

  Widget _buildKbPacksTab() {
    final KbPackController? controller = _ensureKbController();
    if (controller == null) {
      return const EmptyStateView(
        icon: Icons.inventory_2_outlined,
        title: MemoryHubS.unavailableKbPacks,
      );
    }
    return KbPackPanel(controller: controller);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final YunongTokens tokens = context.tokens;
    final Widget? leading = widget.statusLeading ??
        (!widget.embedded && ModalRoute.of(context)?.canPop == true
            ? BackButton(color: tokens.ink)
            : null);

    return Scaffold(
      backgroundColor: tokens.canvas,
      floatingActionButton: _activeTab == 0
          ? FloatingActionButton.extended(
              onPressed: () => _edit(),
              icon: const Icon(Icons.add),
              label: const Text('新增'),
            )
          : null,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            WorkbenchHeader(
              title: '记忆',
              leading: leading,
              center: WorkbenchSegmentedTabs<int>(
                selected: _activeTab,
                onSelected: (int next) {
                  if (_activeTab != next) {
                    setState(() => _activeTab = next);
                  }
                },
                items: const <SegmentedTabItem<int>>[
                  SegmentedTabItem<int>(
                    value: 0,
                    label: MemoryHubS.tabMemory,
                    icon: Icons.notes_outlined,
                    itemKey: Key('memory_tab_items'),
                  ),
                  SegmentedTabItem<int>(
                    value: 1,
                    label: MemoryHubS.tabLearnerProfile,
                    icon: Icons.person_outline,
                    itemKey: Key('memory_tab_profile'),
                  ),
                  SegmentedTabItem<int>(
                    value: 2,
                    label: MemoryHubS.tabKbPacks,
                    icon: Icons.inventory_2_outlined,
                    itemKey: Key('memory_tab_kb'),
                  ),
                ],
              ),
              actions: <Widget>[
                if (_activeTab == 0)
                  IconButton(
                    tooltip: '新增记忆',
                    onPressed: () => _edit(),
                    icon: Icon(Icons.add, color: tokens.inkSoft),
                  ),
              ],
              trailing: widget.statusTrailing,
            ),
            Expanded(
              child: switch (_activeTab) {
                1 => _buildLearnerProfileTab(),
                2 => _buildKbPacksTab(),
                _ => _buildMemoryListTab(theme, tokens),
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 空态：告诉用户这是**本机**记忆，不是云同步。
class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onAdd});

  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    return EmptyStateView(
      icon: Icons.memory,
      title: '还没有记忆',
      subtitle: '记下的内容只存在这台设备上，不会上传',
      action: FilledButton.icon(
        onPressed: onAdd,
        icon: const Icon(Icons.add, size: 18),
        label: const Text('新增一条'),
      ),
    );
  }
}

class _MemoryDraft {
  const _MemoryDraft({required this.kind, required this.title, required this.content});

  final MemoryKind kind;
  final String title;
  final String content;
}

class _MemoryEditDialog extends StatefulWidget {
  const _MemoryEditDialog({this.entry});

  final MemoryEntry? entry;

  @override
  State<_MemoryEditDialog> createState() => _MemoryEditDialogState();
}

class _MemoryEditDialogState extends State<_MemoryEditDialog> {
  late final TextEditingController _title =
      TextEditingController(text: widget.entry?.title ?? '');
  late final TextEditingController _content =
      TextEditingController(text: widget.entry?.content ?? '');
  late MemoryKind _kind = widget.entry?.kind ?? MemoryKind.note;

  @override
  void dispose() {
    _title.dispose();
    _content.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.entry == null ? '新增记忆' : '编辑记忆'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            DropdownButtonFormField<MemoryKind>(
              initialValue: _kind,
              decoration: const InputDecoration(labelText: '种类'),
              items: <DropdownMenuItem<MemoryKind>>[
                for (final kind in MemoryKind.values)
                  DropdownMenuItem<MemoryKind>(value: kind, child: Text(kind.label)),
              ],
              onChanged: (MemoryKind? value) => setState(() => _kind = value ?? _kind),
            ),
            TextField(
              controller: _title,
              decoration: const InputDecoration(labelText: '标题（可留空）'),
            ),
            TextField(
              controller: _content,
              minLines: 4,
              maxLines: 10,
              decoration: const InputDecoration(labelText: '内容'),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(
          onPressed: () {
            final content = _content.text.trim();
            if (content.isEmpty) {
              return;
            }
            Navigator.of(context).pop(_MemoryDraft(
              kind: _kind,
              title: _title.text.trim(),
              content: content,
            ));
          },
          child: const Text('保存'),
        ),
      ],
    );
  }
}
