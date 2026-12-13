import 'package:flutter/material.dart';

/// Color tokens for the Graphite Query design system.
///
/// Near-black graphite canvas (`#141414`) with a faint `24pt` square grid
/// (`#1E2122`), stacked `#1F1F1F` modules with `#2B2B2B` hairline rules, flat
/// `#2A2C2D` chips, outlined fields (`#4A4A4A`), and a single teal accent
/// (`#22B8CF`) reserved strictly for primary CTAs and key data marks.
abstract final class GraphiteColors {
  // Accent
  static const Color teal = Color(0xFF22B8CF);
  static const Color onTeal = Color(0xFF0B2A30);
  static const Color tealDim = Color(0x3822B8CF); // #22B8CF at 22% opacity

  // Dark surfaces (primary mode)
  static const Color canvas = Color(0xFF141414);
  static const Color grid = Color(0xFF1E2122);
  static const Color module = Color(0xFF1F1F1F);
  static const Color chip = Color(0xFF2A2C2D);
  static const Color hairline = Color(0xFF2B2B2B);
  static const Color outline = Color(0xFF4A4A4A);

  // Dark text
  static const Color ink = Color(0xFFF5F5F3);
  static const Color text = Color(0xFFD9D9D6);
  static const Color secondary = Color(0xFF9A9A97);
  static const Color tertiary = Color(0xFF6A6A68);

  // Light palette tokens (matching DESIGN.md frontmatter)
  static const Color lightCanvas = Color(0xFFF2F2F0);
  static const Color lightGrid = Color(0xFFE4E4E1);
  static const Color lightModule = Color(0xFFFFFFFF);
  static const Color lightChip = Color(0xFFECECEA);
  static const Color lightHairline = Color(0xFFDADAD7);
  static const Color lightOutline = Color(0xFFB9B9B6);
  static const Color lightInk = Color(0xFF141414);
  static const Color lightText = Color(0xFF2B2B2B);
  static const Color lightSecondary = Color(0xFF6E6E6E);
  static const Color lightTertiary = Color(0xFF9A9A9A);

  // Utility overlays
  static const Color scrim = Color(0xC2141414); // 76% canvas scrim
  static const Color inkOverlay = Color(0x1FF5F5F3); // 12% ink wash
}

/// Corner radii from `DESIGN.md` (`rounded.*`).
abstract final class GraphiteRadii {
  static const double field = 6.0;
  static const double chip = 8.0;
  static const double module = 14.0;
  static const double pill = 9999.0;
}

/// Spacing and sizing grid from `DESIGN.md` (`spacing.*` + component specs).
abstract final class GraphiteSpacing {
  static const double grid = 24.0;
  static const double margin = 20.0;
  static const double modulePadding = 18.0;
  static const double moduleGap = 12.0;
  static const double rowHeight = 48.0;
  static const double stepHeight = 34.0;
  static const double chipGap = 8.0;
  static const double sectionGap = 28.0;
  static const double navBarHeight = 52.0;
  static const double pillHeight = 54.0;
  static const double floatingBarClearance = 120.0;
}

/// Typography roles for Graphite Query.
///
/// Weights never exceed [FontWeight.w500] (no bold 600+ weights): hierarchy
/// comes from scale and whiteness (`Ink`, `Text`, `Secondary`, `Tertiary`),
/// paired with one italic serif accent word per screen.
abstract final class GraphiteType {
  static FontWeight _clampWeight(FontWeight weight) {
    if (weight.value > FontWeight.w500.value) return FontWeight.w500;
    if (weight.value < FontWeight.w200.value) return FontWeight.w200;
    return weight;
  }

  static const List<String> _sansFallback = [
    '.AppleSystemUIFont',
    'SF Pro Text',
    'SF Pro Display',
    'Inter',
    'Noto Sans CJK SC',
    'sans-serif',
  ];

  static const List<String> _serifFallback = [
    'New York',
    'Times New Roman',
    'Noto Serif',
    'serif',
  ];

  static const List<String> _monoFallback = [
    'SF Mono',
    'JetBrains Mono',
    'Roboto Mono',
    'monospace',
  ];

  static TextStyle heroHeadline({
    Color color = GraphiteColors.ink,
    double fontSize = 40,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w300,
      color: color,
      height: 1.08,
      letterSpacing: -1.2,
    );
  }

  static TextStyle accentSerif({
    Color color = GraphiteColors.ink,
    double fontSize = 44,
  }) {
    return TextStyle(
      fontFamily: 'Georgia',
      fontFamilyFallback: _serifFallback,
      fontStyle: FontStyle.italic,
      fontSize: fontSize,
      fontWeight: FontWeight.w400,
      color: color,
      height: 1.0,
      letterSpacing: -0.036 * fontSize,
    );
  }

  static TextStyle threadTitle({
    Color color = GraphiteColors.ink,
    double fontSize = 30,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w300,
      color: color,
      height: 1.12,
      letterSpacing: -0.6,
    );
  }

  static TextStyle heroNumeral({
    Color color = GraphiteColors.ink,
    double fontSize = 72,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w200,
      color: color,
      height: 1.0,
      letterSpacing: -2.5,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
  }

  static TextStyle navTitle({
    Color color = GraphiteColors.ink,
    double fontSize = 18,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w400,
      color: color,
      height: 1.2,
    );
  }

  static TextStyle moduleHead({
    Color color = GraphiteColors.ink,
    double fontSize = 16,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w500,
      color: color,
      height: 1.25,
    );
  }

  static TextStyle question({
    Color color = GraphiteColors.ink,
    double fontSize = 16,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w500,
      color: color,
      height: 1.3,
    );
  }

  static TextStyle body({
    Color color = GraphiteColors.text,
    double fontSize = 15.5,
    FontWeight fontWeight = FontWeight.w400,
    bool tabularDigits = false,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: _clampWeight(fontWeight),
      color: color,
      height: 1.45,
      fontFeatures: tabularDigits ? const [FontFeature.tabularFigures()] : null,
    );
  }

  static TextStyle rowLabel({
    Color color = GraphiteColors.text,
    double fontSize = 15,
    FontWeight fontWeight = FontWeight.w400,
    bool tabularDigits = false,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: _clampWeight(fontWeight),
      color: color,
      height: 1.3,
      fontFeatures: tabularDigits ? const [FontFeature.tabularFigures()] : null,
    );
  }

  static TextStyle chip({
    Color color = GraphiteColors.text,
    double fontSize = 14,
    bool tabularDigits = false,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w400,
      color: color,
      height: 1.2,
      fontFeatures: tabularDigits ? const [FontFeature.tabularFigures()] : null,
    );
  }

  static TextStyle meta({
    Color color = GraphiteColors.secondary,
    double fontSize = 13,
    bool tabularDigits = false,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w400,
      color: color,
      height: 1.3,
      fontFeatures: tabularDigits ? const [FontFeature.tabularFigures()] : null,
    );
  }

  static TextStyle sectionLabel({
    Color color = GraphiteColors.tertiary,
    double fontSize = 12,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w500,
      color: color,
      height: 1.2,
      letterSpacing: 0.4,
    );
  }

  static TextStyle monoIndex({
    Color color = GraphiteColors.tertiary,
    double fontSize = 12,
  }) {
    return TextStyle(
      fontFamily: 'monospace',
      fontFamilyFallback: _monoFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w400,
      color: color,
      height: 1.2,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
  }

  static TextStyle primaryPill({double fontSize = 17}) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w500,
      color: GraphiteColors.onTeal,
      height: 1.2,
    );
  }

  static TextStyle ghostPill({
    double fontSize = 17,
    Color color = GraphiteColors.ink,
  }) {
    return TextStyle(
      fontFamilyFallback: _sansFallback,
      fontSize: fontSize,
      fontWeight: FontWeight.w400,
      color: color,
      height: 1.2,
    );
  }
}

/// Transparent fade transition so the root 24pt drafting grid and optional
/// user wallpaper never flash opaque black during route push/pop.
class _TransparentFadeTransitionsBuilder extends PageTransitionsBuilder {
  const _TransparentFadeTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final curve = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    return FadeTransition(
      opacity: curve,
      child: ColoredBox(color: Colors.transparent, child: child),
    );
  }
}

/// Material 3 [ThemeData] configured strictly for Graphite Query.
abstract final class GraphiteQueryTheme {
  static ThemeData dark() {
    const scheme = ColorScheme.dark(
      primary: GraphiteColors.teal,
      onPrimary: GraphiteColors.onTeal,
      secondary: GraphiteColors.ink,
      onSecondary: GraphiteColors.canvas,
      surface: GraphiteColors.module,
      onSurface: GraphiteColors.ink,
      outline: GraphiteColors.outline,
      outlineVariant: GraphiteColors.hairline,
      error: GraphiteColors.ink,
      onError: GraphiteColors.canvas,
    );

    final fieldBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(GraphiteRadii.field),
      borderSide: const BorderSide(color: GraphiteColors.outline, width: 1),
    );
    final focusedFieldBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(GraphiteRadii.field),
      borderSide: const BorderSide(color: GraphiteColors.ink, width: 1),
    );

    return ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,
      colorScheme: scheme,
      // Transparent scaffold lets the root GraphiteGridBackdrop and custom
      // wallpaper show through beneath every route.
      scaffoldBackgroundColor: Colors.transparent,
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: _TransparentFadeTransitionsBuilder(),
          TargetPlatform.linux: _TransparentFadeTransitionsBuilder(),
          TargetPlatform.windows: _TransparentFadeTransitionsBuilder(),
          TargetPlatform.macOS: _TransparentFadeTransitionsBuilder(),
          TargetPlatform.iOS: _TransparentFadeTransitionsBuilder(),
        },
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        foregroundColor: GraphiteColors.ink,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: GraphiteType.navTitle(),
      ),
      cardTheme: CardThemeData(
        color: GraphiteColors.module,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(GraphiteRadii.module),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: GraphiteColors.module,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(GraphiteRadii.module),
        ),
        titleTextStyle: GraphiteType.moduleHead(),
        contentTextStyle: GraphiteType.body(color: GraphiteColors.secondary),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: GraphiteColors.module,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(GraphiteRadii.module),
          ),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: GraphiteColors.module,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(GraphiteRadii.module),
          side: const BorderSide(color: GraphiteColors.hairline, width: 1),
        ),
        textStyle: GraphiteType.rowLabel(color: GraphiteColors.ink),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: GraphiteColors.chip,
        elevation: 0,
        behavior: SnackBarBehavior.floating,
        contentTextStyle: GraphiteType.meta(color: GraphiteColors.ink),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(GraphiteRadii.chip),
          side: const BorderSide(color: GraphiteColors.hairline, width: 1),
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: GraphiteColors.hairline,
        thickness: 1,
        space: 1,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: false,
        hintStyle: GraphiteType.body(
          color: GraphiteColors.secondary,
          fontSize: 15,
        ),
        labelStyle: GraphiteType.meta(color: GraphiteColors.secondary),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
        border: fieldBorder,
        enabledBorder: fieldBorder,
        focusedBorder: focusedFieldBorder,
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(GraphiteRadii.field),
          borderSide: const BorderSide(
            color: GraphiteColors.hairline,
            width: 1,
          ),
        ),
        errorBorder: fieldBorder,
        focusedErrorBorder: focusedFieldBorder,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return GraphiteColors.tertiary;
          }
          return states.contains(WidgetState.selected)
              ? GraphiteColors.ink
              : GraphiteColors.secondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return GraphiteColors.outline;
          }
          return GraphiteColors.chip;
        }),
        trackOutlineColor: WidgetStateProperty.all(GraphiteColors.hairline),
      ),
      sliderTheme: const SliderThemeData(
        trackHeight: 2,
        activeTrackColor: GraphiteColors.text,
        inactiveTrackColor: GraphiteColors.hairline,
        thumbColor: GraphiteColors.ink,
        overlayColor: GraphiteColors.inkOverlay,
        disabledActiveTrackColor: GraphiteColors.outline,
        disabledInactiveTrackColor: GraphiteColors.hairline,
        disabledThumbColor: GraphiteColors.tertiary,
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          return states.contains(WidgetState.selected)
              ? GraphiteColors.ink
              : Colors.transparent;
        }),
        checkColor: WidgetStateProperty.all(GraphiteColors.canvas),
        side: const BorderSide(color: GraphiteColors.outline, width: 1.5),
      ),
      radioTheme: RadioThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          return states.contains(WidgetState.selected)
              ? GraphiteColors.ink
              : GraphiteColors.outline;
        }),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: GraphiteColors.ink,
          textStyle: GraphiteType.chip(color: GraphiteColors.ink),
        ),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: GraphiteColors.secondary,
        textColor: GraphiteColors.text,
        titleTextStyle: GraphiteType.rowLabel(color: GraphiteColors.ink),
        subtitleTextStyle: GraphiteType.meta(color: GraphiteColors.secondary),
      ),
    );
  }
}
