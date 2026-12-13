import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

/// One step of the spotlight guide: highlights the widget bound to
/// [targetKey] with a cutout in the scrim and shows a tooltip bubble.
class TourStep {
  const TourStep({
    required this.targetKey,
    required this.title,
    required this.description,
    this.padding = 12,
  });

  final GlobalKey targetKey;
  final String title;
  final String description;

  /// Extra space around the highlighted widget (size of the "hole").
  final double padding;
}

/// Pushes a full-screen spotlight guide over the current screen. Returns when
/// the guide is dismissed (Done/Skip) or when the underlying route pops.
Future<void> showSpotlightTour(BuildContext context, List<TourStep> steps) {
  return Navigator.of(context).push(
    PageRouteBuilder<void>(
      opaque: false,
      transitionDuration: const Duration(milliseconds: 220),
      reverseTransitionDuration: const Duration(milliseconds: 160),
      pageBuilder: (_, __, ___) => _SpotlightTour(steps: steps),
      transitionsBuilder: (_, animation, __, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );
}

class _SpotlightTour extends StatefulWidget {
  const _SpotlightTour({required this.steps});

  final List<TourStep> steps;

  @override
  State<_SpotlightTour> createState() => _SpotlightTourState();
}

class _SpotlightTourState extends State<_SpotlightTour>
    with SingleTickerProviderStateMixin {
  int _index = 0;
  Rect? _target;
  Rect? _previous;

  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
  );

  TourStep get _step => widget.steps[_index];

  @override
  void initState() {
    super.initState();
    _anim.forward();
    _scheduleMeasure();
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  Rect? _measure() {
    final ctx = _step.targetKey.currentContext;
    if (ctx == null) return null;
    final box = ctx.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  void _scheduleMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final r = _measure();
      if (r != null && r != _target) {
        setState(() => _target = r);
      }
      _scheduleMeasure();
    });
  }

  void _next() {
    if (_index >= widget.steps.length - 1) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _previous = _target;
      _index += 1;
    });
    _anim.forward(from: 0);
  }

  Rect? _cutoutRect(double t) {
    final target = _target;
    if (target == null) return null;
    final p = _step.padding;
    final from = (_previous ?? target).inflate(p);
    final to = target.inflate(p);
    return t < 1.0 ? Rect.lerp(from, to, Curves.easeOutCubic.transform(t)) : to;
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: AnimatedBuilder(
        animation: _anim,
        builder: (context, _) {
          final t = _anim.value;
          final cutout = _cutoutRect(t);
          return Stack(
            children: [
              Positioned.fill(
                child: CustomPaint(
                  painter: _TourPainter(cutout: cutout, opacity: t),
                ),
              ),
              if (cutout != null) _buildBubble(size, cutout),
              Positioned(left: 0, right: 0, bottom: 28, child: _buildDots()),
            ],
          );
        },
      ),
    );
  }

  Widget _buildBubble(Size size, Rect cutout) {
    final bubbleWidth = size.width < 272.0 ? size.width - 32.0 : 264.0;
    final left = (cutout.center.dx - bubbleWidth / 2).clamp(
      16.0,
      size.width - bubbleWidth - 16.0,
    );
    final above = cutout.top > 190;
    final caretX = (cutout.center.dx - left - 7.0).clamp(
      18.0,
      bubbleWidth - 18.0,
    );
    final caret = SizedBox(
      width: double.infinity,
      child: Align(
        alignment: Alignment(
          (-1.0 + (2.0 * caretX) / bubbleWidth).clamp(-1, 1),
          0,
        ),
        child: CustomPaint(
          size: const Size(14, 7),
          painter: _CaretPainter(
            color: GraphiteColors.module,
            pointingUp: !above,
          ),
        ),
      ),
    );
    final indexLabel =
        '${(_index + 1).toString().padLeft(2, '0')}/'
        '${widget.steps.length.toString().padLeft(2, '0')}';

    final body = Container(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      decoration: BoxDecoration(
        color: GraphiteColors.module,
        borderRadius: BorderRadius.circular(GraphiteRadii.module),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                indexLabel,
                style: GraphiteType.monoIndex(color: GraphiteColors.secondary),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(_step.title, style: GraphiteType.moduleHead()),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            _step.description,
            style: GraphiteType.body(
              color: GraphiteColors.secondary,
              fontSize: 14,
            ),
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 14),
          GraphitePillPair.compact(
            ghostLabel: AppLocalizations.of(context).skip,
            onGhost: () => Navigator.of(context).pop(),
            primaryLabel: _index == widget.steps.length - 1
                ? AppLocalizations.of(context).done
                : AppLocalizations.of(context).next,
            onPrimary: _next,
          ),
        ],
      ),
    );

    final maxOffset = size.height - 220.0 - 48.0;
    return Positioned(
      left: left,
      width: bubbleWidth,
      top: above ? null : math.min(cutout.bottom + 12, maxOffset),
      bottom: above ? math.min(size.height - cutout.top + 12, maxOffset) : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: above ? [body, caret] : [caret, body],
      ),
    );
  }

  /// 7pt dot strip matching `DESIGN.md` Section 6.
  Widget _buildDots() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(widget.steps.length, (i) {
        final active = i == _index;
        final done = i < _index;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: active
                  ? GraphiteColors.teal
                  : (done ? GraphiteColors.text : Colors.transparent),
              border: !active && !done
                  ? Border.all(color: GraphiteColors.outline, width: 1)
                  : null,
            ),
          ),
        );
      }),
    );
  }
}

class _TourPainter extends CustomPainter {
  _TourPainter({required this.cutout, required this.opacity});

  final Rect? cutout;
  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = GraphiteColors.canvas.withValues(alpha: 0.78 * opacity),
    );
    final c = cutout;
    if (c == null) return;
    final rrect = RRect.fromRectAndRadius(
      c,
      const Radius.circular(GraphiteRadii.module),
    );
    canvas.saveLayer(Offset.zero & size, Paint());
    canvas.drawRRect(rrect, Paint()..blendMode = BlendMode.clear);
    canvas.restore();
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = GraphiteColors.teal.withValues(alpha: 0.9 * opacity),
    );
  }

  @override
  bool shouldRepaint(_TourPainter oldDelegate) =>
      oldDelegate.cutout != cutout || oldDelegate.opacity != opacity;
}

class _CaretPainter extends CustomPainter {
  _CaretPainter({required this.color, required this.pointingUp});

  final Color color;
  final bool pointingUp;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final path = Path()
      ..moveTo(0, pointingUp ? size.height : 0)
      ..lineTo(size.width / 2, pointingUp ? 0 : size.height)
      ..lineTo(size.width, pointingUp ? size.height : 0)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_CaretPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.pointingUp != pointingUp;
}
