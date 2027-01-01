import 'package:flutter/material.dart';
import 'trading_tokens.dart';

class HearthTheme {
  HearthTheme._();

  static const Color bgPure = TradingTokens.surfaceBase;
  static const Color bgDeep = TradingTokens.surfacePanel;
  static const Color bgCard = TradingTokens.surfaceRaised;
  static const Color bgSurface = TradingTokens.surfacePanel;
  static const Color bgElevated = TradingTokens.surfaceHover;
  static const Color bgInput = TradingTokens.surfaceRaised;

  static const Color bidPrimary = TradingTokens.positive;
  static final Color bidLight = TradingTokens.positiveMedium;
  static final Color bidBg = TradingTokens.positiveTint;
  static final Color bidDepth = TradingTokens.positiveTint;

  static const Color askPrimary = TradingTokens.negative;
  static final Color askLight = TradingTokens.negativeMedium;
  static final Color askBg = TradingTokens.negativeTint;
  static final Color askDepth = TradingTokens.negativeTint;

  static const Color accent = TradingTokens.accent;

  static const Color textWhite = TradingTokens.textPrimary;
  static const Color textPrimary = TradingTokens.textPrimary;
  static final Color textSecondary = TradingTokens.textSecondary;
  static final Color textMuted = TradingTokens.textTertiary;
  static final Color textDim = TradingTokens.textDisabled;

  static final Color divider = TradingTokens.borderSubtle;
  static final Color border = TradingTokens.borderDefault;

  static const Color chartLine = TradingTokens.positive;
  static const Color chartPulse = TradingTokens.accent;

  static const Color xfgEmber = TradingTokens.accent;
  static const Color xfgEmberDeep = TradingTokens.accent;
  static const Color xfgCoal = TradingTokens.surfaceBase;
  static const Color heatFlame = TradingTokens.textPrimary;
  static final Color heatAqua = TradingTokens.textSecondary;

  static TextStyle mono({
    double size = TradingTokens.sizeStandard,
    FontWeight weight = FontWeight.w500,
    Color? color,
  }) {
    return TradingTokens.mono(
      size: size,
      weight: weight,
      color: color ?? textPrimary,
    );
  }

  static TextStyle label({
    double size = TradingTokens.sizeTertiary,
    Color? color,
  }) {
    return TradingTokens.label(size: size, color: color ?? textMuted);
  }
}
