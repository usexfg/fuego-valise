import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/node_connection.dart';
import '../../utils/theme.dart';

const nodePrivacyLine =
    'The node operator can see your IP address and requests, '
    'and the connection is not encrypted.';
const nodeAddressError =
    'Enter a host name or IP address with an optional port, '
    'for example node.example.com:18180.';

typedef NodeApplied = void Function(Future<ConnectionEndpoints> result);

/// At most one node dialog at a time. Cleared when the dialog leaves the tree,
/// so one removed by the lock screen can be shown again.
bool _nodeDialogOpen = false;

Future<void> showNodeDialog(
  BuildContext context,
  NodeConnection nodes, {
  required bool useTestnet,
  NodeApplied? onApplied,
}) async {
  if (_nodeDialogOpen) return;
  _nodeDialogOpen = true;
  await showDialog<void>(
    context: context,
    builder: (_) => NodeDialog(
      nodes: nodes,
      useTestnet: useTestnet,
      onApplied: onApplied,
    ),
  );
}

/// Puts the one-time node question when [NodeConnection.needsNodeQuestion].
Future<void> askNodeQuestionIfNeeded(
  BuildContext context,
  NodeConnection nodes, {
  required bool useTestnet,
}) async {
  if (!nodes.needsNodeQuestion || _nodeDialogOpen) return;
  if (nodes.isPhone) {
    return showNodeDialog(context, nodes, useTestnet: useTestnet);
  }
  _nodeDialogOpen = true;
  await showDialog<void>(
    context: context,
    builder: (_) => OwnNodeQuestion(nodes: nodes, useTestnet: useTestnet),
  );
}

class OwnNodeQuestion extends StatefulWidget {
  final NodeConnection nodes;
  final bool useTestnet;

  const OwnNodeQuestion({
    super.key,
    required this.nodes,
    required this.useTestnet,
  });

  @override
  State<OwnNodeQuestion> createState() => _OwnNodeQuestionState();
}

class _OwnNodeQuestionState extends State<OwnNodeQuestion> {
  @override
  void dispose() {
    _nodeDialogOpen = false;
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

class NodeDialog extends StatefulWidget {
  final NodeConnection nodes;
  final bool useTestnet;
  final NodeApplied? onApplied;

  const NodeDialog({
    super.key,
    required this.nodes,
    required this.useTestnet,
    this.onApplied,
  });

  @override
  State<NodeDialog> createState() => _NodeDialogState();
}

class _NodeDialogState extends State<NodeDialog> {
  final _address = TextEditingController();
  late bool _own;
  late bool _automatic;
  NodeChoice? _picked;
  List<NodeCandidate>? _candidates;
  String? _error;

  @override
  void initState() {
    super.initState();
    final choice = widget.nodes.choice;
    _own = choice.kind == NodeChoiceKind.ownNode;
    _automatic = choice.kind != NodeChoiceKind.named;
    if (!_automatic) _picked = choice;
    unawaited(_check());
  }

  @override
  void dispose() {
    _nodeDialogOpen = false;
    _address.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    List<NodeCandidate> found;
    try {
      found = await widget.nodes.candidates();
    } catch (_) {
      found = const [];
    }
    if (mounted) setState(() => _candidates = found);
  }

  void _cancel() {
    unawaited(widget.nodes.markNodeQuestionAnswered());
    Navigator.of(context).pop();
  }

  NodeChoice? _chosen() {
    if (_own) return const NodeChoice.ownNode();
    if (_automatic) return const NodeChoice.automatic();
    final typed = _address.text.trim();
    if (typed.isEmpty) return _picked;
    return NodeConnection.parseNodeAddress(
      typed,
      port: widget.nodes.networkConfig.daemonRpcPort,
    );
  }

  void _save() {
    final choice = _chosen();
    if (choice == null) {
      setState(() {
        _error = _address.text.trim().isEmpty
            ? 'Choose a node or type an address.'
            : nodeAddressError;
      });
      return;
    }
    final unchanged =
        choice == widget.nodes.choice && !widget.nodes.fallbackActive;
    Navigator.of(context).pop();
    if (unchanged) {
      unawaited(widget.nodes.markNodeQuestionAnswered());
      return;
    }
    final result = widget.nodes.setNodeChoice(
      choice,
      useTestnet: widget.useTestnet,
    );
    final onApplied = widget.onApplied;
    if (onApplied == null) {
      unawaited(result);
    } else {
      onApplied(result);
    }
  }

  @override
  Widget build(BuildContext context) {
    final manual = !_own && !_automatic;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _cancel();
      },
      child: AlertDialog(
        backgroundColor: AppTheme.cardColor,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        title: const Text(
          'Node',
          style: TextStyle(color: AppTheme.textPrimary),
        ),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  nodePrivacyLine,
                  style: TextStyle(
                    color: AppTheme.textSecondary,
                    fontSize: 12,
                  ),
                ),
                if (!widget.nodes.isPhone)
                  _checkbox(
                    'Run my own node',
                    _own,
                    (value) => setState(() => _own = value),
                  ),
                _checkbox(
                  'Choose automatically',
                  _automatic,
                  _own ? null : (value) => setState(() => _automatic = value),
                ),
                ..._nodeList(manual),
                const SizedBox(height: 8),
                TextField(
                  controller: _address,
                  enabled: manual,
                  autocorrect: false,
                  style: const TextStyle(color: AppTheme.textPrimary),
                  decoration: InputDecoration(
                    labelText: 'Another node',
                    hintText: 'node.example.com:18180',
                    errorText: _error,
                    errorMaxLines: 4,
                  ),
                  onChanged: (_) => setState(() => _error = null),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _cancel,
            child: const Text(
              'Cancel',
              style: TextStyle(color: AppTheme.textSecondary),
            ),
          ),
          ElevatedButton(onPressed: _save, child: const Text('Save')),
        ],
      ),
    );
  }

  Widget _checkbox(String title, bool value, ValueChanged<bool>? onChanged) {
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      activeColor: AppTheme.primaryColor,
      title: Text(title, style: const TextStyle(color: AppTheme.textPrimary)),
      value: value,
      onChanged: onChanged == null ? null : (v) => onChanged(v ?? false),
    );
  }

  List<Widget> _nodeList(bool enabled) {
    final found = _candidates;
    if (found == null) {
      return const [
        Row(
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Checking known nodes...',
                style: TextStyle(color: AppTheme.textSecondary),
              ),
            ),
          ],
        ),
      ];
    }
    return [for (final node in found) _nodeTile(node, enabled)];
  }

  Widget _nodeTile(NodeCandidate node, bool enabled) {
    final choice = NodeChoice.named(node.host, node.port);
    final selected = _address.text.trim().isEmpty && _picked == choice;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      enabled: enabled,
      selected: selected,
      selectedColor: AppTheme.primaryColor,
      leading: Icon(
        selected ? Icons.radio_button_checked : Icons.radio_button_off,
      ),
      title: Text('${node.host}:${node.port}'),
      subtitle: Text(
        node.reachable
            ? 'Reachable · height ${node.height} · '
                  '${node.responseTime.inMilliseconds} ms'
            : 'Not reachable',
      ),
      onTap: () => setState(() {
        _picked = choice;
        _address.clear();
        _error = null;
      }),
    );
  }
}
