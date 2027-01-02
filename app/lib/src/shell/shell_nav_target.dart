import 'package:flutter/material.dart';

import '../campus/campus_entries.dart';
import '../capabilities/capability_registry.dart';

/// Shared adaptive navigation layout constants (see design/android-adaptive-nav.md).
const double kShellSidebarWidth = 224;
const double kShellRailWidth = 64;
const double kShellPhoneBreakpoint = 600;
const double kShellWideBreakpoint = 840;

/// Unified 64dp icon column: hamburger / sidebar items / settings align at x = 32.
const double kShellIconColumn = 64;

/// Top single-line status row height (44dp).
const double kShellStatusRowHeight = 44;

/// 导航档位（#90 分层导航）：三种布局形态，而非单套布局缩放。
///
/// - 手机 `<600`：无 rail，`Scaffold.drawer` 全高抽屉；
/// - 折叠屏/平板 `600–839`：常驻 rail 64；
/// - 桌面 `≥840`：侧栏 224（展开）/ 64（折叠）。
enum NavMode { phoneDrawer, tabletRail, desktopSidebar }

NavMode navModeOf(double width) {
  if (width < kShellPhoneBreakpoint) {
    return NavMode.phoneDrawer;
  }
  if (width < kShellWideBreakpoint) {
    return NavMode.tabletRail;
  }
  return NavMode.desktopSidebar;
}

enum ShellNavTargetKind { chat, capability, campus }

@immutable
class ShellNavTarget {
  const ShellNavTarget.chat()
      : kind = ShellNavTargetKind.chat,
        capabilityId = CapabilityId.chat,
        campusEntry = null;

  const ShellNavTarget.capability(CapabilityId id)
      : kind = ShellNavTargetKind.capability,
        capabilityId = id,
        campusEntry = null;

  const ShellNavTarget.campus(CampusEntry entry)
      : kind = ShellNavTargetKind.campus,
        capabilityId = null,
        campusEntry = entry;

  final ShellNavTargetKind kind;
  final CapabilityId? capabilityId;
  final CampusEntry? campusEntry;

  @override
  bool operator ==(Object other) =>
      other is ShellNavTarget &&
      other.kind == kind &&
      other.capabilityId == capabilityId &&
      other.campusEntry == campusEntry;

  @override
  int get hashCode => Object.hash(kind, capabilityId, campusEntry);
}

Key shellCapabilityNavKey(CapabilityId id) => switch (id) {
      CapabilityId.reading => const Key('nav-cap-reading'),
      CapabilityId.tutor => const Key('nav-cap-tutor'),
      CapabilityId.paperWorkbench => const Key('nav-cap-paper'),
      CapabilityId.memoryKb => const Key('nav-cap-memory'),
      CapabilityId.chat => const Key('nav-cap-chat'),
      CapabilityId.timetable => const Key('nav-cap-timetable'),
      CapabilityId.campusPortal => const Key('nav-cap-campus'),
    };
