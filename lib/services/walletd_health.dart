/// How walletd's node is doing, as its `/health` reports it.
enum NodeState { starting, syncing, ready, unreachable, wrongNetwork }

class NodeHealth {
  const NodeHealth({
    this.state = NodeState.starting,
    this.height = 0,
    this.targetHeight = 0,
    this.peers = 0,
    this.failure,
    this.address,
    this.isFallback = false,
  });

  final NodeState state;
  final int height;
  final int targetHeight;
  final int peers;
  final String? failure;

  /// host:port of the node in use.
  final String? address;

  /// The chosen node stopped answering and walletd moved to another one.
  final bool isFallback;

  factory NodeHealth.fromJson(Map<String, dynamic> json) => NodeHealth(
    state: NodeState.values.asNameMap()[json['state']] ?? NodeState.unreachable,
    height: (json['height'] as num?)?.toInt() ?? 0,
    targetHeight: (json['targetHeight'] as num?)?.toInt() ?? 0,
    peers: (json['peers'] as num?)?.toInt() ?? 0,
    failure: json['failure'] as String?,
    address: json['address'] as String?,
    isFallback: json['isFallback'] == true,
  );

  /// The node serves the wallet; while syncing it refuses most calls.
  bool get isReady => state == NodeState.ready;

  double get syncProgress =>
      targetHeight > 0 ? (height / targetHeight).clamp(0.0, 1.0) : 0.0;

  String get summary => switch (state) {
    NodeState.starting => 'Node is starting',
    NodeState.syncing when peers == 0 => 'Node is looking for peers',
    NodeState.syncing =>
      'Node is syncing: block $height of $targetHeight '
          '(${(syncProgress * 100).toStringAsFixed(1)}%)',
    NodeState.ready when isFallback => 'Connected to backup node $address',
    NodeState.ready => 'Connected',
    NodeState.unreachable =>
      'Node cannot be reached: ${failure ?? 'no answer'}',
    NodeState.wrongNetwork => 'The node is on another network',
  };
}

/// Sync state of the wallet walletd has open.
class OpenWalletHealth {
  const OpenWalletHealth({
    required this.address,
    required this.height,
    required this.targetHeight,
    required this.isSyncing,
  });

  final String address;
  final int height;
  final int targetHeight;
  final bool isSyncing;

  factory OpenWalletHealth.fromJson(Map<String, dynamic> json) =>
      OpenWalletHealth(
        address: json['address'] as String? ?? '',
        height: (json['height'] as num?)?.toInt() ?? 0,
        targetHeight: (json['targetHeight'] as num?)?.toInt() ?? 0,
        isSyncing: json['syncing'] == true,
      );
}

class WalletdHealth {
  const WalletdHealth({required this.node, this.wallet});

  final NodeHealth node;

  /// Null while no wallet is open in walletd.
  final OpenWalletHealth? wallet;

  /// Throws [FormatException] when the reply is not from a walletd that reports
  /// its node.
  factory WalletdHealth.fromJson(Map<String, dynamic> json) {
    final node = json['node'];
    if (node is! Map<String, dynamic>) {
      throw const FormatException('not a walletd health reply');
    }
    final wallet = json['wallet'];
    return WalletdHealth(
      node: NodeHealth.fromJson(node),
      wallet: wallet is Map<String, dynamic>
          ? OpenWalletHealth.fromJson(wallet)
          : null,
    );
  }
}
