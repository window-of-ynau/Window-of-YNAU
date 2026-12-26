// 主题状态 + 持久化接口（支持默认跟随系统浅色/深色 + 主题缓存防重复构树）。

import 'package:flutter/material.dart';

import '../l10n/strings.dart';
import 'themes.dart';
import 'yunong_tokens.dart';

/// 三套主题（保留枚举名与旧存储值兼容）。**默认澄明现代（minimalBlack）**。
enum AppThemeId {
  minimalBlack,
  deepGlass,
  paperCoral;

  static AppThemeId fromStorage(String? value) {
    switch (value) {
      case 'deep_glass':
        return AppThemeId.deepGlass;
      case 'paper_coral':
        return AppThemeId.paperCoral;
      case 'minimal_black':
      default:
        return AppThemeId.minimalBlack;
    }
  }

  String get storageValue {
    switch (this) {
      case AppThemeId.deepGlass:
        return 'deep_glass';
      case AppThemeId.paperCoral:
        return 'paper_coral';
      case AppThemeId.minimalBlack:
        return 'minimal_black';
    }
  }

  String get label {
    switch (this) {
      case AppThemeId.deepGlass:
        return ThemeS.deepSlateLabel;
      case AppThemeId.paperCoral:
        return ThemeS.warmPaperLabel;
      case AppThemeId.minimalBlack:
        return ThemeS.studioLabel;
    }
  }

  String get hint {
    switch (this) {
      case AppThemeId.deepGlass:
        return ThemeS.deepSlateHint;
      case AppThemeId.paperCoral:
        return ThemeS.warmPaperHint;
      case AppThemeId.minimalBlack:
        return ThemeS.studioHint;
    }
  }

  ThemeData themeFor(Brightness brightness) => buildTheme(this, brightness);
}

/// 键名契约（持久化到 settings.json）。
abstract final class SettingsKeys {
  static const String themeId = 'ui.theme';
  static const String themeMode = 'ui.themeMode';
  static const String glassMode = 'ui.glass';
}

/// 设置存储接口。
abstract class SettingsStore {
  Future<String?> get(String key);

  Future<void> set(String key, String value);
}

/// 内存兜底实现。
class MemorySettingsStore implements SettingsStore {
  MemorySettingsStore([Map<String, String>? seed])
      : _values = <String, String>{...?seed};

  final Map<String, String> _values;

  @override
  Future<String?> get(String key) async => _values[key];

  @override
  Future<void> set(String key, String value) async => _values[key] = value;
}

/// 主题状态源：驱动 `MaterialApp` 的主题色板与明暗模式，内置 `ThemeData` 缓存。
class ThemeController extends ChangeNotifier {
  ThemeController({
    SettingsStore? store,
    AppThemeId initialTheme = AppThemeId.minimalBlack,
    ThemeMode initialThemeMode = ThemeMode.system,
    GlassMode initialGlass = GlassMode.off,
  })  : _store = store ?? MemorySettingsStore(),
        _themeId = initialTheme,
        _themeMode = initialThemeMode,
        _glassMode = initialGlass;

  final SettingsStore _store;
  final Map<String, ThemeData> _themeCache = <String, ThemeData>{};

  SettingsStore get store => _store;

  AppThemeId _themeId;
  ThemeMode _themeMode;
  GlassMode _glassMode;

  AppThemeId get themeId => _themeId;
  ThemeMode get themeMode => _themeMode;
  GlassMode get glassMode => _glassMode;

  static ThemeMode parseThemeMode(String? value) {
    switch (value) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      case 'system':
      default:
        return ThemeMode.system;
    }
  }

  static String serializeThemeMode(ThemeMode mode) {
    switch (mode) {
      case ThemeMode.light:
        return 'light';
      case ThemeMode.dark:
        return 'dark';
      case ThemeMode.system:
        return 'system';
    }
  }

  /// 从存储读回用户上次的选择（启动时调用一次；读失败保持默认）。
  Future<void> load() async {
    try {
      final String? id = await _store.get(SettingsKeys.themeId);
      final String? mode = await _store.get(SettingsKeys.themeMode);
      final String? glass = await _store.get(SettingsKeys.glassMode);

      bool changed = false;
      if (id != null) {
        final AppThemeId parsed = AppThemeId.fromStorage(id);
        if (parsed != _themeId) {
          _themeId = parsed;
          changed = true;
        }
      }
      if (mode != null) {
        final ThemeMode parsedMode = parseThemeMode(mode);
        if (parsedMode != _themeMode) {
          _themeMode = parsedMode;
          changed = true;
        }
      }
      if (glass != null) {
        final GlassMode parsedGlass = GlassMode.fromStorage(glass);
        if (parsedGlass != _glassMode) {
          _glassMode = parsedGlass;
          changed = true;
        }
      }

      if (changed) {
        notifyListeners();
      }
    } catch (error) {
      debugPrint('[theme] load failed, keeping defaults: $error');
    }
  }

  /// 切换主题：**先通知（即时生效）再落盘**。
  Future<void> select(AppThemeId id) async {
    if (id == _themeId) {
      return;
    }
    _themeId = id;
    notifyListeners();
    await _persist(SettingsKeys.themeId, id.storageValue);
  }

  /// 切换浅色 / 深色 / 跟随系统。
  Future<void> setThemeMode(ThemeMode mode) async {
    if (mode == _themeMode) {
      return;
    }
    _themeMode = mode;
    notifyListeners();
    await _persist(SettingsKeys.themeMode, serializeThemeMode(mode));
  }

  /// 背景模糊强度（默认 `GlassMode.off`，零性能开销）。
  Future<void> setGlassMode(GlassMode mode) async {
    if (mode == _glassMode) {
      return;
    }
    _glassMode = mode;
    notifyListeners();
    await _persist(SettingsKeys.glassMode, mode.storageValue);
  }

  /// 缓存后的 `ThemeData`（避免无关重建重复计算 ColorScheme.fromSeed）。
  ThemeData theme(Brightness brightness) {
    final String key = '${_themeId.name}:${brightness.name}:${_glassMode.name}';
    return _themeCache.putIfAbsent(
      key,
      () => buildTheme(_themeId, brightness, glassMode: _glassMode),
    );
  }

  Future<void> _persist(String key, String value) async {
    try {
      await _store.set(key, value);
    } catch (error) {
      debugPrint('[theme] persist failed: $error');
    }
  }
}
