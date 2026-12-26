// v2 共享轻量工作台组件库（零第三方依赖、const 友好、低嵌套、有呼吸感）。

import 'package:flutter/material.dart';

import '../theme/yunong_tokens.dart';

/// 单行扁平页头：取代双层堆叠顶栏，支持左侧手机菜单、标题、居中分段切换与右侧操作。
class WorkbenchHeader extends StatelessWidget {
  const WorkbenchHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.center,
    this.actions = const <Widget>[],
    this.trailing,
    this.height = 52,
    this.showBottomBorder = true,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final Widget? center;
  final List<Widget> actions;
  final Widget? trailing;
  final double height;
  final bool showBottomBorder;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    final ThemeData theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: t.canvas,
        border: showBottomBorder
            ? Border(bottom: BorderSide(color: t.hairline, width: t.borderWidth))
            : null,
      ),
      child: SizedBox(
        height: height,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: <Widget>[
              if (leading != null) ...<Widget>[
                leading!,
                const SizedBox(width: 6),
              ],
              if (center == null)
                Expanded(
                  child: _HeaderTitle(
                    title: title,
                    subtitle: subtitle,
                    theme: theme,
                    tokens: t,
                  ),
                )
              else ...<Widget>[
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 200),
                  child: _HeaderTitle(
                    title: title,
                    subtitle: subtitle,
                    theme: theme,
                    tokens: t,
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: center!,
                  ),
                ),
              ],
              if (actions.isNotEmpty) ...<Widget>[
                const SizedBox(width: 8),
                ...actions,
              ],
              if (trailing != null) ...<Widget>[
                const SizedBox(width: 4),
                trailing!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _HeaderTitle extends StatelessWidget {
  const _HeaderTitle({
    required this.title,
    required this.subtitle,
    required this.theme,
    required this.tokens,
  });

  final String title;
  final String? subtitle;
  final ThemeData theme;
  final YunongTokens tokens;

  @override
  Widget build(BuildContext context) {
    if (subtitle == null || subtitle!.isEmpty) {
      return Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.titleMedium?.copyWith(
          color: tokens.ink,
          fontWeight: tokens.strongWeight,
        ),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Flexible(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium?.copyWith(
              color: tokens.ink,
              fontWeight: tokens.strongWeight,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            subtitle!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: tokens.inkSoft),
          ),
        ),
      ],
    );
  }
}

/// 分段切换项描述。
@immutable
class SegmentedTabItem<T> {
  const SegmentedTabItem({
    required this.value,
    required this.label,
    this.icon,
    this.itemKey,
  });

  final T value;
  final String label;
  final IconData? icon;
  final Key? itemKey;
}

/// 扁平分段切换条（140ms 干脆微反馈，窄屏自动横向滚动不溢出）。
class WorkbenchSegmentedTabs<T> extends StatelessWidget {
  const WorkbenchSegmentedTabs({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelected,
    this.compact = false,
  });

  final List<SegmentedTabItem<T>> items;
  final T selected;
  final ValueChanged<T> onSelected;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: t.surfaceAlt,
          borderRadius: BorderRadius.circular(t.radiusS + 2),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (final SegmentedTabItem<T> item in items)
              _SegmentPill(
                key: item.itemKey,
                label: item.label,
                icon: item.icon,
                selected: item.value == selected,
                compact: compact,
                onTap: () => onSelected(item.value),
              ),
          ],
        ),
      ),
    );
  }
}

class _SegmentPill extends StatelessWidget {
  const _SegmentPill({
    super.key,
    required this.label,
    required this.selected,
    required this.compact,
    required this.onTap,
    this.icon,
  });

  final String label;
  final IconData? icon;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(t.radiusS),
          child: AnimatedContainer(
            duration: t.fast,
            curve: t.ease,
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 10 : 12,
              vertical: compact ? 5 : 6,
            ),
            decoration: BoxDecoration(
              color: selected ? t.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(t.radiusS),
              border: selected
                  ? Border.all(color: t.hairline, width: 1)
                  : Border.all(color: Colors.transparent, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (icon != null) ...<Widget>[
                  Icon(
                    icon,
                    size: 15,
                    color: selected ? t.accent : t.inkSoft,
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: compact ? 12.5 : 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? t.ink : t.inkSoft,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 居中限宽内容列：让宽屏阅读与表单保持舒适视距与留白。
class CenteredContentColumn extends StatelessWidget {
  const CenteredContentColumn({
    super.key,
    required this.child,
    this.maxWidth = 820,
    this.padding,
  });

  final Widget child;
  final double maxWidth;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final double width = MediaQuery.sizeOf(context).width;
    final EdgeInsetsGeometry resolvedPadding = padding ??
        EdgeInsets.symmetric(
          horizontal: width >= 840 ? 28 : 16,
          vertical: 16,
        );
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: resolvedPadding,
          child: child,
        ),
      ),
    );
  }
}

/// 克制的扁平内容块：白/深表面 + 1px 细线，避免多重嵌套边框。
class SurfaceSection extends StatelessWidget {
  const SurfaceSection({
    super.key,
    required this.child,
    this.title,
    this.subtitle,
    this.trailing,
    this.padding = const EdgeInsets.all(18),
    this.margin = EdgeInsets.zero,
  });

  final Widget child;
  final String? title;
  final String? subtitle;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: margin,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(t.radiusM),
          border: Border.all(color: t.hairline, width: t.borderWidth),
        ),
        child: Padding(
          padding: padding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (title != null || trailing != null) ...<Widget>[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: <Widget>[
                    if (title != null)
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              title!,
                              style: theme.textTheme.titleSmall?.copyWith(
                                color: t.ink,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (subtitle != null && subtitle!.isNotEmpty) ...<Widget>[
                              const SizedBox(height: 2),
                              Text(
                                subtitle!,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: t.inkSoft,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    if (trailing != null) trailing!,
                  ],
                ),
                const SizedBox(height: 14),
              ],
              child,
            ],
          ),
        ),
      ),
    );
  }
}

/// 语义状态色调。
enum StatusTone { neutral, accent, warning, danger }

/// 轻盈内联状态胶囊（小圆点 + 短文案，低视觉噪音）。
class StatusPill extends StatelessWidget {
  const StatusPill({
    super.key,
    required this.label,
    this.tone = StatusTone.neutral,
    this.showDot = true,
  });

  final String label;
  final StatusTone tone;
  final bool showDot;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    final ThemeData theme = Theme.of(context);
    final Color fg;
    final Color bg;
    final Color dot;
    switch (tone) {
      case StatusTone.accent:
        fg = t.accent;
        bg = t.accentWash;
        dot = t.accent;
      case StatusTone.warning:
        fg = t.warnFg;
        bg = t.warnBg;
        dot = t.warnFg;
      case StatusTone.danger:
        fg = theme.colorScheme.error;
        bg = theme.colorScheme.error.withValues(alpha: 0.12);
        dot = theme.colorScheme.error;
      case StatusTone.neutral:
        fg = t.inkSoft;
        bg = t.surfaceAlt;
        dot = t.inkFaint;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (showDot) ...<Widget>[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
            ),
            const SizedBox(width: 6),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: fg,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 统一的克制空态 / 错误态组件。
class EmptyStateView extends StatelessWidget {
  const EmptyStateView({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.action,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    final ThemeData theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: t.surfaceAlt,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(icon, size: 22, color: t.inkSoft),
              ),
              const SizedBox(height: 14),
              Text(
                title,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium?.copyWith(color: t.ink),
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  subtitle!,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(color: t.inkSoft),
                ),
              ],
              if (action != null) ...<Widget>[
                const SizedBox(height: 16),
                action!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}
