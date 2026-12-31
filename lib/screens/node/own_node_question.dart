import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/node_connection.dart';
import '../../utils/theme.dart';

const nodePrivacyLine =
    'The node operator can see your IP address and requests, '
    'and the connection is not encrypted.';

class OwnNodeQuestion extends StatefulWidget {
  final NodeConnection nodes;
  final bool useTestnet;
  final VoidCallback onClosed;

  const OwnNodeQuestion({
    super.key,
    required this.nodes,
    required this.useTestnet,
    required this.onClosed,
  });

  @override
  State<OwnNodeQuestion> createState() => _OwnNodeQuestionState();
}

class _OwnNodeQuestionState extends State<OwnNodeQuestion> {
  @override
  void dispose() {
    widget.onClosed();
    super.dispose();
  }

  void _keepRemote() {
    unawaited(widget.nodes.markNodeQuestionAnswered());
    Navigator.of(context).pop();
  }

  void _runOwn() {
    Navigator.of(context).pop();
    unawaited(
      widget.nodes.setNodeChoice(
        const NodeChoice.ownNode(),
        useTestnet: widget.useTestnet,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _keepRemote();
      },
      child: AlertDialog(
        backgroundColor: AppTheme.cardColor,
        title: const Text(
          'Run your own node on this computer?',
          style: TextStyle(color: AppTheme.textPrimary),
        ),
        content: const Text(
          'With a remote node: $nodePrivacyLine',
          style: TextStyle(color: AppTheme.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: _keepRemote,
            child: const Text(
              'Keep using a remote node',
              style: TextStyle(color: AppTheme.textSecondary),
            ),
          ),
          ElevatedButton(
            onPressed: _runOwn,
            child: const Text('Run my own node'),
          ),
        ],
      ),
    );
  }
}
