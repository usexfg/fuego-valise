import 'package:flutter/material.dart';

class TradingTokens {
  TradingTokens._();

  static const Color surfaceBase = Color(0xFF0A0A0C);
  static const Color surfacePanel = Color(0xFF101014);
  static const Color surfaceRaised = Color(0xFF17171D);
  static const Color surfaceHover = Color(0xFF1F1F27);
  static const Color surfaceActive = Color(0xFF282832);
  static const Color surfaceOverlay = Color(0xB8000000);

  static const Color neutral = Color(0xFFF2F2F5);

  static const Color textPrimary = neutral;
  static final Color textSecondary = neutral.withValues(alpha: 0.76);
  static final Color textTertiary = neutral.withValues(alpha: 0.58);
  static final Color textDisabled = neutral.withValues(alpha: 0.52);

  static final Color borderDefault = neutral.withValues(alpha: 0.14);
  static final Color borderSubtle = neutral.withValues(alpha: 0.08);
  static final Color borderStrong = neutral.withValues(alpha: 0.24);

  static const Color positive = Color(0xFF2EBD85);
  static final Color positiveMedium = positive.withValues(alpha: 0.70);
  static final Color positiveSubtle = positive.withValues(alpha: 0.35);
  static final Color positiveTint = positive.withValues(alpha: 0.10);
  static final Color positiveGhost = positive.withValues(alpha: 0.05);

  static const Color negative = Color(0xFFF45B69);
  static final Color negativeMedium = negative.withValues(alpha: 0.70);
  static final Color negativeSubtle = negative.withValues(alpha: 0.35);
  static final Color negativeTint = negative.withValues(alpha: 0.10);
  static final Color negativeGhost = negative.withValues(alpha: 0.05);

  static const Color accent = Color(0xFFD4B06A);
  static final Color accentSubtle = accent.withValues(alpha: 0.35);
  static final Color accentTint = accent.withValues(alpha: 0.10);

  static const Color onSolid = surfaceBase;
  static const Color borderFocus = accent;

  static const double spaceXxs = 2;
  static const double spaceXs = 4;
  static const double spaceSm = 8;
  static const double spaceMd = 12;
  static const double spaceLg = 16;

  static const double panelHeaderHeight = 26;
  static const double rowHeight = 24;
  static const double headerBarHeight = 32;
  static const double focusRingWidth = 2;
  static const double hairlineWidth = 1;

  static const double breakpointWide = 900;
  static const double breakpointMedium = 600;

  static const BorderRadius radiusZero = BorderRadius.zero;
  static const RoundedRectangleBorder sharpShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.zero,
  );

  static const String fontMono = 'IBMPlexMono';
  static const String fontSans = 'IBMPlexSans';

  static const double sizePrimary = 14;
  static const double sizeStandard = 12;
  static const double sizeSecondary = 11;
  static const double sizeTertiary = 10;

  static const List<FontFeature> numericFeatures = [
    FontFeature.tabularFigures(),
    FontFeature.liningFigures(),
  ];

  static TextStyle mono({
    double size = sizeStandard,
    FontWeight weight = FontWeight.w500,
    Color? color,
    double height = 1.25,
    double letterSpacing = 0.0,
    TextDecoration? decoration,
    Color? decorationColor,
  }) {
    return TextStyle(
      fontFamily: fontMono,
      fontSize: size,
      fontWeight: weight,
      color: color ?? textPrimary,
      height: height,
      letterSpacing: letterSpacing,
      fontFeatures: numericFeatures,
      decoration: decoration,
      decorationColor: decorationColor,
    );
  }

  static TextStyle label({
    double size = sizeTertiary,
    FontWeight weight = FontWeight.w600,
    Color? color,
    double letterSpacing = 0.4,
  }) {
    return TextStyle(
      fontFamily: fontMono,
      fontSize: size,
      fontWeight: weight,
      color: color ?? textTertiary,
      height: 1.2,
      letterSpacing: letterSpacing,
      fontFeatures: numericFeatures,
    );
  }

  static TextStyle prose({
    double size = sizeSecondary,
    FontWeight weight = FontWeight.w400,
    Color? color,
    double height = 1.35,
  }) {
    return TextStyle(
      fontFamily: fontSans,
      fontSize: size,
      fontWeight: weight,
      color: color ?? textSecondary,
      height: height,
    );
  }

  static InputDecoration inputDecoration({
    String? labelText,
    String? hintText,
    Widget? suffix,
  }) {
    return InputDecoration(
      isDense: true,
      filled: true,
      fillColor: surfaceRaised,
      labelText: labelText,
      labelStyle: label(size: sizeTertiary, color: textSecondary),
      hintText: hintText,
      hintStyle: mono(size: sizeStandard, color: textDisabled),
      suffix: suffix,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: spaceSm,
        vertical: spaceSm,
      ),
      border: OutlineInputBorder(
        borderRadius: radiusZero,
        borderSide: BorderSide(color: borderDefault, width: hairlineWidth),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: radiusZero,
        borderSide: BorderSide(color: borderDefault, width: hairlineWidth),
      ),
      focusedBorder: const OutlineInputBorder(
        borderRadius: radiusZero,
        borderSide: BorderSide(color: borderFocus, width: focusRingWidth),
      ),
      errorBorder: const OutlineInputBorder(
        borderRadius: radiusZero,
        borderSide: BorderSide(color: negative, width: hairlineWidth),
      ),
      focusedErrorBorder: const OutlineInputBorder(
        borderRadius: radiusZero,
        borderSide: BorderSide(color: negative, width: focusRingWidth),
      ),
    );
  }

  static ButtonStyle solidButton({
    required Color background,
    Color foreground = onSolid,
    EdgeInsetsGeometry padding = const EdgeInsets.symmetric(
      horizontal: spaceMd,
      vertical: spaceSm,
    ),
  }) {
    return ElevatedButton.styleFrom(
      backgroundColor: background,
      foregroundColor: foreground,
      disabledBackgroundColor: surfaceRaised,
      disabledForegroundColor: textDisabled,
      elevation: 0,
      shadowColor: Colors.transparent,
      shape: sharpShape,
      padding: padding,
      minimumSize: const Size(0, 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: mono(
        size: sizeSecondary,
        weight: FontWeight.w700,
        color: foreground,
      ),
    ).copyWith(
      side: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.focused)) {
          return const BorderSide(color: borderFocus, width: focusRingWidth);
        }
        return BorderSide.none;
      }),
    );
  }

  static ButtonStyle outlineButton({
    Color? foreground,
    Color? borderColor,
    EdgeInsetsGeometry padding = const EdgeInsets.symmetric(
      horizontal: spaceMd,
      vertical: spaceSm,
    ),
  }) {
    final fg = foreground ?? textPrimary;
    final border = borderColor ?? borderDefault;
    return OutlinedButton.styleFrom(
      foregroundColor: fg,
      disabledForegroundColor: textDisabled,
      elevation: 0,
      shape: sharpShape,
      padding: padding,
      minimumSize: const Size(0, 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: mono(size: sizeSecondary, weight: FontWeight.w600, color: fg),
    ).copyWith(
      side: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.focused)) {
          return const BorderSide(color: borderFocus, width: focusRingWidth);
        }
        return BorderSide(color: border, width: hairlineWidth);
      }),
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.pressed)) return surfaceActive;
        if (states.contains(WidgetState.hovered)) return surfaceHover;
        return Colors.transparent;
      }),
    );
  }
}
