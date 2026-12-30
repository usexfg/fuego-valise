enum NetworkType { mainnet, testnet }

class NetworkConfig {
  /// Seeds that earlier versions saved as the chosen node. None of these names
  /// belongs to a node.
  static const _retiredSeedHosts = {
    'node1.usexfg.org',
    'node2.usexfg.org',
    'fuego.seednode1.com',
    'fuego.seednode2.com',
    'fuego.communitynode.net',
    'testnet1.usexfg.org',
    'testnet2.usexfg.org',
    'fuego-testnet.seednode1.com',
    'fuego-testnet.seednode2.com',
  };

  final NetworkType type;
  final String name;
  final String addressPrefix;
  final String networkId;
  final int daemonRpcPort;
  final int walletRpcPort;
  final List<String> seedNodes;
  final String? explorerUrl;
  final String? faucetUrl;
  final int epochBlocks;
  final int blockTimeSec;

  const NetworkConfig({
    required this.type,
    required this.name,
    required this.addressPrefix,
    required this.networkId,
    required this.daemonRpcPort,
    required this.walletRpcPort,
    required this.seedNodes,
    this.explorerUrl,
    this.faucetUrl,
    this.epochBlocks = 900,
    this.blockTimeSec = 480,
  });

  // Mainnet configuration
  static const NetworkConfig mainnet = NetworkConfig(
    type: NetworkType.mainnet,
    name: 'Fuego Mainnet',
    addressPrefix: 'fire',
    networkId: 'fuego-mainnet',
    daemonRpcPort: 18180,
    walletRpcPort: 18189,
    seedNodes: [
      '207.244.247.64:18180',
      '195.88.57.158:18180',
      '80.89.228.157:18180',
      '216.145.84.248:18180',
    ],
    explorerUrl: 'https://explorer.usexfg.org',
    epochBlocks: 900,
    blockTimeSec: 480,
  );

  // Testnet configuration
  static const NetworkConfig testnet = NetworkConfig(
    type: NetworkType.testnet,
    name: 'Fuego Testnet',
    addressPrefix: 'TEST',
    networkId: 'fuego-testnet',
    daemonRpcPort: 28280,
    walletRpcPort: 28289,
    seedNodes: [
      '207.244.247.64:28280',
      '195.88.57.158:28280',
      '80.89.228.157:28280',
      '216.145.84.248:28280',
    ],
    explorerUrl: 'https://testnet-explorer.usexfg.org',
    faucetUrl: 'https://testnet-faucet.usexfg.org',
    epochBlocks: 900,
    blockTimeSec: 480,
  );

  // Get configuration by type
  static NetworkConfig getConfig(NetworkType type) {
    switch (type) {
      case NetworkType.mainnet:
        return mainnet;
      case NetworkType.testnet:
        return testnet;
    }
  }

  // Get all available configurations
  static List<NetworkConfig> getAllConfigs() {
    return [mainnet, testnet];
  }

  // Check if this is testnet
  bool get isTestnet => type == NetworkType.testnet;

  // Check if this is mainnet
  bool get isMainnet => type == NetworkType.mainnet;

  // Get formatted network info
  String get networkInfo => '$name ($networkId)';

  bool isSeed(String host, int port) => seedNodes.contains('$host:$port');

  /// False for a retired seed and for a seed of another network.
  bool accepts(String host, int port) =>
      !_retiredSeedHosts.contains(host) &&
      !getAllConfigs().any(
        (other) => other != this && other.isSeed(host, port),
      );

  // Get default seed node
  String get defaultSeedNode => seedNodes.isNotEmpty ? seedNodes.first : '';

  @override
  String toString() {
    return 'NetworkConfig(type: $type, name: $name, daemonPort: $daemonRpcPort, walletPort: $walletRpcPort)';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NetworkConfig && other.type == type;
  }

  @override
  int get hashCode => type.hashCode;
}
