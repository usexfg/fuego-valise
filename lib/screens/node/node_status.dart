import '../../services/daemon_event_bus.dart';
import '../../services/node_connection.dart';

enum StatusLevel { ok, busy, problem, off }

class StatusInput {
  final WalletdHealth? health;
  final bool serviceRunning;
  final bool isPhone;
  final bool localNode;
  final bool fallbackActive;
  final bool namedNodeDown;
  final bool nodeUnconfirmed;
  final bool swapRunning;
  final bool swapFailed;
  final bool walletLocked;
  final bool walletOpen;

  const StatusInput({
    this.health,
    this.serviceRunning = false,
    this.isPhone = false,
    this.localNode = false,
    this.fallbackActive = false,
    this.namedNodeDown = false,
    this.nodeUnconfirmed = false,
    this.swapRunning = false,
    this.swapFailed = false,
    this.walletLocked = false,
    this.walletOpen = false,
  });

  bool get walletOpening => !walletLocked && walletLocked;
}

class StatusLine {
  final String text;
  final StatusLevel level;
  const StatusLine(this.text, this.level);
}

class NodeStatusView {
  final StatusLine wallet;
  final StatusLine node;
  final StatusLine swaps;

  const NodeStatusView({
    required this.wallet,
    required this.node,
    required this.swaps,
  });
}

const fallbackNotice =
    'Using a remote node for this session. Your own node is not working.';
const namedDownNotice = 'Your chosen node is not answering.';
const unconfirmedNotice =
    'Automatic choice is not confirmed. Too few nodes answered to check it.';

NodeStatusView describeStatus(StatusInput input) {
  final node = _nodeLine(input);
  final ready = node.level == StatusLevel.ok;
  return NodeStatusView(
    node: node,
    wallet: _walletLine(input, ready),
    swaps: _swapLine(input, ready),
  );
}

bool _isReady(StatusInput input) =>
    input.serviceRunning &&
    !input.namedNodeDown &&
    input.health?.phase == 'ready';

StatusLine _walletLine(StatusInput input, bool ready) {
  final swaps = input.isPhone
      ? 'Swaps are view only.'
      : ready && input.swapRunning
      ? 'Swaps are on.'
      : 'Swaps are off.';
  if (input.walletLocked) {
    return StatusLine('The wallet is locked. $swaps', StatusLevel.off);
  }
  if (input.walletOpening) {
    return StatusLine('The wallet is still opening. $swaps', StatusLevel.busy);
  }
  if (ready) return StatusLine('Sending works. $swaps', StatusLevel.ok);
  if (input.serviceRunning &&
      !input.namedNodeDown &&
      input.health?.phase == 'syncing') {
    return StatusLine(
      'Sending may fail until the node has caught up. $swaps',
      StatusLevel.busy,
    );
  }
  return StatusLine('Sending is not available yet. $swaps', StatusLevel.busy);
}

StatusLine _nodeLine(StatusInput input) {
  if (!input.serviceRunning) {
    return const StatusLine(
      'Waiting for the wallet service. The app keeps trying.',
      StatusLevel.busy,
    );
  }
  if (input.namedNodeDown) {
    return const StatusLine('Not answering.', StatusLevel.problem);
  }
  if (_isReady(input)) return const StatusLine('Ready.', StatusLevel.ok);
  final health = input.health;
  return switch (health?.phase) {
    null || 'starting' => const StatusLine('Starting.', StatusLevel.busy),
    'loading' => const StatusLine(
      'Loading the chain. This can take several minutes.',
      StatusLevel.busy,
    ),
    'syncing' => StatusLine(_syncingText(health!), StatusLevel.busy),
    'degraded' => StatusLine(
      'Not available. ${_reason(health!, input.localNode)} '
      '${_nextRetry(health)}',
      StatusLevel.problem,
    ),
    'stopping' => const StatusLine('Stopping.', StatusLevel.busy),
    _ => const StatusLine('State unknown.', StatusLevel.problem),
  };
}

String _syncingText(WalletdHealth health) {
  final left = health.blocksLeft;
  if (left == null) return 'Syncing.';
  return left == 1 ? 'Syncing, 1 block left.' : 'Syncing, $left blocks left.';
}

String _reason(WalletdHealth health, bool localNode) {
  final error = health.lastError ?? '';
  if (error.contains('missing')) {
    return 'The node program is missing from this install.';
  }
  return localNode
      ? 'Your own node is not running.'
      : 'The remote node is not answering.';
}

String _nextRetry(WalletdHealth health) {
  final seconds = health.nextRetrySecs;
  return seconds == null || seconds <= 0
      ? 'Retrying now.'
      : 'Next try in $seconds s.';
}

StatusLine _swapLine(StatusInput input, bool ready) {
  if (input.isPhone) {
    return const StatusLine(
      'View only. Swaps need the desktop app for now.',
      StatusLevel.off,
    );
  }
  if (input.swapRunning) {
    return ready
        ? const StatusLine('Swap service is running.', StatusLevel.ok)
        : const StatusLine('Waiting for the node.', StatusLevel.busy);
  }
  if (input.swapFailed) {
    return const StatusLine(
      'Off. The swap service did not start.',
      StatusLevel.problem,
    );
  }
  return const StatusLine('Off. Set up swaps in Settings.', StatusLevel.off);
}

/// The splash warning. A node that is only slow gets none.
String? splashWarning(ConnectionEndpoints? endpoints, {required bool failed}) {
  if (endpoints == null) {
    return failed
        ? 'The wallet service has not started. The app keeps trying.'
        : null;
  }
  if (!endpoints.proxyRunning) {
    return 'The wallet service has not started. The app keeps trying.';
  }
  if (endpoints.fallbackActive) return fallbackNotice;
  if (endpoints.namedNodeDown) return namedDownNotice;
  return null;
}
