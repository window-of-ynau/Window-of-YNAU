// v2 轻量动效原语（克制 130–200ms、Curves.easeOutCubic、无花哨视差、零空闲 CPU 开销）。

import 'package:flutter/material.dart';

/// 桌面友好的平滑页面过渡路由（180ms 淡入 + 轻微横向滑动，避免生硬的 Android 推屏感）。
class SmoothPageRoute<T> extends PageRouteBuilder<T> {
  SmoothPageRoute({
    required WidgetBuilder builder,
    super.settings,
  }) : super(
          transitionDuration: const Duration(milliseconds: 180),
          reverseTransitionDuration: const Duration(milliseconds: 150),
          pageBuilder: (
            BuildContext context,
            Animation<double> animation,
            Animation<double> secondaryAnimation,
          ) =>
              builder(context),
          transitionsBuilder: (
            BuildContext context,
            Animation<double> animation,
            Animation<double> secondaryAnimation,
            Widget child,
          ) {
            if (MediaQuery.disableAnimationsOf(context)) {
              return child;
            }
            final Animation<double> curved = CurvedAnimation(
              parent: animation,
              curve: Curves.easeOutCubic,
              reverseCurve: Curves.easeInCubic,
            );
            return FadeTransition(
              opacity: curved,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0.025, 0),
                  end: Offset.zero,
                ).animate(curved),
                child: child,
              ),
            );
          },
        );
}

/// 轻柔缩放 + 淡入弹窗（160ms，带实心表面与柔和遮罩）。
Future<T?> showSmoothDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: const Color(0x66000000),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (
      BuildContext ctx,
      Animation<double> animation,
      Animation<double> secondaryAnimation,
    ) =>
        builder(ctx),
    transitionBuilder: (
      BuildContext ctx,
      Animation<double> animation,
      Animation<double> secondaryAnimation,
      Widget child,
    ) {
      if (MediaQuery.disableAnimationsOf(ctx)) {
        return child;
      }
      final Animation<double> curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.965, end: 1.0).animate(curved),
          child: child,
        ),
      );
    },
  );
}

/// 一次性轻柔入场（160ms 淡入 + 6px 轻落），用于消息气泡或空态，不重复触发。
class GentleEntrance extends StatefulWidget {
  const GentleEntrance({
    super.key,
    required this.child,
    this.duration = const Duration(milliseconds: 160),
    this.offsetY = 6,
    this.enabled = true,
  });

  final Widget child;
  final Duration duration;
  final double offsetY;
  final bool enabled;

  @override
  State<GentleEntrance> createState() => _GentleEntranceState();
}

class _GentleEntranceState extends State<GentleEntrance>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  Animation<double>? _curved;

  @override
  void initState() {
    super.initState();
    if (widget.enabled) {
      final AnimationController ctrl = AnimationController(
        vsync: this,
        duration: widget.duration,
      );
      _controller = ctrl;
      _curved = CurvedAnimation(parent: ctrl, curve: Curves.easeOutCubic);
      ctrl.forward();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Animation<double>? anim = _curved;
    if (anim == null || MediaQuery.disableAnimationsOf(context)) {
      return widget.child;
    }
    return FadeTransition(
      opacity: anim,
      child: AnimatedBuilder(
        animation: anim,
        child: widget.child,
        builder: (BuildContext context, Widget? child) {
          return Transform.translate(
            offset: Offset(0, widget.offsetY * (1 - anim.value)),
            child: child,
          );
        },
      ),
    );
  }
}

/// 干脆的按压微回弹包装（120ms 缩放至 0.975），适合主要按钮与发送键。
class TactilePress extends StatefulWidget {
  const TactilePress({
    super.key,
    required this.child,
    this.enabled = true,
    this.scale = 0.96,
  });

  final Widget child;
  final bool enabled;
  final double scale;

  @override
  State<TactilePress> createState() => _TactilePressState();
}

class _TactilePressState extends State<TactilePress> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (!widget.enabled || _pressed == value) {
      return;
    }
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _setPressed(true),
      onPointerUp: (_) => _setPressed(false),
      onPointerCancel: (_) => _setPressed(false),
      child: AnimatedScale(
        scale: _pressed ? widget.scale : 1.0,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
        child: widget.child,
      ),
    );
  }
}

/// 轻呼吸状态圆点：仅在 `pulsing == true`（如流式生成中）启动动画，空闲时 0 CPU。
class PulsingStatusDot extends StatefulWidget {
  const PulsingStatusDot({
    super.key,
    required this.color,
    this.size = 6,
    this.pulsing = false,
  });

  final Color color;
  final double size;
  final bool pulsing;

  @override
  State<PulsingStatusDot> createState() => _PulsingStatusDotState();
}

class _PulsingStatusDotState extends State<PulsingStatusDot>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;

  void _sync() {
    if (widget.pulsing) {
      final AnimationController ctrl = _controller ??= AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 950),
      );
      if (!ctrl.isAnimating) {
        ctrl.repeat(reverse: true);
      }
    } else {
      _controller?.stop();
    }
  }

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant PulsingStatusDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pulsing != widget.pulsing) {
      _sync();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AnimationController? ctrl = _controller;
    if (!widget.pulsing || ctrl == null || MediaQuery.disableAnimationsOf(context)) {
      return Container(
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
      );
    }
    return AnimatedBuilder(
      animation: ctrl,
      builder: (BuildContext context, Widget? _) {
        final double alpha = 0.4 + 0.6 * ctrl.value;
        return Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            color: widget.color.withValues(alpha: alpha),
            shape: BoxShape.circle,
          ),
        );
      },
    );
  }
}
