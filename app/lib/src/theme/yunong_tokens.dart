// 主题 token：**所有视觉参数的唯一来源**。
//
// 分两层：
//   1. 可变层（背景 / 表面 / 文字 / 边框 / 强调色 / 圆角 / 字阶 / 阴影）：随主题与明暗实时切换；
//   2. 不可变层（课程块色相）：只随 `useDarkCoursePalette` 切明暗档，色相映射永远稳定。

import 'package:flutter/material.dart';

import '../l10n/strings.dart';

/// 玻璃参数（仅在深海夜幕且显式启用模糊档位时生效；默认关闭，零 BackdropFilter 开销）。
@immutable
class GlassSpec {
  const GlassSpec({
    required this.blurSigma,
    required this.tint,
    required this.highlightTop,
    required this.allowBackdropFilter,
    this.innerGlow,
    this.saturate = 1.0,
  });

  final double blurSigma;
  final Color tint;
  final Color highlightTop;
  final LinearGradient? innerGlow;
  final bool allowBackdropFilter;
  final double saturate;
}

/// 纸纹规格（可选轻质平铺，单次 drawRect 缓存）。
@immutable
class TextureSpec {
  const TextureSpec({
    required this.asset,
    required this.opacity,
    required this.tileSize,
  });

  final String asset;
  final double opacity;
  final double tileSize;
}

/// v2 统一视觉设计令牌。
@immutable
class YunongTokens extends ThemeExtension<YunongTokens> {
  const YunongTokens({
    required this.canvas,
    required this.surface,
    required this.surfaceAlt,
    required this.ink,
    required this.inkSoft,
    required this.inkFaint,
    required this.hairline,
    required this.controlBorder,
    required this.focusRing,
    required this.accent,
    required this.onAccent,
    required this.accentWash,
    required this.warnBg,
    required this.warnFg,
    required this.warnLine,
    required this.radiusS,
    required this.radiusM,
    required this.radiusL,
    required this.borderWidth,
    required this.titleSize,
    required this.bodySize,
    required this.metaSize,
    required this.bodyHeight,
    required this.metaLetterSpacing,
    required this.titleWeight,
    required this.strongWeight,
    required this.shadowPanel,
    required this.shadowFloat,
    required this.useDarkCoursePalette,
    required this.fast,
    required this.ease,
    this.displayFontFamily,
    this.glass,
    this.texture,
    this.canvasGradient,
    this.appBarElevation = 0,
    Color? bodyText,
    Color? ctaBg,
    Color? ctaFg,
    Color? accentSoft,
    double? displaySize,
    double? overlineSize,
    this.bookLayout = false,
  })  : _bodyText = bodyText,
        _ctaBg = ctaBg,
        _ctaFg = ctaFg,
        _accentSoft = accentSoft,
        _displaySize = displaySize,
        _overlineSize = overlineSize;

  // ── 1. 颜色（可变层） ───────────────────────────────────────────
  final Color canvas;
  final Color surface;
  final Color surfaceAlt;
  final Color ink;
  final Color inkSoft;
  final Color inkFaint;
  final Color hairline;
  final Color controlBorder;
  final Color focusRing;
  final Color accent;
  final Color onAccent;
  final Color accentWash;

  /// 语义提示色（琥珀警告，不与红色错误混淆）。
  final Color warnBg;
  final Color warnFg;
  final Color warnLine;

  // ── 2. 形状 ────────────────────────────────────────────────────
  final double radiusS;
  final double radiusM;
  final double radiusL;
  final double borderWidth;
  final double appBarElevation;

  // ── 3. 字体 ────────────────────────────────────────────────────
  final String? displayFontFamily;
  final double titleSize;
  final double bodySize;
  final double metaSize;
  final double bodyHeight;
  final double metaLetterSpacing;
  final FontWeight titleWeight;
  final FontWeight strongWeight;

  // ── 4. 深度 ────────────────────────────────────────────────────
  final List<BoxShadow> shadowPanel;
  final List<BoxShadow> shadowFloat;

  // ── 5. 特效 ────────────────────────────────────────────────────
  final GlassSpec? glass;
  final TextureSpec? texture;
  final Gradient? canvasGradient;

  // ── 6. 排版增强层 ──────────────────────────────────────────────
  final Color? _bodyText;
  final Color? _ctaBg;
  final Color? _ctaFg;
  final Color? _accentSoft;
  final double? _displaySize;
  final double? _overlineSize;

  double get displaySize => _displaySize ?? titleSize + 12;
  double get overlineSize => _overlineSize ?? 10;

  /// 暖纸书卷模式：助手消息无背景卡片，用户消息呈现为柔和批注。
  final bool bookLayout;

  Color get bodyText => _bodyText ?? ink;
  Color get ctaBg => _ctaBg ?? accent;
  Color get ctaFg => _ctaFg ?? onAccent;
  Color? get accentSoft => _accentSoft;

  // ── 7. 不可变层：课程色相只切明暗档 ──────────────────────────────
  final bool useDarkCoursePalette;

  // ── 8. 动效（克制 120–150ms） ──────────────────────────────────
  final Duration fast;
  final Curve ease;

  Color get inkOnGlass => glass == null ? ink : const Color(0xFFF2F6FF);

  @override
  YunongTokens copyWith({
    Color? canvas,
    Color? surface,
    Color? surfaceAlt,
    Color? ink,
    Color? inkSoft,
    Color? inkFaint,
    Color? hairline,
    Color? controlBorder,
    Color? focusRing,
    Color? accent,
    Color? onAccent,
    Color? accentWash,
    Color? warnBg,
    Color? warnFg,
    Color? warnLine,
    double? radiusS,
    double? radiusM,
    double? radiusL,
    double? borderWidth,
    double? appBarElevation,
    String? displayFontFamily,
    double? titleSize,
    double? bodySize,
    double? metaSize,
    double? bodyHeight,
    double? metaLetterSpacing,
    FontWeight? titleWeight,
    FontWeight? strongWeight,
    List<BoxShadow>? shadowPanel,
    List<BoxShadow>? shadowFloat,
    GlassSpec? glass,
    TextureSpec? texture,
    Gradient? canvasGradient,
    Color? bodyText,
    Color? ctaBg,
    Color? ctaFg,
    Color? accentSoft,
    double? displaySize,
    double? overlineSize,
    bool? bookLayout,
    bool? useDarkCoursePalette,
    Duration? fast,
    Curve? ease,
  }) {
    return YunongTokens(
      canvas: canvas ?? this.canvas,
      surface: surface ?? this.surface,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      ink: ink ?? this.ink,
      inkSoft: inkSoft ?? this.inkSoft,
      inkFaint: inkFaint ?? this.inkFaint,
      hairline: hairline ?? this.hairline,
      controlBorder: controlBorder ?? this.controlBorder,
      focusRing: focusRing ?? this.focusRing,
      accent: accent ?? this.accent,
      onAccent: onAccent ?? this.onAccent,
      accentWash: accentWash ?? this.accentWash,
      warnBg: warnBg ?? this.warnBg,
      warnFg: warnFg ?? this.warnFg,
      warnLine: warnLine ?? this.warnLine,
      radiusS: radiusS ?? this.radiusS,
      radiusM: radiusM ?? this.radiusM,
      radiusL: radiusL ?? this.radiusL,
      borderWidth: borderWidth ?? this.borderWidth,
      appBarElevation: appBarElevation ?? this.appBarElevation,
      displayFontFamily: displayFontFamily ?? this.displayFontFamily,
      titleSize: titleSize ?? this.titleSize,
      bodySize: bodySize ?? this.bodySize,
      metaSize: metaSize ?? this.metaSize,
      bodyHeight: bodyHeight ?? this.bodyHeight,
      metaLetterSpacing: metaLetterSpacing ?? this.metaLetterSpacing,
      titleWeight: titleWeight ?? this.titleWeight,
      strongWeight: strongWeight ?? this.strongWeight,
      shadowPanel: shadowPanel ?? this.shadowPanel,
      shadowFloat: shadowFloat ?? this.shadowFloat,
      glass: glass ?? this.glass,
      texture: texture ?? this.texture,
      canvasGradient: canvasGradient ?? this.canvasGradient,
      bodyText: bodyText ?? _bodyText,
      ctaBg: ctaBg ?? _ctaBg,
      ctaFg: ctaFg ?? _ctaFg,
      accentSoft: accentSoft ?? _accentSoft,
      displaySize: displaySize ?? _displaySize,
      overlineSize: overlineSize ?? _overlineSize,
      bookLayout: bookLayout ?? this.bookLayout,
      useDarkCoursePalette: useDarkCoursePalette ?? this.useDarkCoursePalette,
      fast: fast ?? this.fast,
      ease: ease ?? this.ease,
    );
  }

  /// 用指定的玻璃参数替换（传 null = 去掉玻璃）。
  YunongTokens withGlass(GlassSpec? glass) => YunongTokens(
        canvas: canvas,
        surface: surface,
        surfaceAlt: surfaceAlt,
        ink: ink,
        inkSoft: inkSoft,
        inkFaint: inkFaint,
        hairline: hairline,
        controlBorder: controlBorder,
        focusRing: focusRing,
        accent: accent,
        onAccent: onAccent,
        accentWash: accentWash,
        warnBg: warnBg,
        warnFg: warnFg,
        warnLine: warnLine,
        radiusS: radiusS,
        radiusM: radiusM,
        radiusL: radiusL,
        borderWidth: borderWidth,
        appBarElevation: appBarElevation,
        displayFontFamily: displayFontFamily,
        titleSize: titleSize,
        bodySize: bodySize,
        metaSize: metaSize,
        bodyHeight: bodyHeight,
        metaLetterSpacing: metaLetterSpacing,
        titleWeight: titleWeight,
        strongWeight: strongWeight,
        shadowPanel: shadowPanel,
        shadowFloat: shadowFloat,
        glass: glass,
        texture: texture,
        canvasGradient: canvasGradient,
        bodyText: _bodyText,
        ctaBg: _ctaBg,
        ctaFg: _ctaFg,
        accentSoft: _accentSoft,
        displaySize: _displaySize,
        overlineSize: _overlineSize,
        bookLayout: bookLayout,
        useDarkCoursePalette: useDarkCoursePalette,
        fast: fast,
        ease: ease,
      );

  @override
  YunongTokens lerp(ThemeExtension<YunongTokens>? other, double t) {
    if (other is! YunongTokens) {
      return this;
    }
    Color c(Color a, Color b) => Color.lerp(a, b, t)!;
    double d(double a, double b) => a + (b - a) * t;
    return YunongTokens(
      canvas: c(canvas, other.canvas),
      surface: c(surface, other.surface),
      surfaceAlt: c(surfaceAlt, other.surfaceAlt),
      ink: c(ink, other.ink),
      inkSoft: c(inkSoft, other.inkSoft),
      inkFaint: c(inkFaint, other.inkFaint),
      hairline: c(hairline, other.hairline),
      controlBorder: c(controlBorder, other.controlBorder),
      focusRing: c(focusRing, other.focusRing),
      accent: c(accent, other.accent),
      onAccent: c(onAccent, other.onAccent),
      accentWash: c(accentWash, other.accentWash),
      warnBg: c(warnBg, other.warnBg),
      warnFg: c(warnFg, other.warnFg),
      warnLine: c(warnLine, other.warnLine),
      radiusS: d(radiusS, other.radiusS),
      radiusM: d(radiusM, other.radiusM),
      radiusL: d(radiusL, other.radiusL),
      borderWidth: d(borderWidth, other.borderWidth),
      appBarElevation: d(appBarElevation, other.appBarElevation),
      displayFontFamily: t < 0.5 ? displayFontFamily : other.displayFontFamily,
      titleSize: d(titleSize, other.titleSize),
      bodySize: d(bodySize, other.bodySize),
      metaSize: d(metaSize, other.metaSize),
      bodyHeight: d(bodyHeight, other.bodyHeight),
      metaLetterSpacing: d(metaLetterSpacing, other.metaLetterSpacing),
      titleWeight: t < 0.5 ? titleWeight : other.titleWeight,
      strongWeight: t < 0.5 ? strongWeight : other.strongWeight,
      shadowPanel:
          BoxShadow.lerpList(shadowPanel, other.shadowPanel, t) ??
              const <BoxShadow>[],
      shadowFloat:
          BoxShadow.lerpList(shadowFloat, other.shadowFloat, t) ??
              const <BoxShadow>[],
      glass: t < 0.5 ? glass : other.glass,
      texture: t < 0.5 ? texture : other.texture,
      canvasGradient: t < 0.5 ? canvasGradient : other.canvasGradient,
      bodyText: Color.lerp(bodyText, other.bodyText, t),
      ctaBg: Color.lerp(ctaBg, other.ctaBg, t),
      ctaFg: Color.lerp(ctaFg, other.ctaFg, t),
      accentSoft: Color.lerp(_accentSoft, other._accentSoft, t),
      displaySize: d(displaySize, other.displaySize),
      overlineSize: d(overlineSize, other.overlineSize),
      bookLayout: t < 0.5 ? bookLayout : other.bookLayout,
      useDarkCoursePalette:
          t < 0.5 ? useDarkCoursePalette : other.useDarkCoursePalette,
      fast: fast,
      ease: ease,
    );
  }
}

/// 环形阴影（1px 无模糊描边），不占布局且天然跟随 borderRadius。
List<BoxShadow> ringShadow(Color color, {double width = 1}) => <BoxShadow>[
      BoxShadow(color: color, spreadRadius: width, blurRadius: 0),
    ];

/// 取当前主题的 token；无 ThemeExtension 时兜底 `kTokensALight`。
extension YunongTokensContext on BuildContext {
  YunongTokens get tokens =>
      Theme.of(this).extension<YunongTokens>() ?? kTokensALight;
}

/// v2 默认主题「澄明现代 · 浅色」token 常量。
///
/// 柔和米灰画布 + 纯白卡片表面 + 克制深青绿强调色，零毛玻璃开销。
const YunongTokens kTokensALight = YunongTokens(
  canvas: Color(0xFFFBFBFA),
  surface: Color(0xFFFFFFFF),
  surfaceAlt: Color(0xFFF2F3F0),
  ink: Color(0xFF181A1B),
  bodyText: Color(0xFF2D3134),
  inkSoft: Color(0xFF5E646B),
  inkFaint: Color(0xFF8B929A),
  hairline: Color(0xFFE7E9E6),
  controlBorder: Color(0xFFD5D9D5),
  focusRing: Color(0xFF2F5D50),
  accent: Color(0xFF2F5D50),
  onAccent: Color(0xFFFFFFFF),
  accentWash: Color(0xFFEAF2EF),
  ctaBg: Color(0xFF1F2421),
  ctaFg: Color(0xFFFBFBFA),
  warnBg: Color(0xFFFFF4D6),
  warnFg: Color(0xFF5C4400),
  warnLine: Color(0xFFE8CE85),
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
      color: Color(0x0D181A1B),
      blurRadius: 18,
      offset: Offset(0, 6),
    ),
  ],
  useDarkCoursePalette: false,
  fast: Duration(milliseconds: 140),
  ease: Curves.easeOutCubic,
);

/// 玻璃质感档位（默认 `off` 以保证全平台零 BackdropFilter 开销）。
enum GlassMode {
  auto,
  frosted,
  liquid,
  fluid,
  off;

  String get label {
    switch (this) {
      case GlassMode.auto:
        return ThemeS.glassAuto;
      case GlassMode.frosted:
        return ThemeS.glassFrosted;
      case GlassMode.liquid:
        return ThemeS.glassLiquid;
      case GlassMode.fluid:
        return ThemeS.glassFluid;
      case GlassMode.off:
        return ThemeS.glassOff;
    }
  }

  String get storageValue => name;

  static GlassMode fromStorage(String? value) {
    for (final GlassMode mode in GlassMode.values) {
      if (mode.name == value) {
        return mode;
      }
    }
    return GlassMode.off;
  }
}

extension GlassSpecX on GlassSpec {
  GlassSpec copyWith({
    double? blurSigma,
    Color? tint,
    Color? highlightTop,
    LinearGradient? innerGlow,
    bool? allowBackdropFilter,
    double? saturate,
  }) {
    return GlassSpec(
      blurSigma: blurSigma ?? this.blurSigma,
      tint: tint ?? this.tint,
      highlightTop: highlightTop ?? this.highlightTop,
      innerGlow: innerGlow ?? this.innerGlow,
      allowBackdropFilter: allowBackdropFilter ?? this.allowBackdropFilter,
      saturate: saturate ?? this.saturate,
    );
  }
}

/// 按档位给出玻璃参数（`off` 由 `buildTheme` 直接置 null，不构造 BackdropFilter）。
GlassSpec glassSpecFor(GlassMode mode, GlassSpec base) {
  switch (mode) {
    case GlassMode.frosted:
      return base.copyWith(blurSigma: 18, allowBackdropFilter: true, innerGlow: null);
    case GlassMode.liquid:
      return base.copyWith(
        blurSigma: 0,
        allowBackdropFilter: false,
        innerGlow: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[Color(0x2EFFFFFF), Color(0x08FFFFFF), Color(0x145B87F5)],
          stops: <double>[0.0, 0.55, 1.0],
        ),
      );
    case GlassMode.fluid:
      return base.copyWith(blurSigma: 24, allowBackdropFilter: true, innerGlow: null);
    case GlassMode.off:
    case GlassMode.auto:
      return base.copyWith(allowBackdropFilter: true, innerGlow: null);
  }
}
