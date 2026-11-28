import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import '../theme/ob_tokens.dart';

/// Micro-interaction wrapper driven by Flutter SpringSimulation physics.
class SpringButton extends StatefulWidget {
  final Widget child;
  final VoidCallback? onPressed;
  final double pressedScale;
  final double hoverScale;
  final bool reduceMotion;

  const SpringButton({
    super.key,
    required this.child,
    this.onPressed,
    this.pressedScale = 0.93,
    this.hoverScale = 1.04,
    this.reduceMotion = false,
  });

  @override
  State<SpringButton> createState() => _SpringButtonState();
}

class _SpringButtonState extends State<SpringButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController.unbounded(vsync: this, value: 1.0);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _springTo(double target) {
    if (widget.reduceMotion) {
      _ctrl.value = target;
      return;
    }
    final sim = SpringSimulation(
      ObTokens.snappySpring,
      _ctrl.value,
      target,
      0.0,
    );
    _ctrl.animateWith(sim);
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: widget.onPressed != null
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) => _springTo(widget.hoverScale),
      onExit: (_) => _springTo(1.0),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => _springTo(widget.pressedScale),
        onTapUp: (_) {
          _springTo(widget.hoverScale);
          widget.onPressed?.call();
        },
        onTapCancel: () => _springTo(1.0),
        child: AnimatedBuilder(
          animation: _ctrl,
          builder: (context, child) => Transform.scale(
            scale: _ctrl.value,
            child: child,
          ),
          child: widget.child,
        ),
      ),
    );
  }
}
