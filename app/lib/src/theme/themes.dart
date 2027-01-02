// v2 三套主题的 token 值 + ThemeData 组装。
//
// 设计原则（frontend-taste）：
// - 全部支持柔和浅色 + 深色两档，默认跟随系统；
// - 零默认 BackdropFilter（默认扁平清晰表面，高帧率、低功耗）；
// - 所有颜色组合通过 WCAG 2.1 AA 对比度守卫（正文 ≥ 4.5:1，焦点环 ≥ 3:1）。

import 'package:flutter/material.dart';

import 'theme_controller.dart';
import 'yunong_tokens.dart';

const Color _warnBgLight = Color(0xFFFFF4D6);
const Color _warnFgLight = Color(0xFF5C4400);
const Color _warnLineLight = Color(0xFFE8CE85);
const Color _warnBgDark = Color(0xFF3A2F12);
const Color _warnFgDark = Color(0xFFF0DFA8);
const Color _warnLineDark = Color(0xFF6B5623);

// ─────────────────────────────────────────────────────────────────────
// 1. 澄明现代（默认）：柔和中性灰 + 静谧青绿，有呼吸感、不刺眼
// ─────────────────────────────────────────────────────────────────────
YunongTokens _tokensStudio(Brightness brightness) {
  if (brightness == Brightness.light) {
    return kTokensALight;
  }
  return const YunongTokens(
    canvas: Color(0xFF121416),
    surface: Color(0xFF191C1F),
    surfaceAlt: Color(0xFF22262A),
    ink: Color(0xFFECEFED),
    bodyText: Color(0xFFD3D8D6),
    inkSoft: Color(0xFF98A1A6),
    inkFaint: Color(0xFF6D767C),
    hairline: Color(0xFF282D32),
    controlBorder: Color(0xFF383F45),
    focusRing: Color(0xFF62B09B),
    accent: Color(0xFF62B09B),
    onAccent: Color(0xFF0E1916),
    accentWash: Color(0xFF1D302B),
    ctaBg: Color(0xFFECEFED),
    ctaFg: Color(0xFF121416),
    warnBg: _warnBgDark,
    warnFg: _warnFgDark,
    warnLine: _warnLineDark,
    radiusS: 8,
    radiusM: 12,
    radiusL: 16,
    borderWidth: 1,
    titleSize: 18,
    bodySize: 14.5,
    metaSize: 11.5,
    bodyHeight: 1.65,
    metaLetterSpacing: 0.6,
    displaySize: 30,
    overlineSize: 10.5,
    titleWeight: FontWeight.w600,
    strongWeight: FontWeight.w600,
    shadowPanel: <BoxShadow>[],
    shadowFloat: <BoxShadow>[
      BoxShadow(
        color: Color(0x33000000),
        blurRadius: 20,
        offset: Offset(0, 8),
      ),
    ],
    useDarkCoursePalette: true,
    fast: Duration(milliseconds: 140),
    ease: Curves.easeOutCubic,
  );
}

// ─────────────────────────────────────────────────────────────────────
// 2. 深海夜幕：冷冽石板蓝（明/暗双档），默认无毛玻璃开销
// ─────────────────────────────────────────────────────────────────────
YunongTokens _tokensDeepSlate(Brightness brightness) {
  final bool dark = brightness == Brightness.dark;
  if (!dark) {
    return const YunongTokens(
      canvas: Color(0xFFF3F6FB),
      surface: Color(0xFFFFFFFF),
      surfaceAlt: Color(0xFFE8EEF8),
      ink: Color(0xFF0E1A2E),
      bodyText: Color(0xFF26364E),
      inkSoft: Color(0xFF475A77),
      inkFaint: Color(0xFF7B8CA8),
      hairline: Color(0xFFDDE4F0),
      controlBorder: Color(0xFFC5D1E4),
      focusRing: Color(0xFF2E56CE),
      accent: Color(0xFF2E56CE),
      onAccent: Color(0xFFFFFFFF),
      accentWash: Color(0xFFE8EFFE),
      ctaBg: Color(0xFF18294A),
      ctaFg: Color(0xFFFFFFFF),
      warnBg: _warnBgLight,
      warnFg: _warnFgLight,
      warnLine: _warnLineLight,
      radiusS: 8,
      radiusM: 12,
      radiusL: 16,
      borderWidth: 1,
      titleSize: 18,
      bodySize: 14.5,
      metaSize: 11.5,
      bodyHeight: 1.65,
      metaLetterSpacing: 0.5,
      displaySize: 30,
      overlineSize: 10.5,
      titleWeight: FontWeight.w600,
      strongWeight: FontWeight.w600,
      shadowPanel: <BoxShadow>[],
      shadowFloat: <BoxShadow>[
        BoxShadow(
          color: Color(0x120E1A2E),
          blurRadius: 20,
          offset: Offset(0, 8),
        ),
      ],
      useDarkCoursePalette: false,
      fast: Duration(milliseconds: 140),
      ease: Curves.easeOutCubic,
    );
  }
  return const YunongTokens(
    canvas: Color(0xFF0B111E),
    surface: Color(0xFF121A2B),
    surfaceAlt: Color(0xFF1B253B),
    ink: Color(0xFFEAF0FC),
    bodyText: Color(0xFFC9D5EC),
    inkSoft: Color(0xFF9DB1D6),
    inkFaint: Color(0xFF6F84AA),
    hairline: Color(0xFF23304B),
    controlBorder: Color(0xFF334466),
    focusRing: Color(0xFF6B93FA),
    accent: Color(0xFF6B93FA),
    onAccent: Color(0xFF091122),
    accentWash: Color(0xFF1B2B4F),
    ctaBg: Color(0xFFEAF0FC),
    ctaFg: Color(0xFF0B111E),
    warnBg: _warnBgDark,
    warnFg: _warnFgDark,
    warnLine: _warnLineDark,
    radiusS: 8,
    radiusM: 12,
    radiusL: 16,
    borderWidth: 1,
    titleSize: 18,
    bodySize: 14.5,
    metaSize: 11.5,
    bodyHeight: 1.65,
    metaLetterSpacing: 0.5,
    displaySize: 30,
    overlineSize: 10.5,
    titleWeight: FontWeight.w600,
    strongWeight: FontWeight.w600,
    shadowPanel: <BoxShadow>[],
    shadowFloat: <BoxShadow>[
      BoxShadow(
        color: Color(0x40000000),
        blurRadius: 24,
        offset: Offset(0, 10),
      ),
    ],
    glass: GlassSpec(
      blurSigma: 18,
      tint: Color(0xCC121A2B),
      highlightTop: Color(0x26FFFFFF),
      allowBackdropFilter: false,
    ),
    useDarkCoursePalette: true,
    fast: Duration(milliseconds: 140),
    ease: Curves.easeOutCubic,
  );
}

// ─────────────────────────────────────────────────────────────────────
// 3. 暖纸书卷：米白纸底 + 陶土红强调 + 衬线标题，明暗双档
// ─────────────────────────────────────────────────────────────────────
YunongTokens _tokensWarmPaper(Brightness brightness) {
  final bool dark = brightness == Brightness.dark;
  return YunongTokens(
    canvas: dark ? const Color(0xFF171411) : const Color(0xFFF5F3EC),
    surface: dark ? const Color(0xFF211C17) : const Color(0xFFFAF9F5),
    surfaceAlt: dark ? const Color(0xFF2B251E) : const Color(0xFFECE9DF),
    ink: dark ? const Color(0xFFF0E8DC) : const Color(0xFF191816),
    bodyText: dark ? const Color(0xFFD8CCBC) : const Color(0xFF363532),
    inkSoft: dark ? const Color(0xFFB4A48E) : const Color(0xFF615D56),
    inkFaint: dark ? const Color(0xFF887966) : const Color(0xFF8E8A81),
    hairline: dark ? const Color(0xFF362F27) : const Color(0xFFE5DFD5),
    controlBorder: dark ? const Color(0xFF473E33) : const Color(0xFFD8D0C4),
    focusRing: dark ? const Color(0xFFDA7756) : const Color(0xFFA9583E),
    accent: dark ? const Color(0xFFDA7756) : const Color(0xFFA9583E),
    onAccent: dark ? const Color(0xFF171411) : const Color(0xFFFFFFFF),
    accentWash: dark ? const Color(0x33DA7756) : const Color(0xFFF1E6DD),
    ctaBg: dark ? const Color(0xFFF0E8DC) : const Color(0xFF191816),
    ctaFg: dark ? const Color(0xFF171411) : const Color(0xFFFAF9F5),
    accentSoft: const Color(0xFFDA7756),
    bookLayout: true,
    warnBg: dark ? _warnBgDark : _warnBgLight,
    warnFg: dark ? _warnFgDark : _warnFgLight,
    warnLine: dark ? _warnLineDark : _warnLineLight,
    radiusS: 8,
    radiusM: 12,
    radiusL: 16,
    borderWidth: 1,
    displayFontFamily: 'Georgia',
    titleSize: 19,
    bodySize: 15,
    metaSize: 11.5,
    bodyHeight: 1.65,
    metaLetterSpacing: 0.7,
    displaySize: 34,
    overlineSize: 10.5,
    titleWeight: FontWeight.w500,
    strongWeight: FontWeight.w600,
    shadowPanel: const <BoxShadow>[],
    shadowFloat: dark
        ? const <BoxShadow>[
            BoxShadow(
              color: Color(0x33000000),
              blurRadius: 18,
              offset: Offset(0, 6),
            ),
          ]
        : const <BoxShadow>[
            BoxShadow(
              color: Color(0x0D191816),
              blurRadius: 16,
              offset: Offset(0, 6),
            ),
          ],
    // 浅色暖纸保留轻量缓存纸纹（RepaintBoundary + shouldRepaint=false）
    texture: dark
        ? null
        : const TextureSpec(
            asset: 'assets/textures/paper_2px.png',
            opacity: 0.24,
            tileSize: 2,
          ),
    useDarkCoursePalette: dark,
    fast: const Duration(milliseconds: 140),
    ease: Curves.easeOutCubic,
  );
}

/// 取某套主题在某亮度下的 token。
YunongTokens tokensFor(AppThemeId id, Brightness brightness) {
  switch (id) {
    case AppThemeId.deepGlass:
      return _tokensDeepSlate(brightness);
    case AppThemeId.paperCoral:
      return _tokensWarmPaper(brightness);
    case AppThemeId.minimalBlack:
      return _tokensStudio(brightness);
  }
}

/// 组装 ThemeData：视觉参数全部由 [YunongTokens] 驱动。
ThemeData buildTheme(
  AppThemeId id,
  Brightness brightness, {
  GlassMode glassMode = GlassMode.off,
}) {
  YunongTokens t = tokensFor(id, brightness);
  if (t.glass != null) {
    t = t.withGlass(
      glassMode == GlassMode.off ? null : glassSpecFor(glassMode, t.glass!),
    );
  }
  final ThemeData base = ThemeData(brightness: brightness, useMaterial3: true);
  final DialogThemeData solidDialog = DialogThemeData(
    backgroundColor: t.surface,
    surfaceTintColor: Colors.transparent,
    barrierColor: Colors.black54,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(t.radiusL),
      side: BorderSide(color: t.hairline, width: t.borderWidth),
    ),
  );
  final ColorScheme scheme = ColorScheme.fromSeed(
    seedColor: t.accent,
    brightness: brightness,
  ).copyWith(
    primary: t.accent,
    onPrimary: t.onAccent,
    primaryContainer: t.accentWash,
    onPrimaryContainer: t.ink,
    surface: t.canvas,
    onSurface: t.ink,
    onSurfaceVariant: t.inkSoft,
    surfaceContainerLowest: t.canvas,
    surfaceContainerLow: t.surface,
    surfaceContainer: t.surface,
    surfaceContainerHigh: t.surfaceAlt,
    surfaceContainerHighest: t.surfaceAlt,
    outline: t.controlBorder,
    outlineVariant: t.hairline,
    error: brightness == Brightness.dark
        ? const Color(0xFFFFB4AB)
        : const Color(0xFFBA1A1A),
  );

  final List<String>? serifFallback = t.displayFontFamily == null
      ? null
      : const <String>['Source Han Serif SC', 'Songti SC', 'SimSun', 'serif'];

  TextStyle scaled(
    TextStyle? baseStyle,
    double size,
    FontWeight weight,
    double height,
  ) {
    return (baseStyle ?? const TextStyle()).copyWith(
      fontSize: size,
      fontWeight: weight,
      height: height,
      color: t.ink,
      letterSpacing: null,
    );
  }

  final TextTheme text = base.textTheme.copyWith(
    displayLarge: scaled(base.textTheme.displayLarge, 56, t.titleWeight, 1.08),
    displayMedium: scaled(base.textTheme.displayMedium, 44, t.titleWeight, 1.12),
    displaySmall:
        scaled(base.textTheme.displaySmall, t.displaySize, t.titleWeight, 1.18),
    headlineLarge:
        scaled(base.textTheme.headlineLarge, t.titleSize + 8, t.titleWeight, 1.22),
    headlineMedium:
        scaled(base.textTheme.headlineMedium, t.titleSize + 4, t.titleWeight, 1.26),
    headlineSmall:
        scaled(base.textTheme.headlineSmall, t.titleSize, t.titleWeight, 1.3),
    titleLarge:
        scaled(base.textTheme.titleLarge, t.bodySize + 3, t.titleWeight, 1.34),
    titleMedium:
        scaled(base.textTheme.titleMedium, t.bodySize + 1, t.titleWeight, 1.36),
    titleSmall:
        scaled(base.textTheme.titleSmall, t.bodySize, t.strongWeight, 1.4),
    bodyLarge: scaled(
      base.textTheme.bodyLarge,
      t.bodySize + 1,
      FontWeight.w400,
      t.bodyHeight,
    ).copyWith(color: t.bodyText),
    bodyMedium: scaled(
      base.textTheme.bodyMedium,
      t.bodySize,
      FontWeight.w400,
      t.bodyHeight,
    ).copyWith(color: t.bodyText),
    bodySmall:
        scaled(base.textTheme.bodySmall, t.metaSize + 1, FontWeight.w400, 1.5),
    labelLarge:
        scaled(base.textTheme.labelLarge, t.bodySize - 1, t.strongWeight, 1.2),
    labelMedium:
        scaled(base.textTheme.labelMedium, t.metaSize, FontWeight.w500, 1.3),
    labelSmall:
        scaled(base.textTheme.labelSmall, t.overlineSize, FontWeight.w600, 1.3)
            .copyWith(letterSpacing: t.metaLetterSpacing),
  ).apply(bodyColor: t.ink, displayColor: t.ink);

  final TextTheme serifText = text.apply(
    fontFamily: t.displayFontFamily,
    fontFamilyFallback: serifFallback,
  );
  final TextTheme finalText = t.displayFontFamily == null
      ? text
      : text.copyWith(
          displayLarge: serifText.displayLarge,
          displayMedium: serifText.displayMedium,
          displaySmall: serifText.displaySmall,
          headlineLarge: serifText.headlineLarge,
          headlineMedium: serifText.headlineMedium,
          headlineSmall: serifText.headlineSmall,
          titleLarge: serifText.titleLarge,
          titleMedium: serifText.titleMedium,
        );

  return base.copyWith(
    colorScheme: scheme,
    scaffoldBackgroundColor:
        t.canvasGradient == null ? t.canvas : Colors.transparent,
    canvasColor: t.canvas,
    cardColor: t.surface,
    dividerColor: t.hairline,
    hoverColor: t.surfaceAlt.withValues(alpha: 0.72),
    splashFactory: InkSparkle.splashFactory,
    textTheme: finalText,
    primaryTextTheme: finalText,
    extensions: <ThemeExtension<dynamic>>[t],
    appBarTheme: AppBarTheme(
      backgroundColor: t.canvas,
      foregroundColor: t.ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: finalText.titleLarge,
      iconTheme: IconThemeData(color: t.inkSoft, size: 20),
    ),
    drawerTheme: DrawerThemeData(
      backgroundColor: t.surface,
      surfaceTintColor: Colors.transparent,
    ),
    iconTheme: IconThemeData(color: t.inkSoft, size: 20),
    dividerTheme: DividerThemeData(
      color: t.hairline,
      thickness: t.borderWidth,
      space: t.borderWidth,
    ),
    listTileTheme: ListTileThemeData(
      textColor: t.ink,
      iconColor: t.inkSoft,
      selectedColor: t.ink,
      selectedTileColor: t.accentWash,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(t.radiusS),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: t.ctaBg,
        foregroundColor: t.ctaFg,
        elevation: 0,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(t.radiusS),
        ),
        minimumSize: const Size(0, 38),
        textStyle: finalText.labelLarge,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: t.ink,
        side: BorderSide(color: t.controlBorder, width: t.borderWidth),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(t.radiusS),
        ),
        minimumSize: const Size(0, 38),
        textStyle: finalText.labelLarge,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: t.inkSoft,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(t.radiusS),
        ),
        textStyle: finalText.labelLarge,
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((Set<WidgetState> states) {
        return states.contains(WidgetState.selected) ? t.onAccent : t.inkSoft;
      }),
      trackColor: WidgetStateProperty.resolveWith((Set<WidgetState> states) {
        return states.contains(WidgetState.selected) ? t.accent : t.surfaceAlt;
      }),
      trackOutlineColor: WidgetStatePropertyAll<Color>(t.controlBorder),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: t.surface,
      hintStyle: TextStyle(color: t.inkFaint, fontSize: t.bodySize),
      labelStyle: TextStyle(color: t.inkSoft, fontSize: t.bodySize - 1),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(t.radiusS),
        borderSide: BorderSide(color: t.controlBorder, width: t.borderWidth),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(t.radiusS),
        borderSide:
            BorderSide(color: t.focusRing, width: t.borderWidth + 0.5),
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(t.radiusS),
        borderSide: BorderSide(color: t.controlBorder, width: t.borderWidth),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: t.ink,
      contentTextStyle: TextStyle(color: t.canvas, fontSize: t.bodySize - 0.5),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(t.radiusS),
      ),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: t.accent),
    dialogTheme: solidDialog,
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: t.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(t.radiusL)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(t.radiusM),
        side: BorderSide(color: t.hairline, width: t.borderWidth),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: t.ink,
        borderRadius: BorderRadius.circular(6),
      ),
      textStyle: TextStyle(color: t.canvas, fontSize: 12),
    ),
  );
}
