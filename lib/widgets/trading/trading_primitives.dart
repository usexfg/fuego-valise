import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../utils/trading_tokens.dart';

String formatStaleTimestamp(DateTime? dt) {
  if (dt == null) return '—';
  final h = dt.hour.toString().padLeft(2, '0');
  final m = dt.minute.toString().padLeft(2, '0');
  final s = dt.second.toString().padLeft(2, '0');
  return '$h:$m:$s';
}

class TradingPanel extends StatelessWidget {
  const TradingPanel({
    super.key,
    required this.title,
    required this.child,
    this.count,
    this.trailing,
    this.focused = false,
    this.isLoading = false,
    this.isEmpty = false,
    this.emptyMessage = 'No data',
    this.emptyActionLabel,
    this.onEmptyAction,
    this.error,
    this.onRetry,
    this.onDismissError,
    this.disconnected = false,
    this.lastUpdatedAt,
    this.skeletonRows = 5,
    this.footer,
  });

  final String title;
  final Widget child;
  final int? count;
  final Widget? trailing;
  final bool focused;
  final bool isLoading;
  final bool isEmpty;
  final String emptyMessage;
  final String? emptyActionLabel;
  final VoidCallback? onEmptyAction;
  final String? error;
  final VoidCallback? onRetry;
  final VoidCallback? onDismissError;
  final bool disconnected;
  final DateTime? lastUpdatedAt;
  final int skeletonRows;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: TradingTokens.surfacePanel,
        border: Border.all(
          color: focused
              ? TradingTokens.borderFocus
              : TradingTokens.borderDefault,
          width: focused
              ? TradingTokens.focusRingWidth
              : TradingTokens.hairlineWidth,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: TradingTokens.panelHeaderHeight,
            padding: const EdgeInsets.symmetric(
              horizontal: TradingTokens.spaceSm,
            ),
            decoration: BoxDecoration(
              color: TradingTokens.surfaceRaised,
              border: Border(
                bottom: BorderSide(
                  color: TradingTokens.borderDefault,
                  width: TradingTokens.hairlineWidth,
                ),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    count != null ? '$title ($count)' : title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TradingTokens.label(
                      size: TradingTokens.sizeTertiary,
                      color: focused
                          ? TradingTokens.accent
                          : TradingTokens.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: TradingTokens.spaceXs),
                if (disconnected)
                  Padding(
                    padding: const EdgeInsets.only(right: TradingTokens.spaceXs),
                    child: TradingStatusBadge(
                      label: 'STALE ${formatStaleTimestamp(lastUpdatedAt)}',
                      color: TradingTokens.negative,
                    ),
                  ),
                if (trailing != null) Flexible(child: trailing!),
              ],
            ),
          ),
          if (disconnected)
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: TradingTokens.spaceSm,
                vertical: TradingTokens.spaceXs,
              ),
              decoration: BoxDecoration(
                color: TradingTokens.negativeTint,
                border: Border(
                  bottom: BorderSide(
                    color: TradingTokens.negativeSubtle,
                    width: TradingTokens.hairlineWidth,
                  ),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.link_off,
                    size: 12,
                    color: TradingTokens.negative,
                  ),
                  const SizedBox(width: TradingTokens.spaceXs),
                  Expanded(
                    child: Text(
                      'DISCONNECTED — Last update: ${formatStaleTimestamp(lastUpdatedAt)} · Order entry disabled',
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeTertiary,
                        color: TradingTokens.negative,
                        weight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (onRetry != null)
                    TradingFocusable(
                      onTap: onRetry,
                      tooltip: 'Reconnect feed',
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: TradingTokens.spaceXs,
                          vertical: TradingTokens.spaceXxs,
                        ),
                        child: Text(
                          'RETRY',
                          style: TradingTokens.mono(
                            size: TradingTokens.sizeTertiary,
                            color: TradingTokens.textPrimary,
                            weight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          if (error != null && error!.isNotEmpty)
            TradingErrorBanner(
              message: error!,
              onRetry: onRetry,
              onDismiss: onDismissError,
            ),
          Expanded(child: _buildBody()),
          if (footer != null)
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: TradingTokens.spaceSm,
                vertical: TradingTokens.spaceXs,
              ),
              decoration: BoxDecoration(
                color: TradingTokens.surfaceRaised,
                border: Border(
                  top: BorderSide(
                    color: TradingTokens.borderDefault,
                    width: TradingTokens.hairlineWidth,
                  ),
                ),
              ),
              child: footer,
            ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (isLoading && isEmpty) {
      return TradingSkeleton(rows: skeletonRows);
    }
    if (isEmpty && !disconnected) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(TradingTokens.spaceMd),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.remove,
                size: 16,
                color: TradingTokens.textTertiary,
              ),
              const SizedBox(height: TradingTokens.spaceXs),
              Text(
                emptyMessage,
                style: TradingTokens.prose(
                  size: TradingTokens.sizeSecondary,
                  color: TradingTokens.textTertiary,
                ),
                textAlign: TextAlign.center,
              ),
              if (emptyActionLabel != null && onEmptyAction != null) ...[
                const SizedBox(height: TradingTokens.spaceSm),
                OutlinedButton(
                  onPressed: onEmptyAction,
                  style: TradingTokens.outlineButton(),
                  child: Text(emptyActionLabel!),
                ),
              ],
            ],
          ),
        ),
      );
    }
    if (disconnected) {
      return Opacity(opacity: 0.45, child: child);
    }
    return child;
  }
}

class TradingErrorBanner extends StatelessWidget {
  const TradingErrorBanner({
    super.key,
    required this.message,
    this.onRetry,
    this.onDismiss,
  });

  final String message;
  final VoidCallback? onRetry;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: TradingTokens.spaceSm,
        vertical: TradingTokens.spaceXs,
      ),
      decoration: BoxDecoration(
        color: TradingTokens.negativeTint,
        border: Border(
          bottom: BorderSide(
            color: TradingTokens.negativeSubtle,
            width: TradingTokens.hairlineWidth,
          ),
        ),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.error_outline,
            size: 14,
            color: TradingTokens.negative,
          ),
          const SizedBox(width: TradingTokens.spaceXs),
          Expanded(
            child: SelectableText(
              message,
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                color: TradingTokens.negative,
                weight: FontWeight.w600,
              ),
            ),
          ),
          if (onRetry != null) ...[
            const SizedBox(width: TradingTokens.spaceXs),
            TradingFocusable(
              onTap: onRetry,
              tooltip: 'Retry',
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: TradingTokens.spaceXs,
                  vertical: TradingTokens.spaceXxs,
                ),
                decoration: BoxDecoration(
                  border: Border.all(color: TradingTokens.negativeSubtle),
                ),
                child: Text(
                  'RETRY',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    color: TradingTokens.textPrimary,
                    weight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ],
          if (onDismiss != null) ...[
            const SizedBox(width: TradingTokens.spaceXs),
            TradingFocusable(
              onTap: onDismiss,
              tooltip: 'Dismiss error',
              child: const Padding(
                padding: EdgeInsets.all(TradingTokens.spaceXxs),
                child: Icon(
                  Icons.close,
                  size: 14,
                  color: TradingTokens.textPrimary,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class TradingStatusBadge extends StatelessWidget {
  const TradingStatusBadge({
    super.key,
    required this.label,
    required this.color,
    this.icon,
  });

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: TradingTokens.spaceXs,
        vertical: TradingTokens.spaceXxs,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        border: Border.all(
          color: color.withValues(alpha: 0.40),
          width: TradingTokens.hairlineWidth,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null)
            Icon(icon, size: 10, color: color)
          else
            Container(width: 6, height: 6, color: color),
          const SizedBox(width: TradingTokens.spaceXs),
          Text(
            label,
            style: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              weight: FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class TradingDirectionText extends StatelessWidget {
  const TradingDirectionText({
    super.key,
    required this.text,
    required this.positive,
    this.size = TradingTokens.sizeSecondary,
    this.weight = FontWeight.w600,
    this.neutral = false,
  });

  final String text;
  final bool positive;
  final double size;
  final FontWeight weight;
  final bool neutral;

  @override
  Widget build(BuildContext context) {
    final color = neutral
        ? TradingTokens.textSecondary
        : (positive ? TradingTokens.positive : TradingTokens.negative);
    final glyph = neutral ? '—' : (positive ? '▲' : '▼');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          glyph,
          style: TradingTokens.mono(
            size: size - 1,
            weight: FontWeight.w700,
            color: color,
          ),
        ),
        const SizedBox(width: TradingTokens.spaceXxs),
        Text(
          text,
          style: TradingTokens.mono(size: size, weight: weight, color: color),
        ),
      ],
    );
  }
}

class TradingSkeleton extends StatelessWidget {
  const TradingSkeleton({super.key, this.rows = 5});

  final int rows;

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.all(TradingTokens.spaceSm),
      itemCount: rows,
      itemBuilder: (_, i) {
        final widthFactor = 0.55 + ((i * 17) % 40) / 100.0;
        return Container(
          height: TradingTokens.rowHeight,
          margin: const EdgeInsets.only(bottom: TradingTokens.spaceXs),
          alignment: Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: widthFactor,
            child: Container(
              height: 12,
              color: TradingTokens.surfaceHover,
            ),
          ),
        );
      },
    );
  }
}

class TradingFocusable extends StatefulWidget {
  const TradingFocusable({
    super.key,
    required this.child,
    this.onTap,
    this.tooltip,
    this.selected = false,
    this.selectedColor,
    this.backgroundColor,
    this.borderColor,
    this.padding,
  });

  final Widget child;
  final VoidCallback? onTap;
  final String? tooltip;
  final bool selected;
  final Color? selectedColor;
  final Color? backgroundColor;
  final Color? borderColor;
  final EdgeInsetsGeometry? padding;

  @override
  State<TradingFocusable> createState() => _TradingFocusableState();
}

class _TradingFocusableState extends State<TradingFocusable> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final bg = widget.selected
        ? (widget.selectedColor ?? TradingTokens.surfaceActive)
        : _hovered && enabled
        ? TradingTokens.surfaceHover
        : (widget.backgroundColor ?? Colors.transparent);
    final border = _focused
        ? TradingTokens.borderFocus
        : (widget.borderColor ?? Colors.transparent);
    final borderWidth = _focused
        ? TradingTokens.focusRingWidth
        : (widget.borderColor != null ? TradingTokens.hairlineWidth : 0.0);

    Widget content = Focus(
      canRequestFocus: enabled,
      onFocusChange: (f) => setState(() => _focused = f),
      onKeyEvent: (node, event) {
        if (!enabled) return KeyEventResult.ignored;
        if (event is KeyDownEvent &&
            (event.logicalKey == LogicalKeyboardKey.enter ||
                event.logicalKey == LogicalKeyboardKey.space)) {
          widget.onTap!();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            padding: widget.padding,
            decoration: BoxDecoration(
              color: bg,
              border: borderWidth > 0
                  ? Border.all(color: border, width: borderWidth)
                  : null,
            ),
            child: widget.child,
          ),
        ),
      ),
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      content = Tooltip(
        message: widget.tooltip!,
        waitDuration: const Duration(milliseconds: 350),
        decoration: BoxDecoration(
          color: TradingTokens.surfaceRaised,
          border: Border.all(color: TradingTokens.borderDefault),
        ),
        textStyle: TradingTokens.mono(
          size: TradingTokens.sizeTertiary,
          color: TradingTokens.textPrimary,
        ),
        child: content,
      );
    }
    return content;
  }
}

Future<void> showTradingShortcutsDialog(
  BuildContext context, {
  required String title,
  required List<(String key, String action)> bindings,
}) {
  return showDialog<void>(
    context: context,
    barrierColor: TradingTokens.surfaceOverlay,
    builder: (ctx) => AlertDialog(
      backgroundColor: TradingTokens.surfaceRaised,
      shape: TradingTokens.sharpShape,
      titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      title: Text(
        title.toUpperCase(),
        style: TradingTokens.mono(
          size: TradingTokens.sizeStandard,
          weight: FontWeight.w700,
          color: TradingTokens.textPrimary,
        ),
      ),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (k, action) in bindings)
              Container(
                padding: const EdgeInsets.symmetric(
                  vertical: TradingTokens.spaceXs,
                ),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: TradingTokens.borderSubtle),
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: TradingTokens.spaceXs,
                        vertical: TradingTokens.spaceXxs,
                      ),
                      decoration: BoxDecoration(
                        color: TradingTokens.surfacePanel,
                        border: Border.all(color: TradingTokens.borderDefault),
                      ),
                      child: Text(
                        k,
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeTertiary,
                          weight: FontWeight.w700,
                          color: TradingTokens.accent,
                        ),
                      ),
                    ),
                    const SizedBox(width: TradingTokens.spaceSm),
                    Expanded(
                      child: Text(
                        action,
                        style: TradingTokens.prose(
                          size: TradingTokens.sizeSecondary,
                          color: TradingTokens.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(ctx),
          style: TradingTokens.outlineButton(),
          child: const Text('CLOSE (ESC)'),
        ),
      ],
    ),
  );
}
