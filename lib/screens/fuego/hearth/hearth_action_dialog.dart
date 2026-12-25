import 'package:flutter/material.dart';
import '../../../utils/hearth_theme.dart';

/// Shows what is about to be sent, sends it once on Confirm, and shows the
/// outcome. It cannot be dismissed while the send is in flight. True once sent.
Future<bool> confirmHearthAction(
  BuildContext context, {
  required String title,
  required List<(String, String)> details,
  required Future<String> Function() send,
}) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          _HearthActionDialog(title: title, details: details, send: send),
    ) ??
    false;

class _HearthActionDialog extends StatefulWidget {
  final String title;
  final List<(String, String)> details;
  final Future<String> Function() send;

  const _HearthActionDialog({
    required this.title,
    required this.details,
    required this.send,
  });

  @override
  State<_HearthActionDialog> createState() => _HearthActionDialogState();
}

class _HearthActionDialogState extends State<_HearthActionDialog> {
  bool _sending = false;
  String? _txHash;
  String? _failure;

  bool get _finished => _txHash != null || _failure != null;

  Future<void> _confirm() async {
    if (_sending || _finished) return;
    setState(() => _sending = true);
    try {
      final txHash = await widget.send();
      if (mounted) setState(() => _txHash = txHash);
    } catch (e) {
      if (mounted) setState(() => _failure = e.toString());
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_sending && !_finished,
      child: AlertDialog(
        backgroundColor: HearthTheme.bgCard,
        title: Text(
          widget.title,
          style: HearthTheme.mono(
            size: 16,
            weight: FontWeight.w700,
            color: HearthTheme.textWhite,
          ),
        ),
        content: SingleChildScrollView(child: _body()),
        actions: _actions(),
      ),
    );
  }

  Widget _body() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (label, value) in widget.details) ...[
          Text(label, style: HearthTheme.label(size: 10)),
          Text(value, style: _valueStyle(HearthTheme.textWhite)),
          const SizedBox(height: 8),
        ],
        if (_txHash != null) ...[
          Text(
            'Sent. It counts once a block includes it.',
            style: _valueStyle(HearthTheme.bidPrimary),
          ),
          SelectableText(_txHash!, style: _valueStyle(HearthTheme.textPrimary)),
        ],
        if (_failure != null)
          SelectableText(
            'Failed: $_failure',
            style: _valueStyle(HearthTheme.askPrimary),
          ),
      ],
    );
  }

  static TextStyle _valueStyle(Color color) =>
      HearthTheme.mono(size: 12, color: color);

  List<Widget> _actions() {
    if (_finished) {
      return [
        TextButton(
          onPressed: () => Navigator.of(context).pop(_txHash != null),
          child: const Text('Close'),
        ),
      ];
    }
    return [
      TextButton(
        onPressed: _sending ? null : () => Navigator.of(context).pop(),
        child: const Text('Back'),
      ),
      ElevatedButton(
        onPressed: _sending ? null : _confirm,
        child: _sending
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Text('Confirm'),
      ),
    ];
  }
}
