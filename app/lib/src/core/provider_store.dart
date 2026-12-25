// 供应商（provider）模型与存储（t115 建立；t125 按官方文档修正模型名）。
//
// # 内置预设的**唯一事实来源**（不要在别处再写一遍模型名）
//
// 来源：DeepSeek 官方 API 文档（模型 & 价格页）
//   - https://api-docs.deepseek.com/
//   - https://api-docs.deepseek.com/quick_start/pricing
// 查阅日期：2026-11（文档 2026-11 版）
//
// 文档明确：
//   - 模型只有两个：`deepseek-flash`（默认推荐）与 `deepseek-v4-pro`；
//   - BASE URL（OpenAI 兼容）：https://api.deepseek.com
//   - BASE URL（Anthropic 兼容）：https://api.deepseek.com/anthropic
//   - 上下文 1M / 最大输出 384K；
//   - 两个模型都支持 Tool Calls、Responses API、Anthropic API；
//   - 思考模式默认开启；
//   - 图像理解：**仅 Flash 支持**，Pro 不支持；
//   - 旧名 `deepseek-v4-flash`、`deepseek-v4-flash-vision-exp` 仍可调用（映射到 Flash）；
//   - **不存在** `deepseek-chat` / `deepseek-reasoner`（本项目早期凭空写的，已移除）。
//
// Key 仍然只存 DPAPI（`SecretService`），这里只存**非敏感元数据**（名称/base_url/模型列表）。
// 迁移：老版本只有一个 `byok_api_key`，它现在就是「默认供应商」的 Key —— 用户不需要重填。

import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../l10n/strings.dart';
import '../theme/file_settings_store.dart';
import '../theme/theme_controller.dart';
import 'model/protocol_adapter.dart';
import 'secret_service.dart';

/// 内置 DeepSeek 预设（值来自上面注释里的官方文档，勿改）。
///
/// | 字段 | 值 | 文档出处 |
/// |---|---|---|
/// | name | DeepSeek | 文档页标题 |
/// | baseUrl | https://api.deepseek.com | 「BASE URL（OpenAI 格式）」 |
/// | models | deepseek-flash / deepseek-v4-pro | 「模型」一节 |
/// | 默认模型 | deepseek-flash | 脚注「模型名请使用 deepseek-flash」 |
/// | 支持工具 | 两者均支持 | 「Tool Calls」 |
/// | 支持图像 | 仅 deepseek-flash | 「图像理解」 |
class DeepSeekPreset {
  const DeepSeekPreset._();

  /// 【t146】合并模型列表：**按名字去重，预设优先**。
  ///
  /// 旧实现是 `[...active.models, ...DeepSeekPreset.models]` 直接拼接 ——
  /// DeepSeek 供应商自带的正是这两个名字，于是每个模型出现两次：
  /// 列表重复 + 两处都显示勾（`option.value == current` 命中两条）。
  static List<String> mergeModelNames({
    required List<String> presets,
    required List<String> custom,
  }) {
    final Set<String> seen = <String>{};
    final List<String> out = <String>[];
    for (final String raw in <String>[...presets, ...custom]) {
      final String name = raw.trim();
      if (name.isEmpty || seen.contains(name)) {
        continue;
      }
      seen.add(name);
      out.add(name);
    }
    return out;
  }

  static const String name = 'DeepSeek';
  static const String baseUrl = 'https://api.deepseek.com';

  /// Anthropic 兼容端点（用户填这个时客户端只需如实传 base_url，协议由 Rust 自动解析）。
  static const String anthropicBaseUrl = 'https://api.deepseek.com/anthropic';

  /// 文档明确存在的两个模型（**不要往里加臆造的名字**）。
  static const List<String> models = <String>['deepseek-flash', 'deepseek-v4-pro'];

  /// 默认模型（文档脚注：模型名请使用 `deepseek-flash`）。
  static const String defaultModel = 'deepseek-flash';

  /// 旧名 → 新名（文档仍兼容调用；我们存新名以免 UI 出现过期值）。
  static const Map<String, String> legacyModels = <String, String>{
    'deepseek-v4-flash': 'deepseek-flash',
    'deepseek-v4-flash-vision-exp': 'deepseek-flash',
    // 本项目早期凭空写的名字（文档中不存在），统一迁到默认模型：
    'deepseek-chat': 'deepseek-flash',
    'deepseek-reasoner': 'deepseek-flash',
  };

  /// 是否 Anthropic 格式端点（仅用于提示，不改变协议选择）。
  static bool isAnthropicEndpoint(String url) => url.trim().endsWith('/anthropic');
}

/// 把旧模型名静默迁到新名；不需要迁移时返回原值（空值回落到默认模型）。
///
/// 返回记录里带 `migratedFrom`，便于诊断显示「已把旧模型名 X 迁移为 deepseek-flash」。
({String model, String? migratedFrom}) migrateModelName(String model) {
  final String trimmed = model.trim();
  final String? next = DeepSeekPreset.legacyModels[trimmed];
  if (next == null) {
    return (model: trimmed.isEmpty ? DeepSeekPreset.defaultModel : trimmed, migratedFrom: null);
  }
  return (model: next, migratedFrom: trimmed);
}

/// 【t168】内置 **Provider 预设**（模板，不是"已配置"）。
///
/// owner 的口径（2026-11 明确纠正）：
/// - 列表显示**显示名**（`displayName`），实际请求体里用 `modelId`；
/// - 两者独立，厂商改名不影响请求；
/// - 显示名**原样保留**（`GPT6.1Sol` / `Claude Sonnet 5.5` / `deepseek-flash`），
///   不做"规范化"（不要变成 gpt-6.1-sol 之类）；
/// - Base URL 走 `shared/url.rs` 的统一规范化（带不带 `/v1` 都能工作，#63）。
class ProviderPreset {
  const ProviderPreset({
    required this.id,
    required this.displayName,
    required this.modelId,
    required this.baseUrl,
  });

  final String id;

  /// 列表里显示的名字（原样保留）。
  final String displayName;

  /// 实际发给 API 的 `model` 字段。
  final String modelId;

  final String baseUrl;

  static const ProviderPreset openai = ProviderPreset(
    id: 'openai',
    displayName: 'GPT6.1Sol',
    modelId: 'GPT6.1Sol',
    baseUrl: 'https://api.openai.com',
  );

  static const ProviderPreset anthropic = ProviderPreset(
    id: 'anthropic',
    displayName: 'Claude Sonnet 5.5',
    modelId: 'Claude Sonnet 5.5',
    baseUrl: 'https://api.anthropic.com',
  );

  static const ProviderPreset deepseek = ProviderPreset(
    id: 'deepseek',
    displayName: 'deepseek-flash',
    modelId: 'deepseek-flash',
    baseUrl: 'https://api.deepseek.com',
  );

  static const List<ProviderPreset> all = <ProviderPreset>[openai, anthropic, deepseek];

  /// 预设转成一条真正的 Provider 配置（选中才算"已配置"）。
  ProviderConfig toConfig() => ProviderConfig(
        id: 'preset-$id',
        name: displayName,
        baseUrl: baseUrl,
        models: <String>[modelId],
      );
}

/// 一个供应商。
class ProviderConfig {
  const ProviderConfig({
    required this.id,
    required this.name,
    required this.baseUrl,
    this.models = const <String>[],
  });

  factory ProviderConfig.fromJson(Map<String, dynamic> json) => ProviderConfig(
        id: (json['id'] as String?) ?? '',
        name: (json['name'] as String?) ?? '',
        baseUrl: (json['base_url'] as String?) ?? '',
        models: ((json['models'] as List<dynamic>?) ?? <dynamic>[])
            .map((dynamic item) => '$item')
            .where((String item) => item.isNotEmpty)
            .toList(growable: false),
      );

  /// 稳定 id（也是 Key 的存储名后缀）。
  final String id;
  final String name;
  final String baseUrl;

  /// 自定义模型列表（空 = 用内置默认）。
  final List<String> models;

  ProviderConfig copyWith({String? name, String? baseUrl, List<String>? models}) => ProviderConfig(
        id: id,
        name: name ?? this.name,
        baseUrl: baseUrl ?? this.baseUrl,
        models: models ?? this.models,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'base_url': baseUrl,
        'models': models,
      };

  /// Key 在 DPAPI 里的名字。
  ///
  /// **默认供应商**沿用老的 `byok_api_key`：升级后用户已保存的 Key 直接可用，不需要重填。
  String get secretKeyName =>
      id == ProviderStore.defaultProviderId ? SecretService.byokKeyName : 'provider_$id';
}

/// 供应商列表（可增删改）+ 文件持久化 + 默认供应商迁移。
class ProviderStore extends ChangeNotifier {
  ProviderStore({SettingsStore? store, SecretService? secrets})
      : _store = store ?? FileSettingsStore(),
        _secrets = secrets;

  static const String storageKey = 'chat.providers';
  static const String defaultProviderId = 'default';

  final SettingsStore? _store;
  final SecretService? _secrets;

  /// 内置预设（值见 [DeepSeekPreset] 的文档注释）。
  /// 【t168】默认**没有任何已配置供应商**（不再默认 DeepSeek）。
  ///
  /// 理由：以前默认塞一个 DeepSeek 配置，用户从没配过也看到 `DeepSeek · deepseek-flash`，
  /// 会误以为"已经能用了"。现在默认空列表 → UI 显示占位符，选中预设才算配置。
  List<ProviderConfig> _providers = const <ProviderConfig>[];
  String _activeId = '';

  /// 未配置时选择器里的占位文案。
  static const String placeholderLabel = ChatS.providerPlaceholder;

  /// 是否已有可用配置（有 Key 的供应商由 SecretService 另行判断）。
  bool get hasConfigured => _providers.isNotEmpty;

  /// 当前生效的供应商；未配置时为 null。
  ProviderConfig? get activeOrNull {
    if (_providers.isEmpty) {
      return null;
    }
    for (final ProviderConfig provider in _providers) {
      if (provider.id == _activeId) {
        return provider;
      }
    }
    return _providers.first;
  }

  /// 选中一个预设（= 把它登记成一条 Provider 配置并设为当前）。
  Future<void> selectPreset(ProviderPreset preset) async {
    final ProviderConfig config = preset.toConfig();
    final bool exists = _providers.any((ProviderConfig p) => p.id == config.id);
    if (!exists) {
      _providers = <ProviderConfig>[..._providers, config];
    }
    _activeId = config.id;
    await _persist();
    notifyListeners();
  }

  /// 已配置的供应商 id 集合（用于把预设标成"已添加"）。
  bool hasProvider(String id) => _providers.any((ProviderConfig p) => p.id == id);

  /// 旧模型名迁移记录（诊断用；为空 = 没迁过）。
  String? modelMigrationNote;
  final List<String> _migrationNotes = <String>[];

  List<ProviderConfig> get providers => List<ProviderConfig>.unmodifiable(_providers);
  String get activeId => _activeId;
  ProviderConfig get active => activeOrNull!;

  /// 当前 provider 的模型列表（空则用内置预设的模型表）。
  /// 当前 provider 的模型列表；未配置时为空（不再回落到 DeepSeek 预设）。
  List<String> get activeModels {
    final ProviderConfig? provider = activeOrNull;
    if (provider == null) {
      return const <String>[];
    }
    return provider.models.isEmpty ? const <String>[] : provider.models;
  }

  /// 从设置里读回列表；没有则保持「DeepSeek 预设」。
  Future<void> load() async {
    final String? raw = await _store?.get(storageKey);
    if (raw == null || raw.isEmpty) {
      return;
    }
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return;
      }
      final List<dynamic> list = (decoded['list'] as List<dynamic>?) ?? <dynamic>[];
      final List<ProviderConfig> parsed = list
          .whereType<Map<String, dynamic>>()
          .map(ProviderConfig.fromJson)
          .where((ProviderConfig provider) => provider.id.isNotEmpty)
          .toList();
      if (parsed.isEmpty) {
        return;
      }
      // t125：已存配置里的旧模型名静默迁移到新名（不打扰用户）。
      final List<ProviderConfig> migrated = <ProviderConfig>[];
      for (final ProviderConfig provider in parsed) {
        if (provider.models.isEmpty) {
          migrated.add(provider);
          continue;
        }
        final List<String> next = <String>[];
        for (final String model in provider.models) {
          final ({String model, String? migratedFrom}) result = migrateModelName(model);
          if (result.migratedFrom != null) {
            _migrationNotes.add(ChatS.modelMigrationNote(result.migratedFrom!, result.model));
          }
          if (!next.contains(result.model)) {
            next.add(result.model);
          }
        }
        migrated.add(provider.copyWith(models: next));
      }
      _providers = migrated;
      final String? active = decoded['active'] as String?;
      if (active != null && migrated.any((ProviderConfig p) => p.id == active)) {
        _activeId = active;
      }
      if (_migrationNotes.isNotEmpty) {
        modelMigrationNote = _migrationNotes.join('；');
        await _persist();
      }
      notifyListeners();
    } on FormatException {
      // 坏数据不阻塞启动：保持默认。
    }
  }

  /// 主动落盘当前供应商配置。
  Future<void> save() => _persist();

  Future<void> _persist() async {
    final String raw = jsonEncode(<String, dynamic>{
      'active': _activeId,
      'list': _providers.map((ProviderConfig provider) => provider.toJson()).toList(),
    });
    await _store?.set(storageKey, raw);
  }

  Future<void> add(ProviderConfig provider) async {
    _providers = <ProviderConfig>[..._providers, provider];
    _activeId = provider.id;
    await _persist();
    notifyListeners();
  }

  Future<void> update(ProviderConfig provider) async {
    _providers = _providers
        .map((ProviderConfig item) => item.id == provider.id ? provider : item)
        .toList();
    await _persist();
    notifyListeners();
  }

  Future<void> remove(String id) async {
    if (_providers.length <= 1) {
      return; // 至少留一个，否则没有地方填 Key
    }
    _providers = _providers.where((ProviderConfig provider) => provider.id != id).toList();
    if (_activeId == id) {
      _activeId = _providers.first.id;
    }
    await _persist();
    notifyListeners();
  }

  Future<void> setActive(String id) async {
    if (!_providers.any((ProviderConfig provider) => provider.id == id)) {
      return;
    }
    _activeId = id;
    await _persist();
    notifyListeners();
  }

  /// 迁移：把老 Key 视为「默认供应商」的 Key（只读判断，不改用户已存的值）。
  Future<bool> legacyKeyAvailable() async {
    final SecretService? secrets = _secrets;
    if (secrets == null) {
      return false;
    }
    try {
      final SecretStatus status = await secrets.status(SecretService.byokKeyName);
      return status.set && !status.broken;
    } on Object {
      return false;
    }
  }
}

/// 协议自动协商的展示文案（只读）。
String protocolAutoLabel(String providerName) => ChatS.protocolAutoLabel(providerName);

/// 判断某 Base URL 是否为“仅支持 OpenAI 兼容接口（不支持 Anthropic Messages）”的上游。
///
/// 统一委托 [supportsAnthropicProtocol]：
/// - `https://api.anthropic.com` → `false`（支持 Anthropic）
/// - `https://api.deepseek.com/anthropic` → `false`（支持 Anthropic！）
/// - `https://api.deepseek.com` / `https://api.openai.com/v1` / `https://api.moonshot.cn` → `true`
bool isOpenAiOnlyUpstream(String baseUrl) {
  if (supportsAnthropicProtocol(baseUrl)) {
    return false;
  }
  final String host = Uri.tryParse(baseUrl)?.host.toLowerCase() ?? baseUrl.toLowerCase();
  return host.contains('deepseek') || host.contains('openai') || host.contains('moonshot');
}
