import 'package:flutter/material.dart';

import '../../services/node_connection.dart';
import '../../utils/theme.dart';

/// The known nodes as last probed; [candidates] is null while probing.
class KnownNodes extends StatelessWidget {
  final List<NodeCandidate>? candidates;
  final NodeChoice? selected;
  final bool enabled;
  final ValueChanged<NodeChoice> onPicked;

  const KnownNodes({
    super.key,
    required this.candidates,
    required this.selected,
    required this.enabled,
    required this.onPicked,
  });

  @override
  Widget build(BuildContext context) {
    final found = candidates;
    if (found == null) {
      return const Row(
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
      );
    }
    return Column(children: [for (final node in found) _tile(node)]);
  }

  String _summary(NodeCandidate node) {
    if (!node.reachable) return 'Not reachable';
    final time = node.responseTime.inMilliseconds;
    return 'Reachable · height ${node.height} · $time ms';
  }

  Widget _tile(NodeCandidate node) {
    final choice = NodeChoice.named(node.host, node.port);
    final picked = selected == choice;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      enabled: enabled,
      selected: picked,
      selectedColor: AppTheme.primaryColor,
      leading: Icon(
        picked ? Icons.radio_button_checked : Icons.radio_button_off,
      ),
      title: Text('${node.host}:${node.port}'),
      subtitle: Text(_summary(node)),
      onTap: () => onPicked(choice),
    );
  }
}
