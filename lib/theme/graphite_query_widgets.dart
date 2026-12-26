import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'graphite_query_tokens.dart';

/// Full-bleed `#141414` graphite canvas with a faint `24pt`, `0.5pt` `#1E2122`
/// square grid drawn strictly beneath modules.
class GraphiteGridBackdrop extends StatelessWidget {
  const GraphiteGridBackdrop({super.key});

  @override
  Widget build(BuildContext context) {
    return const Positioned.fill(
      child: RepaintBoundary(
        child: CustomPaint(painter: _GraphiteGridPainter()),
      ),
    );
  }
}

class _GraphiteGridPainter extends CustomPainter {
  const _GraphiteGridPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = GraphiteColors.canvas);

    final gridPaint = Paint()
      ..color = GraphiteColors.grid
      ..strokeWidth = 0.5
      ..isAntiAlias = false;

    const step = GraphiteSpacing.grid;
    for (double x = 0; x <= size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), gridPaint);
    }
    for (double y = 0; y <= size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }
  }

  @override
  bool shouldRepaint(_GraphiteGridPainter oldDelegate) => false;
}

/// Six-spoke asterisk (`✳`-style) glyph used in module headers, brand
/// markups, and empty states.
class GraphiteAsterisk extends StatelessWidget {
  final double size;
  final Color color;
  final double strokeWidth;

  const GraphiteAsterisk({
    super.key,
    this.size = 15,
    this.color = GraphiteColors.ink,
    this.strokeWidth = 1.4,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _AsteriskPainter(color: color, strokeWidth: strokeWidth),
      ),
    );
  }
}

class _AsteriskPainter extends CustomPainter {
  final Color color;
  final double strokeWidth;

  const _AsteriskPainter({required this.color, required this.strokeWidth});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) * 0.42;
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    for (var i = 0; i < 3; i++) {
      final angle = (math.pi / 2) + (i * math.pi / 3);
      final dx = math.cos(angle) * radius;
      final dy = math.sin(angle) * radius;
      canvas.drawLine(
        Offset(center.dx - dx, center.dy - dy),
        Offset(center.dx + dx, center.dy + dy),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_AsteriskPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.strokeWidth != strokeWidth;
}

/// Transparent 52pt navigation bar sitting directly on the 24pt drafting
/// grid with a single 1pt bottom hairline.
class GraphiteNavBar extends StatelessWidget {
  final String title;
  final Widget? leading;
  final bool showBack;
  final Widget? trailing;
  final VoidCallback? onTitleTap;
  final VoidCallback? onBack;

  const GraphiteNavBar({
    super.key,
    required this.title,
    this.leading,
    this.showBack = true,
    this.trailing,
    this.onTitleTap,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    final canPop = Navigator.of(context).canPop();
    final resolvedLeading =
        leading ??
        (showBack && canPop
            ? _OpacityPress(
                onTap: onBack ?? () => Navigator.of(context).maybePop(),
                child: const SizedBox(
                  width: 36,
                  height: 36,
                  child: Icon(
                    Icons.arrow_back_ios_new_rounded,
                    size: 18,
                    color: GraphiteColors.ink,
                  ),
                ),
              )
            : null);

    return Container(
      decoration: const BoxDecoration(
        border: Border(
          bottom: BorderSide(color: GraphiteColors.hairline, width: 1),
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: GraphiteSpacing.navBarHeight,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: GraphiteSpacing.margin - 4,
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Row(
                  children: [
                    if (resolvedLeading != null) resolvedLeading,
                    const Spacer(),
                    if (trailing != null) trailing!,
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 76),
                  child: _OpacityPress(
                    onTap: onTitleTap,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: GraphiteType.navTitle(),
                          ),
                        ),
                        if (onTitleTap != null) ...[
                          const SizedBox(width: 4),
                          const Icon(
                            Icons.keyboard_arrow_down_rounded,
                            size: 16,
                            color: GraphiteColors.secondary,
                          ),
                        ],
                      ],
                    ),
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

/// Editorial heading combining light sans copy with exactly one italic serif
/// accent word or phrase per screen.
class GraphiteAccentHeading extends StatelessWidget {
  final String leadingText;
  final String accentText;
  final String trailingText;
  final String? subtitle;
  final double fontSize;
  final double accentSize;
  final bool centered;

  const GraphiteAccentHeading({
    super.key,
    required this.leadingText,
    required this.accentText,
    this.trailingText = '',
    this.subtitle,
    this.fontSize = 30,
    this.accentSize = 34,
    this.centered = false,
  });

  @override
  Widget build(BuildContext context) {
    final baseStyle = fontSize >= 36
        ? GraphiteType.heroHeadline(fontSize: fontSize)
        : GraphiteType.threadTitle(fontSize: fontSize);
    final align = centered ? TextAlign.center : TextAlign.start;

    return Column(
      crossAxisAlignment: centered
          ? CrossAxisAlignment.center
          : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text.rich(
          TextSpan(
            children: [
              if (leadingText.isNotEmpty)
                TextSpan(text: leadingText, style: baseStyle),
              TextSpan(
                text: accentText,
                style: GraphiteType.accentSerif(fontSize: accentSize),
              ),
              if (trailingText.isNotEmpty)
                TextSpan(text: trailingText, style: baseStyle),
            ],
          ),
          textAlign: align,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (subtitle != null && subtitle!.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            subtitle!,
            textAlign: align,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: GraphiteType.meta(color: GraphiteColors.secondary),
          ),
        ],
      ],
    );
  }
}

/// Flat `#1F1F1F` module block with `14pt` radius, `18pt` default padding,
/// zero shadow, zero border, and optional collapsible header + single-line
/// Meta summary.
class GraphiteModule extends StatefulWidget {
  final Widget child;
  final String? title;
  final Widget? leading;
  final String? trailingMeta;
  final String? collapsedSummary;
  final bool collapsible;
  final bool initiallyExpanded;
  final Key? headerKey;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  const GraphiteModule({
    super.key,
    required this.child,
    this.title,
    this.leading,
    this.trailingMeta,
    this.collapsedSummary,
    this.collapsible = false,
    this.initiallyExpanded = true,
    this.headerKey,
    this.padding = const EdgeInsets.all(GraphiteSpacing.modulePadding),
    this.onTap,
    this.onLongPress,
  });

  @override
  State<GraphiteModule> createState() => _GraphiteModuleState();
}

class _GraphiteModuleState extends State<GraphiteModule> {
  late bool _expanded = widget.initiallyExpanded;

  void _toggle() => setState(() => _expanded = !_expanded);

  @override
  Widget build(BuildContext context) {
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(GraphiteRadii.module),
    );

    final Widget content;
    if (widget.title == null && !widget.collapsible) {
      content = Padding(padding: widget.padding, child: widget.child);
    } else {
      final headerRow = SizedBox(
        key: widget.headerKey,
        height: 24,
        child: Row(
          children: [
            widget.leading ?? const GraphiteAsterisk(size: 15),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                widget.title ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: GraphiteType.moduleHead(),
              ),
            ),
            if (widget.trailingMeta != null) ...[
              const SizedBox(width: 8),
              Text(
                widget.trailingMeta!,
                style: GraphiteType.monoIndex(color: GraphiteColors.secondary),
              ),
            ],
            if (widget.collapsible) ...[
              const SizedBox(width: 6),
              AnimatedRotation(
                turns: _expanded ? 0.0 : 0.5,
                duration: const Duration(milliseconds: 180),
                child: const Icon(
                  Icons.keyboard_arrow_up_rounded,
                  size: 18,
                  color: GraphiteColors.secondary,
                ),
              ),
            ],
          ],
        ),
      );

      final tappableHeader = widget.collapsible
          ? InkWell(
              onTap: _toggle,
              borderRadius: BorderRadius.circular(GraphiteRadii.chip),
              child: headerRow,
            )
          : headerRow;

      content = Padding(
        padding: widget.padding,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            tappableHeader,
            if (widget.collapsible) ...[
              if (!_expanded &&
                  widget.collapsedSummary != null &&
                  widget.collapsedSummary!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  widget.collapsedSummary!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GraphiteType.meta(color: GraphiteColors.secondary),
                ),
              ],
              AnimatedCrossFade(
                firstChild: const SizedBox(width: double.infinity),
                secondChild: Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const GraphiteHairline(),
                      const SizedBox(height: 14),
                      widget.child,
                    ],
                  ),
                ),
                crossFadeState: _expanded
                    ? CrossFadeState.showSecond
                    : CrossFadeState.showFirst,
                duration: const Duration(milliseconds: 180),
                sizeCurve: Curves.easeOutCubic,
              ),
            ] else ...[
              const SizedBox(height: 14),
              const GraphiteHairline(),
              const SizedBox(height: 14),
              widget.child,
            ],
          ],
        ),
      );
    }

    final surface = Container(
      decoration: BoxDecoration(
        color: GraphiteColors.module,
        borderRadius: BorderRadius.circular(GraphiteRadii.module),
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );

    if (widget.onTap == null && widget.onLongPress == null) {
      return surface;
    }

    return Material(
      color: GraphiteColors.module,
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        customBorder: shape,
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        child: content,
      ),
    );
  }
}

/// 1pt `#2B2B2B` horizontal hairline rule inside modules.
class GraphiteHairline extends StatelessWidget {
  final EdgeInsetsGeometry? margin;

  const GraphiteHairline({super.key, this.margin});

  @override
  Widget build(BuildContext context) {
    return Container(height: 1, margin: margin, color: GraphiteColors.hairline);
  }
}

enum GraphiteChipStyle { filled, outlined, selected, status }

/// Flat 8pt-radius Graphite Query chip.
///
/// Supports filled (`#2A2C2D`), outlined (`1pt #4A4A4A`), selected (`1pt Ink`
/// + leading `11pt` checkmark), and status (`5pt` Ink or Teal dot).
class GraphiteChip extends StatelessWidget {
  final String label;
  final String? count;
  final IconData? icon;
  final GraphiteChipStyle style;
  final bool dotTeal;
  final VoidCallback? onTap;
  final VoidCallback? onClose;
  final EdgeInsetsGeometry padding;

  const GraphiteChip({
    super.key,
    required this.label,
    this.count,
    this.icon,
    this.style = GraphiteChipStyle.filled,
    this.dotTeal = false,
    this.onTap,
    this.onClose,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
  });

  const GraphiteChip.status({
    super.key,
    required this.label,
    this.dotTeal = false,
    this.onTap,
    this.padding = const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
  }) : count = null,
       icon = null,
       style = GraphiteChipStyle.status,
       onClose = null;

  @override
  Widget build(BuildContext context) {
    final bool isSelected = style == GraphiteChipStyle.selected;
    final bool isFilled = style == GraphiteChipStyle.filled;
    final Color? fill = isFilled ? GraphiteColors.chip : null;
    final Border? border = switch (style) {
      GraphiteChipStyle.filled => null,
      GraphiteChipStyle.outlined || GraphiteChipStyle.status => Border.all(
        color: GraphiteColors.outline,
        width: 1,
      ),
      GraphiteChipStyle.selected => Border.all(
        color: GraphiteColors.ink,
        width: 1,
      ),
    };
    final Color labelColor = isSelected
        ? GraphiteColors.ink
        : GraphiteColors.text;

    final body = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(GraphiteRadii.chip),
        border: border,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (style == GraphiteChipStyle.selected) ...[
            const Icon(
              Icons.check_rounded,
              size: 12,
              color: GraphiteColors.ink,
            ),
            const SizedBox(width: 5),
          ] else if (style == GraphiteChipStyle.status) ...[
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: dotTeal ? GraphiteColors.teal : GraphiteColors.ink,
              ),
            ),
            const SizedBox(width: 6),
          ] else if (icon != null) ...[
            Icon(icon, size: 13, color: labelColor),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: GraphiteType.chip(color: labelColor),
            ),
          ),
          if (count != null && count!.isNotEmpty) ...[
            const SizedBox(width: 6),
            Text(
              count!,
              style: GraphiteType.meta(
                color: GraphiteColors.tertiary,
                tabularDigits: true,
              ),
            ),
          ],
          if (onClose != null) ...[
            const SizedBox(width: 6),
            GestureDetector(
              onTap: onClose,
              behavior: HitTestBehavior.opaque,
              child: Icon(
                Icons.close,
                size: 13,
                color: isSelected
                    ? GraphiteColors.ink
                    : GraphiteColors.secondary,
              ),
            ),
          ],
        ],
      ),
    );

    if (onTap == null) return body;
    return _OpacityPress(onTap: onTap, child: body);
  }
}

class GraphiteChipOption<T> {
  final T value;
  final String label;
  final IconData? icon;

  const GraphiteChipOption({
    required this.value,
    required this.label,
    this.icon,
  });
}

/// Wrapping chip group where the chosen option inverts to an `Ink` outline
/// with a leading checkmark.
class GraphiteChipSelector<T> extends StatelessWidget {
  final T selected;
  final List<GraphiteChipOption<T>> options;
  final ValueChanged<T> onChanged;
  final bool enabled;

  const GraphiteChipSelector({
    super.key,
    required this.selected,
    required this.options,
    required this.onChanged,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1.0 : 0.45,
      child: Wrap(
        spacing: GraphiteSpacing.chipGap,
        runSpacing: GraphiteSpacing.chipGap,
        children: [
          for (final item in options)
            GraphiteChip(
              label: item.label,
              icon: item.icon,
              style: item.value == selected
                  ? GraphiteChipStyle.selected
                  : GraphiteChipStyle.filled,
              onTap: enabled && item.value != selected
                  ? () => onChanged(item.value)
                  : null,
            ),
        ],
      ),
    );
  }
}

enum GraphitePillVariant { primary, ghost }

/// Capsule CTA button: either solid Teal (`#22B8CF`, onTeal `w500`) or
/// outlined Ghost (`1pt #4A4A4A`, Ink `w400`), with zero shadows/gradients.
class GraphitePillButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final GraphitePillVariant variant;
  final IconData? icon;
  final double height;
  final double fontSize;
  final EdgeInsetsGeometry padding;

  const GraphitePillButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.variant = GraphitePillVariant.primary,
    this.icon,
    this.height = GraphiteSpacing.pillHeight,
    this.fontSize = 17,
    this.padding = const EdgeInsets.symmetric(horizontal: 20),
  });

  const GraphitePillButton.compact({
    super.key,
    required this.label,
    required this.onPressed,
    this.variant = GraphitePillVariant.ghost,
    this.icon,
  }) : height = 38,
       fontSize = 14,
       padding = const EdgeInsets.symmetric(horizontal: 16);

  @override
  Widget build(BuildContext context) {
    final isPrimary = variant == GraphitePillVariant.primary;
    final disabled = onPressed == null;
    final fgColor = isPrimary ? GraphiteColors.onTeal : GraphiteColors.ink;

    return Opacity(
      opacity: disabled ? 0.4 : 1.0,
      child: _OpacityPress(
        onTap: onPressed,
        child: Container(
          height: height,
          padding: padding,
          decoration: BoxDecoration(
            color: isPrimary ? GraphiteColors.teal : Colors.transparent,
            borderRadius: BorderRadius.circular(GraphiteRadii.pill),
            border: isPrimary
                ? null
                : Border.all(color: GraphiteColors.outline, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(icon, size: fontSize + 1, color: fgColor),
                const SizedBox(width: 7),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: isPrimary
                      ? GraphiteType.primaryPill(fontSize: fontSize)
                      : GraphiteType.ghostPill(fontSize: fontSize),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 50/50 row pairing an outlined Ghost pill on the left with the solid Teal
/// primary pill on the right (`12pt` gap), as specified in `DESIGN.md`.
class GraphitePillPair extends StatelessWidget {
  final String ghostLabel;
  final VoidCallback? onGhost;
  final IconData? ghostIcon;
  final String primaryLabel;
  final VoidCallback? onPrimary;
  final IconData? primaryIcon;
  final bool compact;

  const GraphitePillPair({
    super.key,
    required this.ghostLabel,
    required this.onGhost,
    required this.primaryLabel,
    required this.onPrimary,
    this.ghostIcon,
    this.primaryIcon,
    this.compact = false,
  });

  const GraphitePillPair.compact({
    super.key,
    required this.ghostLabel,
    required this.onGhost,
    required this.primaryLabel,
    required this.onPrimary,
    this.ghostIcon,
    this.primaryIcon,
  }) : compact = true;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: compact
              ? GraphitePillButton.compact(
                  label: ghostLabel,
                  icon: ghostIcon,
                  variant: GraphitePillVariant.ghost,
                  onPressed: onGhost,
                )
              : GraphitePillButton(
                  label: ghostLabel,
                  icon: ghostIcon,
                  variant: GraphitePillVariant.ghost,
                  onPressed: onGhost,
                ),
        ),
        const SizedBox(width: GraphiteSpacing.moduleGap),
        Expanded(
          child: compact
              ? GraphitePillButton.compact(
                  label: primaryLabel,
                  icon: primaryIcon,
                  variant: GraphitePillVariant.primary,
                  onPressed: onPrimary,
                )
              : GraphitePillButton(
                  label: primaryLabel,
                  icon: primaryIcon,
                  variant: GraphitePillVariant.primary,
                  onPressed: onPrimary,
                ),
        ),
      ],
    );
  }
}

/// Floating graphite capsule dock (`#1F1F1F`, `1pt #2B2B2B` stroke) for
/// primary voice controls at the bottom of the server screen.
class GraphiteFloatingDock extends StatelessWidget {
  final List<Widget> children;
  final EdgeInsetsGeometry padding;

  const GraphiteFloatingDock({
    super.key,
    required this.children,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: GraphiteColors.module,
        borderRadius: BorderRadius.circular(GraphiteRadii.pill),
        border: Border.all(color: GraphiteColors.hairline, width: 1),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: children,
      ),
    );
  }
}

/// Single `20pt` glyph button inside [GraphiteFloatingDock] with an optional
/// `4pt` indicator dot beneath.
class GraphiteDockButton extends StatelessWidget {
  final IconData icon;
  final Color color;
  final bool showDot;
  final Color dotColor;
  final String? tooltip;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final GestureTapUpCallback? onSecondaryTapUp;
  final double size;
  final double iconSize;

  const GraphiteDockButton({
    super.key,
    required this.icon,
    required this.color,
    this.showDot = false,
    this.dotColor = GraphiteColors.teal,
    this.tooltip,
    this.onTap,
    this.onLongPress,
    this.onSecondaryTapUp,
    this.size = 44,
    this.iconSize = 20,
  });

  @override
  Widget build(BuildContext context) {
    final child = _OpacityPress(
      onTap: onTap,
      onLongPress: onLongPress,
      onSecondaryTapUp: onSecondaryTapUp,
      child: SizedBox(
        width: size,
        height: size,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: iconSize, color: color),
            const SizedBox(height: 3),
            AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: 4,
              height: 4,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: showDot ? dotColor : Colors.transparent,
              ),
            ),
          ],
        ),
      ),
    );

    if (tooltip == null) return child;
    return Tooltip(message: tooltip!, child: child);
  }
}

/// Quiet 2pt progress rule (`#2B2B2B` track, `Text` or `Teal` fill).
class GraphiteProgressLine extends StatelessWidget {
  final double? value;
  final bool accent;
  final double height;

  const GraphiteProgressLine({
    super.key,
    this.value,
    this.accent = false,
    this.height = 2.0,
  });

  @override
  Widget build(BuildContext context) {
    final fillColor = accent ? GraphiteColors.teal : GraphiteColors.text;
    if (value == null) {
      return SizedBox(
        height: height,
        child: LinearProgressIndicator(
          minHeight: height,
          backgroundColor: GraphiteColors.hairline,
          valueColor: AlwaysStoppedAnimation<Color>(fillColor),
        ),
      );
    }
    final clamped = value!.clamp(0.0, 1.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        return Container(
          height: height,
          width: constraints.maxWidth,
          color: GraphiteColors.hairline,
          alignment: Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: clamped,
            child: Container(height: height, color: fillColor),
          ),
        );
      },
    );
  }
}

/// Screen-3-inspired vertical bar chart audio level meter with `3pt` top
/// radius bars, `0.5pt` `#2B2B2B` gridline, `Teal` / `Teal Dim` series, and
/// crisp noise-floor / gate-threshold vertical hairline markers.
class GraphiteLevelChart extends StatelessWidget {
  final double value;
  final bool speaking;
  final double? noiseFrac;
  final double? gateFrac;
  final bool gateActive;
  final double height;

  const GraphiteLevelChart({
    super.key,
    required this.value,
    this.speaking = false,
    this.noiseFrac,
    this.gateFrac,
    this.gateActive = true,
    this.height = 28,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: CustomPaint(
        size: Size.infinite,
        painter: _LevelChartPainter(
          value: value.clamp(0.0, 1.0),
          speaking: speaking,
          noiseFrac: noiseFrac?.clamp(0.0, 1.0),
          gateFrac: gateFrac?.clamp(0.0, 1.0),
          gateActive: gateActive,
        ),
      ),
    );
  }
}

class _LevelChartPainter extends CustomPainter {
  final double value;
  final bool speaking;
  final double? noiseFrac;
  final double? gateFrac;
  final bool gateActive;

  const _LevelChartPainter({
    required this.value,
    required this.speaking,
    required this.noiseFrac,
    required this.gateFrac,
    required this.gateActive,
  });

  static const int _barCount = 28;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = GraphiteColors.hairline
      ..strokeWidth = 0.5;
    canvas.drawLine(
      Offset(0, size.height - 0.5),
      Offset(size.width, size.height - 0.5),
      gridPaint,
    );
    canvas.drawLine(
      Offset(0, size.height * 0.5),
      Offset(size.width, size.height * 0.5),
      gridPaint,
    );

    final slotWidth = size.width / _barCount;
    final barWidth = math.max(2.0, slotWidth * 0.62);
    final activePaint = Paint()
      ..color = speaking ? GraphiteColors.teal : GraphiteColors.tealDim;
    final idlePaint = Paint()..color = GraphiteColors.chip;

    for (var i = 0; i < _barCount; i++) {
      final frac = (i + 1) / _barCount;
      final isLit = value >= frac - (0.5 / _barCount) && value > 0.01;
      final normHeight = 0.25 + 0.75 * frac;
      final barHeight = isLit ? size.height * normHeight : size.height * 0.16;
      final x = i * slotWidth + (slotWidth - barWidth) / 2;
      final rect = RRect.fromRectAndCorners(
        Rect.fromLTWH(x, size.height - barHeight, barWidth, barHeight),
        topLeft: const Radius.circular(3),
        topRight: const Radius.circular(3),
      );
      canvas.drawRRect(rect, isLit ? activePaint : idlePaint);
    }

    if (noiseFrac != null) {
      final nx = (noiseFrac! * size.width).clamp(1.0, size.width - 1.0);
      canvas.drawLine(
        Offset(nx, 2),
        Offset(nx, size.height),
        Paint()
          ..color = GraphiteColors.secondary
          ..strokeWidth = 1.5,
      );
    }

    if (gateFrac != null) {
      final gx = (gateFrac! * size.width).clamp(1.0, size.width - 1.0);
      canvas.drawLine(
        Offset(gx, 0),
        Offset(gx, size.height),
        Paint()
          ..color = gateActive ? GraphiteColors.ink : GraphiteColors.tertiary
          ..strokeWidth = 2.0,
      );
    }
  }

  @override
  bool shouldRepaint(_LevelChartPainter oldDelegate) =>
      oldDelegate.value != value ||
      oldDelegate.speaking != speaking ||
      oldDelegate.noiseFrac != noiseFrac ||
      oldDelegate.gateFrac != gateFrac ||
      oldDelegate.gateActive != gateActive;
}

/// Empty state directly on the 24pt canvas grid: asterisk glyph + one light
/// 20pt sentence in Ink.
class GraphiteEmptyState extends StatelessWidget {
  final String title;
  final String? subtitle;

  const GraphiteEmptyState({super.key, required this.title, this.subtitle});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const GraphiteAsterisk(size: 22),
            const SizedBox(height: 14),
            Text(
              title,
              textAlign: TextAlign.center,
              style: GraphiteType.heroHeadline(fontSize: 20),
            ),
            if (subtitle != null && subtitle!.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                subtitle!,
                textAlign: TextAlign.center,
                style: GraphiteType.meta(color: GraphiteColors.secondary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Top grab handle for bottom sheets.
class GraphiteSheetHandle extends StatelessWidget {
  const GraphiteSheetHandle({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 8),
      child: Center(
        child: Container(
          width: 36,
          height: 3,
          decoration: BoxDecoration(
            color: GraphiteColors.outline,
            borderRadius: BorderRadius.circular(GraphiteRadii.pill),
          ),
        ),
      ),
    );
  }
}

enum GraphiteStepState { done, active, question }

/// Step glyph matching Section 6 (`checkmark.circle` Ink / `circle.dotted`
/// Secondary / `questionmark.circle` Secondary).
class GraphiteStepIcon extends StatelessWidget {
  final GraphiteStepState state;
  final double size;

  const GraphiteStepIcon({super.key, required this.state, this.size = 16});

  @override
  Widget build(BuildContext context) {
    return switch (state) {
      GraphiteStepState.done => Icon(
        Icons.check_circle_outline_rounded,
        size: size,
        color: GraphiteColors.ink,
      ),
      GraphiteStepState.active => Icon(
        Icons.radio_button_unchecked_rounded,
        size: size,
        color: GraphiteColors.secondary,
      ),
      GraphiteStepState.question => Icon(
        Icons.help_outline_rounded,
        size: size,
        color: GraphiteColors.secondary,
      ),
    };
  }
}

/// Opacity-0.6 press feedback wrapper matching `DESIGN.md` interactive states.
class _OpacityPress extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final GestureTapUpCallback? onSecondaryTapUp;

  const _OpacityPress({
    required this.child,
    this.onTap,
    this.onLongPress,
    this.onSecondaryTapUp,
  });

  @override
  State<_OpacityPress> createState() => _OpacityPressState();
}

class _OpacityPressState extends State<_OpacityPress> {
  bool _pressed = false;

  bool get _interactive =>
      widget.onTap != null ||
      widget.onLongPress != null ||
      widget.onSecondaryTapUp != null;

  @override
  Widget build(BuildContext context) {
    if (!_interactive) return widget.child;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _pressed = true),
      onTapUp: (_) => setState(() => _pressed = false),
      onTapCancel: () => setState(() => _pressed = false),
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      onSecondaryTapUp: widget.onSecondaryTapUp,
      child: AnimatedOpacity(
        opacity: _pressed ? 0.6 : 1.0,
        duration: const Duration(milliseconds: 90),
        child: widget.child,
      ),
    );
  }
}
