import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// A round glass of water: the centrepiece of the screen.
///
/// [level] is how full it looks (0 to 1). The surface ripples while
/// [flowing]; it sits still otherwise, so an idle app costs nothing to draw.
class TankDial extends StatefulWidget {
  const TankDial({
    super.key,
    required this.level,
    required this.flowing,
    required this.enabled,
    this.size = 232,
    this.child,
  });

  final double level;
  final bool flowing;

  /// False while the pump can't be reached: the water drains of colour.
  final bool enabled;
  final double size;

  /// Shown in the middle of the dial.
  final Widget? child;

  @override
  State<TankDial> createState() => _TankDialState();
}

class _TankDialState extends State<TankDial>
    with SingleTickerProviderStateMixin {
  late final _ripple = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 3),
  );

  @override
  void initState() {
    super.initState();
    if (widget.flowing) _ripple.repeat();
  }

  @override
  void didUpdateWidget(TankDial old) {
    super.didUpdateWidget(old);
    if (widget.flowing == old.flowing) return;
    if (widget.flowing) {
      _ripple.repeat();
    } else {
      _ripple.stop();
    }
  }

  @override
  void dispose() {
    _ripple.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final water = widget.enabled ? scheme.primary : scheme.outline;
    return TweenAnimationBuilder<double>(
      tween: Tween(end: widget.level.clamp(0.0, 1.0)),
      duration: const Duration(milliseconds: 900),
      curve: Curves.easeOutCubic,
      builder: (context, level, child) => AnimatedBuilder(
        animation: _ripple,
        builder: (context, _) => CustomPaint(
          painter: _TankPainter(
            level: level,
            phase: _ripple.value * 2 * math.pi,
            water: water,
            glass: scheme.surfaceContainerHighest,
            rim: water.withValues(alpha: widget.enabled ? 0.55 : 0.35),
          ),
          child: child,
        ),
      ),
      child: SizedBox.square(
        dimension: widget.size,
        child: Center(child: widget.child),
      ),
    );
  }
}

class _TankPainter extends CustomPainter {
  const _TankPainter({
    required this.level,
    required this.phase,
    required this.water,
    required this.glass,
    required this.rim,
  });

  final double level;
  final double phase;
  final Color water;
  final Color glass;
  final Color rim;

  @override
  void paint(Canvas canvas, Size size) {
    final centre = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final outline = Path()
      ..addOval(Rect.fromCircle(center: centre, radius: radius));

    canvas.drawPath(outline, Paint()..color = glass.withValues(alpha: 0.5));

    canvas.save();
    canvas.clipPath(outline);
    final surface = size.height * (1 - level);
    // Two translucent layers a little out of step read as moving water, and
    // stay light enough for the text in the middle to remain legible.
    _drawWave(canvas, size, surface, phase + math.pi * 0.7, 5, 0.16);
    _drawWave(canvas, size, surface + 3, -phase, 4, 0.26);
    canvas.restore();

    canvas.drawCircle(
      centre,
      radius - 1,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = rim,
    );
  }

  void _drawWave(
    Canvas canvas,
    Size size,
    double surface,
    double shift,
    double height,
    double opacity,
  ) {
    final path = Path()..moveTo(0, size.height);
    for (var x = 0.0; x <= size.width; x += 2) {
      final angle = x / size.width * 2 * math.pi * 1.25 + shift;
      path.lineTo(x, surface + height * math.sin(angle));
    }
    path
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = water.withValues(alpha: opacity));
  }

  @override
  bool shouldRepaint(_TankPainter old) =>
      level != old.level ||
      phase != old.phase ||
      water != old.water ||
      glass != old.glass ||
      rim != old.rim;
}
