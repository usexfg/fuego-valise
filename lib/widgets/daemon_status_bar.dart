import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/daemon_event_bus.dart';
import '../utils/theme.dart';

/// One line above the screens while the node or a daemon is not fully working.
/// Red only when something is broken; starting and syncing are not errors.
class DaemonStatusBar extends StatefulWidget {
  const DaemonStatusBar({super.key, required this.health});

  final ValueListenable<DaemonHealthSnapshot> health;

  @override
  State<DaemonStatusBar> createState() => _DaemonStatusBarState();
}

class _DaemonStatusBarState extends State<DaemonStatusBar> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<DaemonHealthSnapshot>(
      valueListenable: widget.health,
      builder: (context, health, _) {
        if (!health.isKnown || health.allHealthy) {
          return const SizedBox.shrink();
        }
        final color = health.isOnlyWaiting
            ? AppTheme.infoColor
            : AppTheme.errorColor;
        return GestureDetector(
          onTap: () => setState(() => _expanded = !_expanded),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: color.withValues(alpha: 0.12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      health.isOnlyWaiting ? Icons.sync : Icons.error_outline,
                      color: color,
                      size: 14,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        health.displayText,
                        style: TextStyle(color: color, fontSize: 11),
                        maxLines: _expanded ? null : 1,
                        overflow: _expanded ? null : TextOverflow.ellipsis,
                      ),
                    ),
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      color: color,
                      size: 16,
                    ),
                  ],
                ),
                if (_expanded) _details(context, health),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _details(BuildContext context, DaemonHealthSnapshot health) {
    final node = health.node;
    final lines = [
      if (node?.address != null) 'Node: ${node!.address}',
      if (node != null) 'Peers: ${node.peers}',
    ];
    final muted = AppTheme.textMuted.withValues(alpha: 0.6);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in lines)
            Text(
              line,
              style: const TextStyle(color: AppTheme.textMuted, fontSize: 10),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: GestureDetector(
              onTap: () {
                Clipboard.setData(
                  ClipboardData(
                    text: [health.displayText, ...lines].join('\n'),
                  ),
                );
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Status copied to clipboard'),
                    duration: Duration(seconds: 1),
                  ),
                );
              },
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.copy, size: 12, color: muted),
                  const SizedBox(width: 4),
                  Text(
                    'Copy status',
                    style: TextStyle(color: muted, fontSize: 10),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
