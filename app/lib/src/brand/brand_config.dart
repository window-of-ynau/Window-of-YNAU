// 白标品牌与高校配置底座（v2）。
//
// 核心层只依赖中性类型 [AppBrandConfig]、[SchoolProfile]、[BrandRegistry]，
// 不在核心逻辑中硬编码任何特定高校；云农配置作为预置档案 [SchoolProfile.ynau]
// 注册到 [BrandRegistry.withDefaults] 中，后续可零入侵扩展其他高校或通用版。

import 'dart:collection';

/// 产品能力开关（按品牌/高校档位控制）。
class BrandFeatureFlags {
  const BrandFeatureFlags({
    this.enableCampusAdapter = false,
    this.enablePaperWorkbench = true,
    this.enableKnowledgePacks = true,
    this.enableCloudSync = true,
  });

  /// 是否启用校务课表适配器（WebView 抓取/教务解析）。
  final bool enableCampusAdapter;

  /// 是否启用论文查找与协作写作工作台（PC 重点）。
  final bool enablePaperWorkbench;

  /// 是否启用本地加密知识包。
  final bool enableKnowledgePacks;

  /// 是否启用云端账号与托管同步能力。
  final bool enableCloudSync;

  BrandFeatureFlags copyWith({
    bool? enableCampusAdapter,
    bool? enablePaperWorkbench,
    bool? enableKnowledgePacks,
    bool? enableCloudSync,
  }) {
    return BrandFeatureFlags(
      enableCampusAdapter: enableCampusAdapter ?? this.enableCampusAdapter,
      enablePaperWorkbench: enablePaperWorkbench ?? this.enablePaperWorkbench,
      enableKnowledgePacks: enableKnowledgePacks ?? this.enableKnowledgePacks,
      enableCloudSync: enableCloudSync ?? this.enableCloudSync,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'enableCampusAdapter': enableCampusAdapter,
        'enablePaperWorkbench': enablePaperWorkbench,
        'enableKnowledgePacks': enableKnowledgePacks,
        'enableCloudSync': enableCloudSync,
      };

  factory BrandFeatureFlags.fromJson(Map<String, dynamic> json) {
    return BrandFeatureFlags(
      enableCampusAdapter: json['enableCampusAdapter'] == true,
      enablePaperWorkbench: json['enablePaperWorkbench'] != false,
      enableKnowledgePacks: json['enableKnowledgePacks'] != false,
      enableCloudSync: json['enableCloudSync'] != false,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is BrandFeatureFlags &&
        other.enableCampusAdapter == enableCampusAdapter &&
        other.enablePaperWorkbench == enablePaperWorkbench &&
        other.enableKnowledgePacks == enableKnowledgePacks &&
        other.enableCloudSync == enableCloudSync;
  }

  @override
  int get hashCode => Object.hash(
        enableCampusAdapter,
        enablePaperWorkbench,
        enableKnowledgePacks,
        enableCloudSync,
      );
}

/// 高校/机构档案定义。
class SchoolProfile {
  const SchoolProfile({
    required this.id,
    required this.displayName,
    required this.appName,
    this.appSubtitle = '本地优先的校园与学术智能助理',
    this.campusDomainSuffix,
    this.allowedCampusDomains = const <String>[],
    this.portalEntryUrl,
    this.campusAdapterId,
    String? exportFilePrefix,
    String? storageNamespace,
    this.features = const BrandFeatureFlags(),
  })  : exportFilePrefix = exportFilePrefix ?? appName,
        storageNamespace = storageNamespace ?? id;

  /// 唯一标识符（小写字母/数字/下划线/短横线，如 `generic`、`ynau`）。
  final String id;

  /// 机构显示名称（如 `通用教育版`、`云南农业大学`）。
  final String displayName;

  /// 应用品牌名（如 `学窗`、`云农之窗`）。
  final String appName;

  /// 副标题。
  final String appSubtitle;

  /// 校务主域名后缀（如 `ynau.edu.cn`；通用教育版为 `null`）。
  final String? campusDomainSuffix;

  /// 额外允许的校务域名白名单（会自动合并 [campusDomainSuffix]）。
  final List<String> allowedCampusDomains;

  /// 校务门户默认入口 URL。
  final String? portalEntryUrl;

  /// 绑定的校务适配器 ID（如 `campus_ynau`）。
  final String? campusAdapterId;

  /// 导出文件名前缀（如 ICS / 备份文件名）。
  final String exportFilePrefix;

  /// 安全存储与数据目录命名空间。
  final String storageNamespace;

  /// 品牌功能开关。
  final BrandFeatureFlags features;

  bool get enableCampusAdapter => features.enableCampusAdapter;
  bool get enablePaperWorkbench => features.enablePaperWorkbench;

  /// 归一化后的所有允许校务域名后缀（小写、去首尾点）。
  List<String> get effectiveCampusDomains {
    final Set<String> domains = <String>{};
    void addDomain(String? raw) {
      if (raw == null) {
        return;
      }
      var normalized = raw.trim().toLowerCase();
      while (normalized.startsWith('.')) {
        normalized = normalized.substring(1);
      }
      while (normalized.endsWith('.')) {
        normalized = normalized.substring(0, normalized.length - 1);
      }
      if (normalized.isNotEmpty) {
        domains.add(normalized);
      }
    }

    addDomain(campusDomainSuffix);
    for (final String domain in allowedCampusDomains) {
      addDomain(domain);
    }
    return List<String>.unmodifiable(domains);
  }

  /// 严格校验目标主机名是否属于该校务域名白名单（防 `evil-ynau.edu.cn` 绕过）。
  bool matchesCampusHost(String host) {
    final String normalizedHost = host.trim().toLowerCase();
    if (normalizedHost.isEmpty) {
      return false;
    }
    for (final String suffix in effectiveCampusDomains) {
      if (normalizedHost == suffix || normalizedHost.endsWith('.$suffix')) {
        return true;
      }
    }
    return false;
  }

  SchoolProfile copyWith({
    String? id,
    String? displayName,
    String? appName,
    String? appSubtitle,
    String? campusDomainSuffix,
    bool clearCampusDomainSuffix = false,
    List<String>? allowedCampusDomains,
    String? portalEntryUrl,
    bool clearPortalEntryUrl = false,
    String? campusAdapterId,
    bool clearCampusAdapterId = false,
    String? exportFilePrefix,
    String? storageNamespace,
    BrandFeatureFlags? features,
  }) {
    return SchoolProfile(
      id: id ?? this.id,
      displayName: displayName ?? this.displayName,
      appName: appName ?? this.appName,
      appSubtitle: appSubtitle ?? this.appSubtitle,
      campusDomainSuffix: clearCampusDomainSuffix
          ? null
          : (campusDomainSuffix ?? this.campusDomainSuffix),
      allowedCampusDomains: allowedCampusDomains ?? this.allowedCampusDomains,
      portalEntryUrl:
          clearPortalEntryUrl ? null : (portalEntryUrl ?? this.portalEntryUrl),
      campusAdapterId: clearCampusAdapterId
          ? null
          : (campusAdapterId ?? this.campusAdapterId),
      exportFilePrefix: exportFilePrefix ?? this.exportFilePrefix,
      storageNamespace: storageNamespace ?? this.storageNamespace,
      features: features ?? this.features,
    );
  }

  /// 通用教育白标档案（无任何高校绑定）。
  static const SchoolProfile generic = SchoolProfile(
    id: 'generic',
    displayName: '通用教育版',
    appName: '学窗',
    appSubtitle: '本地优先的学习与论文助理',
    campusDomainSuffix: null,
    allowedCampusDomains: <String>[],
    portalEntryUrl: null,
    campusAdapterId: null,
    exportFilePrefix: '学窗',
    storageNamespace: 'study_window',
    features: BrandFeatureFlags(
      enableCampusAdapter: false,
      enablePaperWorkbench: true,
      enableKnowledgePacks: true,
      enableCloudSync: true,
    ),
  );

  /// 云南农业大学默认档案（`云农之窗`）。
  static const SchoolProfile ynau = SchoolProfile(
    id: 'ynau',
    displayName: '云南农业大学',
    appName: '云农之窗',
    appSubtitle: '校园智能助理',
    campusDomainSuffix: 'ynau.edu.cn',
    allowedCampusDomains: <String>['ynau.edu.cn'],
    portalEntryUrl: 'https://i.ynau.edu.cn',
    campusAdapterId: 'campus_ynau',
    exportFilePrefix: '云农之窗',
    storageNamespace: 'yunong',
    features: BrandFeatureFlags(
      enableCampusAdapter: true,
      enablePaperWorkbench: true,
      enableKnowledgePacks: true,
      enableCloudSync: true,
    ),
  );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! SchoolProfile) {
      return false;
    }
    if (other.id != id ||
        other.displayName != displayName ||
        other.appName != appName ||
        other.appSubtitle != appSubtitle ||
        other.campusDomainSuffix != campusDomainSuffix ||
        other.portalEntryUrl != portalEntryUrl ||
        other.campusAdapterId != campusAdapterId ||
        other.exportFilePrefix != exportFilePrefix ||
        other.storageNamespace != storageNamespace ||
        other.features != features) {
      return false;
    }
    if (other.allowedCampusDomains.length != allowedCampusDomains.length) {
      return false;
    }
    for (int i = 0; i < allowedCampusDomains.length; i++) {
      if (other.allowedCampusDomains[i] != allowedCampusDomains[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
        id,
        displayName,
        appName,
        appSubtitle,
        campusDomainSuffix,
        Object.hashAll(allowedCampusDomains),
        portalEntryUrl,
        campusAdapterId,
        exportFilePrefix,
        storageNamespace,
        features,
      );
}

/// 运行时应用品牌配置（完全中性，不硬编码任何具体高校）。
class AppBrandConfig {
  const AppBrandConfig({
    required this.profile,
    String? appNameOverride,
    BrandFeatureFlags? featureOverrides,
    this.supportUrl,
    this.privacyPolicyUrl,
  })  : _appNameOverride = appNameOverride,
        _featureOverrides = featureOverrides;

  factory AppBrandConfig.fromProfile(
    SchoolProfile profile, {
    String? appNameOverride,
    BrandFeatureFlags? featureOverrides,
    String? supportUrl,
    String? privacyPolicyUrl,
  }) {
    return AppBrandConfig(
      profile: profile,
      appNameOverride: appNameOverride,
      featureOverrides: featureOverrides,
      supportUrl: supportUrl,
      privacyPolicyUrl: privacyPolicyUrl,
    );
  }

  final SchoolProfile profile;
  final String? _appNameOverride;
  final BrandFeatureFlags? _featureOverrides;
  final String? supportUrl;
  final String? privacyPolicyUrl;

  String get schoolId => profile.id;
  String get schoolDisplayName => profile.displayName;
  String get appName => _appNameOverride ?? profile.appName;
  String get appSubtitle => profile.appSubtitle;
  String? get campusDomainSuffix => profile.campusDomainSuffix;
  String? get portalEntryUrl => profile.portalEntryUrl;
  String? get campusAdapterId => profile.campusAdapterId;
  String get exportFilePrefix => profile.exportFilePrefix;
  String get storageNamespace => profile.storageNamespace;
  BrandFeatureFlags get features => _featureOverrides ?? profile.features;

  bool get enableCampusAdapter => features.enableCampusAdapter;
  bool get enablePaperWorkbench => features.enablePaperWorkbench;
  bool get enableKnowledgePacks => features.enableKnowledgePacks;
  bool get enableCloudSync => features.enableCloudSync;

  bool matchesCampusHost(String host) => profile.matchesCampusHost(host);

  /// 生成带品牌前缀的课表导出文件名。
  String timetableIcsFileName(String term) => '$exportFilePrefix-课表-$term.ics';

  /// 生成带品牌前缀的加密备份文件名。
  String backupFileName(String timestampTag) =>
      '$exportFilePrefix-backup-$timestampTag.ynbackup';

  AppBrandConfig copyWith({
    SchoolProfile? profile,
    String? appNameOverride,
    bool clearAppNameOverride = false,
    BrandFeatureFlags? featureOverrides,
    bool clearFeatureOverrides = false,
    String? supportUrl,
    String? privacyPolicyUrl,
  }) {
    return AppBrandConfig(
      profile: profile ?? this.profile,
      appNameOverride: clearAppNameOverride
          ? null
          : (appNameOverride ?? _appNameOverride),
      featureOverrides: clearFeatureOverrides
          ? null
          : (featureOverrides ?? _featureOverrides),
      supportUrl: supportUrl ?? this.supportUrl,
      privacyPolicyUrl: privacyPolicyUrl ?? this.privacyPolicyUrl,
    );
  }
}

/// 品牌与高校档案注册表（支持多高校动态注册与切换，核心类无高校硬编码）。
class BrandRegistry {
  BrandRegistry({
    Iterable<SchoolProfile> profiles = const <SchoolProfile>[],
    String? activeId,
  }) {
    for (final SchoolProfile profile in profiles) {
      register(profile);
    }
    if (activeId != null) {
      activate(activeId);
    } else if (_profiles.isNotEmpty) {
      _activeId = _profiles.keys.first;
    }
  }

  /// 创建预置通用版 + 云农默认档案的注册表。
  factory BrandRegistry.withDefaults({String activeId = 'ynau'}) {
    return BrandRegistry(
      profiles: const <SchoolProfile>[
        SchoolProfile.generic,
        SchoolProfile.ynau,
      ],
      activeId: activeId,
    );
  }

  /// 创建纯中性通用注册表（仅含 [SchoolProfile.generic]，不含任何特定高校）。
  factory BrandRegistry.neutral() {
    return BrandRegistry(
      profiles: const <SchoolProfile>[SchoolProfile.generic],
      activeId: SchoolProfile.generic.id,
    );
  }

  static final RegExp _idPattern = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');

  final LinkedHashMap<String, SchoolProfile> _profiles =
      LinkedHashMap<String, SchoolProfile>();
  String? _activeId;

  /// 注册或覆盖一个学校档案。
  void register(SchoolProfile profile) {
    final String normalizedId = profile.id.trim();
    if (!_idPattern.hasMatch(normalizedId)) {
      throw ArgumentError.value(
        profile.id,
        'profile.id',
        'school profile id must match ^[a-z0-9][a-z0-9_-]{0,63}\$',
      );
    }
    if (profile.appName.trim().isEmpty) {
      throw ArgumentError.value(
        profile.appName,
        'profile.appName',
        'appName must not be empty',
      );
    }
    _profiles[normalizedId] = profile;
    _activeId ??= normalizedId;
  }

  /// 注销指定档案；若注销的是当前激活档案，则回退到剩余首个档案或 `null`。
  bool unregister(String id) {
    final bool removed = _profiles.remove(id) != null;
    if (removed && _activeId == id) {
      _activeId = _profiles.isEmpty ? null : _profiles.keys.first;
    }
    return removed;
  }

  bool contains(String id) => _profiles.containsKey(id);

  SchoolProfile? get(String id) => _profiles[id];

  List<SchoolProfile> get profiles =>
      List<SchoolProfile>.unmodifiable(_profiles.values);

  /// 切换当前激活档案；不存在时抛 [StateError]。
  SchoolProfile activate(String id) {
    final SchoolProfile? found = _profiles[id];
    if (found == null) {
      throw StateError('Unknown school profile: $id');
    }
    _activeId = id;
    return found;
  }

  /// 当前激活档案（若注册表为空则回退到 [SchoolProfile.generic]）。
  SchoolProfile get activeProfile {
    final String? id = _activeId;
    if (id != null && _profiles.containsKey(id)) {
      return _profiles[id]!;
    }
    return SchoolProfile.generic;
  }

  /// 当前激活的品牌配置。
  AppBrandConfig get activeConfig => AppBrandConfig.fromProfile(activeProfile);

  /// 按 ID 获取配置，找不到时安全回退到通用档案（若已注册则取已注册版，否则用默认通用版）。
  AppBrandConfig resolveOrGeneric(String? id) {
    if (id != null && _profiles.containsKey(id)) {
      return AppBrandConfig.fromProfile(_profiles[id]!);
    }
    final SchoolProfile fallback =
        _profiles[SchoolProfile.generic.id] ?? SchoolProfile.generic;
    return AppBrandConfig.fromProfile(fallback);
  }
}
