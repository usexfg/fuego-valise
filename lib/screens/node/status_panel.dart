import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../utils/theme.dart';
import 'node_status.dart';

/// Wallet, Node and Swaps, re-read from [read] while shown.
class StatusPanel extends StatefulWidget {
  final StatusInput Function() read;
  final VoidCallback onRetry;
  final VoidCallback onChooseAutomatic;
  final VoidCallback onReopenWallet;
  final List<String> Function() details;

  /// Keep showing the panel when everything works.
  final bool alwaysShow;
  final Duration interval;

  /// The page under the panel. It loses its top inset while the panel shows.
  final Widget? child;

  const StatusPanel({
    super.key,
    required this.read,
    required this.onRetry,
    required this.onChooseAutomatic,
    required this.onReopenWallet,
    required this.details,
    this.alwaysShow = true,
    this.interval = const Duration(seconds: 2),
    this.child,
  });

  @override
  State<StatusPanel> createState() => _StatusPanelState();
}

class _StatusPanelState extends State<StatusPanel> {
  static const _openingPatience = Duration(seconds: 30);

  Timer? _timer;
  Timer? _openingTimer;
  bool _openingTooLong = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(widget.interval, (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer?.cancel();
    _openingTimer?.cancel();
    super.dispose();
  }

  void _timeOpening(bool opening) {
    if (!opening) {
      _openingTimer?.cancel();
      _openingTimer = null;
      _openingTooLong = false;
      return;
    }
    _openingTimer ??= Timer(
      _openingPatience,
      () => setState(() => _openingTooLong = true),
    );
  }

  void _showDetails() {
    final text = widget.details().join('\n');
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppTheme.cardColor,
        title: const Text(
          'Details',
          style: TextStyle(color: AppTheme.textPrimary),
        ),
        content: SingleChildScrollView(
          child: SelectableText(
            text,
            style: const TextStyle(color: AppTheme.textSecondary, fontSize: 12),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: text)),
            child: const Text('Copy'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final panel = _panel(context);
    final child = widget.child;
    if (child == null) return panel ?? const SizedBox.shrink();
    return Column(
      children: [
        panel ?? const SizedBox.shrink(),
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: panel != null,
            child: child,
          ),
        ),
      ],
    );
  }

  Widget? _panel(BuildContext context) {
    final input = widget.read();
    final view = describeStatus(input);
    _timeOpening(input.walletOpening);
    final labelled =
        input.fallbackActive || input.namedNodeDown || input.nodeUnconfirmed;
    final healthy =
        view.node.level == StatusLevel.ok &&
        view.wallet.level == StatusLevel.ok &&
        !labelled;
    if (healthy && !widget.alwaysShow) return null;
    final canRetry =
        !input.serviceRunning ||
        view.node.level == StatusLevel.problem ||
        input.fallbackActive;
    final canReopen = !canRetry && _openingTooLong;

    return Material(
      color: AppTheme.surfaceColor,
      child: SafeArea(
        bottom: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.4,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (input.fallbackActive) _notice(fallbackNotice),
                if (input.namedNodeDown) ...[
                  _notice(namedDownNotice),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      onPressed: widget.onChooseAutomatic,
                      child: const Text('Choose automatically'),
                    ),
                  ),
                ],
                if (input.nodeUnconfirmed) _notice(unconfirmedNotice),
                _line('Wallet', view.wallet),
                _line('Node', view.node),
                _line('Swaps', view.swaps),
                Wrap(
                  alignment: WrapAlignment.end,
                  children: [
                    if (canRetry || canReopen)
                      TextButton(
                        onPressed: canRetry
                            ? widget.onRetry
                            : widget.onReopenWallet,
                        child: const Text('Retry'),
                      ),
                    TextButton(
                      onPressed: _showDetails,
                      child: const Text('Details'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _notice(String text) =>
      _row(Icons.info_outline, AppTheme.warningColor, text, text);

  Widget _line(String name, StatusLine line) {
    final (icon, color) = switch (line.level) {
      StatusLevel.ok => (Icons.check_circle_outline, AppTheme.successColor),
      StatusLevel.busy => (Icons.hourglass_empty, AppTheme.warningColor),
      StatusLevel.problem => (Icons.error_outline, AppTheme.errorColor),
      StatusLevel.off => (Icons.remove_circle_outline, AppTheme.textMuted),
    };
    return _row(icon, color, '$name: ${line.text}', '$name: ${line.text}');
  }

  Widget _row(IconData icon, Color color, String text, String label) {
    return Semantics(
      container: true,
      label: label,
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: color, size: 14),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  text,
                  style: const TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
