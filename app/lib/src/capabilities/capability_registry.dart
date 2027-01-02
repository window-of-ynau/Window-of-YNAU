// Unified capability registry & desktop/mobile platform tiering (v2).
//
// Reuses [PlatformSupport] from `core/turn/tool_registry.dart` so tool gating
// and capability surface tiering share a single vocabulary across the app.

import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../brand/brand_config.dart';
import '../core/turn/tool_registry.dart';
import '../l10n/learning_strings.dart';

/// Runtime platform form-factor profile used for capability tiering.
enum AppPlatformProfile {
  desktop,
  mobile;

  bool get isDesktop => this == AppPlatformProfile.desktop;
  bool get isMobile => this == AppPlatformProfile.mobile;

  /// Detects desktop (Windows/macOS/Linux) vs mobile (Android/iOS).
  ///
  /// Pass [isDesktopOverride] in tests or layout previews to force a tier
  /// deterministically without touching platform globals.
  static AppPlatformProfile detect({bool? isDesktopOverride}) {
    if (isDesktopOverride != null) {
      return isDesktopOverride
          ? AppPlatformProfile.desktop
          : AppPlatformProfile.mobile;
    }
    if (kIsWeb) {
      final bool webMobile = defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS;
      return webMobile ? AppPlatformProfile.mobile : AppPlatformProfile.desktop;
    }
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      return AppPlatformProfile.desktop;
    }
    return AppPlatformProfile.mobile;
  }
}

/// Functional grouping for navigation surfaces.
enum CapabilityCategory {
  core,
  learning,
  academic,
  campus;

  String get label {
    switch (this) {
      case CapabilityCategory.core:
        return CapabilityS.categoryCore;
      case CapabilityCategory.learning:
        return CapabilityS.categoryLearning;
      case CapabilityCategory.academic:
        return CapabilityS.categoryAcademic;
      case CapabilityCategory.campus:
        return CapabilityS.categoryCampus;
    }
  }
}

/// Canonical v2 top-level capabilities.
enum CapabilityId {
  chat,
  reading,
  tutor,
  paperWorkbench,
  memoryKb,
  timetable,
  campusPortal,
}

/// Metadata & tiering rules for a single user-facing capability.
@immutable
class CapabilityDescriptor {
  const CapabilityDescriptor({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.category,
    required this.support,
    this.requiresCampusAdapter = false,
    this.mobileSubtitle,
  });

  final CapabilityId id;
  final String title;
  final String subtitle;
  final IconData icon;
  final CapabilityCategory category;
  final PlatformSupport support;
  final bool requiresCampusAdapter;
  final String? mobileSubtitle;

  /// Returns the mobile-tailored subtitle when on mobile and defined.
  String subtitleFor(AppPlatformProfile profile) {
    if (profile == AppPlatformProfile.mobile &&
        mobileSubtitle != null &&
        mobileSubtitle!.isNotEmpty) {
      return mobileSubtitle!;
    }
    return subtitle;
  }

  /// Whether this capability should be visible for [profile] and adapter flag.
  bool isVisibleFor({
    required AppPlatformProfile profile,
    bool hasCampusAdapter = true,
  }) {
    if (profile == AppPlatformProfile.mobile &&
        support == PlatformSupport.desktopOnly) {
      return false;
    }
    if (requiresCampusAdapter && !hasCampusAdapter) {
      return false;
    }
    return true;
  }
}

/// Deterministic registry of all v2 capabilities and platform/brand filtering.
class CapabilityRegistry {
  CapabilityRegistry({
    List<CapabilityDescriptor>? descriptors,
  }) : _descriptors = List<CapabilityDescriptor>.unmodifiable(
          descriptors ?? defaultDescriptors,
        );

  /// Creates the standard v2 capability registry.
  factory CapabilityRegistry.defaults() => CapabilityRegistry();

  /// Built-in v2 capability descriptors in canonical display order.
  static const List<CapabilityDescriptor> defaultDescriptors =
      <CapabilityDescriptor>[
    CapabilityDescriptor(
      id: CapabilityId.chat,
      title: CapabilityS.chatTitle,
      subtitle: CapabilityS.chatSubtitle,
      icon: Icons.chat_bubble_outline,
      category: CapabilityCategory.core,
      support: PlatformSupport.all,
      requiresCampusAdapter: false,
    ),
    CapabilityDescriptor(
      id: CapabilityId.reading,
      title: CapabilityS.readingTitle,
      subtitle: CapabilityS.readingSubtitle,
      mobileSubtitle: CapabilityS.readingMobileSubtitle,
      icon: Icons.menu_book_outlined,
      category: CapabilityCategory.learning,
      support: PlatformSupport.all,
      requiresCampusAdapter: false,
    ),
    CapabilityDescriptor(
      id: CapabilityId.tutor,
      title: CapabilityS.tutorTitle,
      subtitle: CapabilityS.tutorSubtitle,
      mobileSubtitle: CapabilityS.tutorMobileSubtitle,
      icon: Icons.school_outlined,
      category: CapabilityCategory.learning,
      support: PlatformSupport.all,
      requiresCampusAdapter: false,
    ),
    CapabilityDescriptor(
      id: CapabilityId.paperWorkbench,
      title: CapabilityS.paperWorkbenchTitle,
      subtitle: CapabilityS.paperWorkbenchSubtitle,
      icon: Icons.article_outlined,
      category: CapabilityCategory.academic,
      support: PlatformSupport.desktopOnly,
      requiresCampusAdapter: false,
    ),
    CapabilityDescriptor(
      id: CapabilityId.memoryKb,
      title: CapabilityS.memoryKbTitle,
      subtitle: CapabilityS.memoryKbSubtitle,
      icon: Icons.psychology_outlined,
      category: CapabilityCategory.learning,
      support: PlatformSupport.all,
      requiresCampusAdapter: false,
    ),
    CapabilityDescriptor(
      id: CapabilityId.timetable,
      title: CapabilityS.timetableTitle,
      subtitle: CapabilityS.timetableSubtitle,
      icon: Icons.calendar_view_week_outlined,
      category: CapabilityCategory.campus,
      support: PlatformSupport.all,
      requiresCampusAdapter: false,
    ),
    CapabilityDescriptor(
      id: CapabilityId.campusPortal,
      title: CapabilityS.campusPortalTitle,
      subtitle: CapabilityS.campusPortalSubtitle,
      icon: Icons.account_balance_outlined,
      category: CapabilityCategory.campus,
      support: PlatformSupport.all,
      requiresCampusAdapter: true,
    ),
  ];

  final List<CapabilityDescriptor> _descriptors;

  /// All registered capability descriptors regardless of platform/brand.
  List<CapabilityDescriptor> get all => _descriptors;

  /// Looks up a descriptor by [id], or `null` if not registered.
  CapabilityDescriptor? get(CapabilityId id) {
    for (final CapabilityDescriptor descriptor in _descriptors) {
      if (descriptor.id == id) {
        return descriptor;
      }
    }
    return null;
  }

  /// Deterministically filters descriptors for the active platform and campus
  /// adapter availability.
  ///
  /// - `PlatformSupport.desktopOnly` items are hidden on [AppPlatformProfile.mobile].
  /// - `requiresCampusAdapter: true` items are hidden when [hasCampusAdapter] is `false`.
  List<CapabilityDescriptor> visibleFor({
    required AppPlatformProfile profile,
    bool hasCampusAdapter = true,
  }) {
    return List<CapabilityDescriptor>.unmodifiable(
      _descriptors.where(
        (CapabilityDescriptor d) => d.isVisibleFor(
          profile: profile,
          hasCampusAdapter: hasCampusAdapter,
        ),
      ),
    );
  }

  /// Convenience filter bound directly to an [AppBrandConfig].
  List<CapabilityDescriptor> visibleForBrand({
    required AppPlatformProfile profile,
    required AppBrandConfig brand,
  }) {
    return List<CapabilityDescriptor>.unmodifiable(
      visibleFor(
        profile: profile,
        hasCampusAdapter: brand.enableCampusAdapter,
      ).where(
        (CapabilityDescriptor d) =>
            d.id != CapabilityId.paperWorkbench || brand.enablePaperWorkbench,
      ),
    );
  }

  /// Returns `true` if [id] is registered and visible under the given context.
  bool isEnabled(
    CapabilityId id, {
    required AppPlatformProfile profile,
    bool hasCampusAdapter = true,
  }) {
    final CapabilityDescriptor? descriptor = get(id);
    if (descriptor == null) {
      return false;
    }
    return descriptor.isVisibleFor(
      profile: profile,
      hasCampusAdapter: hasCampusAdapter,
    );
  }

  /// Groups visible descriptors by [CapabilityCategory] preserving order.
  Map<CapabilityCategory, List<CapabilityDescriptor>> groupedVisibleFor({
    required AppPlatformProfile profile,
    bool hasCampusAdapter = true,
  }) {
    final LinkedHashMap<CapabilityCategory, List<CapabilityDescriptor>> groups =
        LinkedHashMap<CapabilityCategory, List<CapabilityDescriptor>>();
    for (final CapabilityDescriptor descriptor in visibleFor(
      profile: profile,
      hasCampusAdapter: hasCampusAdapter,
    )) {
      groups
          .putIfAbsent(descriptor.category, () => <CapabilityDescriptor>[])
          .add(descriptor);
    }
    return Map<CapabilityCategory, List<CapabilityDescriptor>>.unmodifiable(
      groups.map(
        (CapabilityCategory key, List<CapabilityDescriptor> value) =>
            MapEntry<CapabilityCategory, List<CapabilityDescriptor>>(
          key,
          List<CapabilityDescriptor>.unmodifiable(value),
        ),
      ),
    );
  }
}
