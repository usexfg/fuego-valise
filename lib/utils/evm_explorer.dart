/// Block-explorer links for the EVM chains the wallet supports.
///
/// Only chains whose explorer host is known are listed. A chain that is not
/// listed returns `null`, so a caller hides the link instead of guessing a host
/// that would 404 or, worse, resolve to a different chain and show someone
/// else's transaction for the same hash.
///
/// The list is hand-written because `chains.yaml` carries no explorer field:
/// adding one would make every chain entry require a URL the generator cannot
/// verify, and a wrong-but-present URL is worse than a missing link.
class EvmExplorer {
  const EvmExplorer._();

  /// Chain key (lowercase, as in `chains.yaml`) to explorer base URL.
  static const Map<String, String> bases = {
    'eth': 'https://etherscan.io',
    'arb': 'https://arbiscan.io',
    'base': 'https://basescan.org',
    'bsc': 'https://bscscan.com',
    'poly': 'https://polygonscan.com',
    'op': 'https://optimistic.etherscan.io',
    'avax': 'https://snowtrace.io',
    'cro': 'https://cronoscan.com',
    'monad': 'https://explorer.monad.xyz',
    'xpl': 'https://explorer.plasma.to',
    'pls': 'https://scan.pulsechain.com',
    'uni': 'https://uniscan.xyz',
    'bob': 'https://explorer.gobob.xyz',
    'linea': 'https://lineascan.build',
    'zksync': 'https://explorer.zksync.io',
    'ink': 'https://explorer.inkonchain.com',
    'rsk': 'https://explorer.rsk.co',
    'gnosis': 'https://gnosisscan.io',
    'flare': 'https://flarescan.com',
    'kaia': 'https://kaiascan.io',
    'scroll': 'https://scrollscan.com',
    'abstract': 'https://abscan.org',
    'plume': 'https://explorer.plume.org',
    'soneium': 'https://soneium.blockscout.com',
    'moonriver': 'https://moonriver.moonscan.io',
    'peaq': 'https://explorer.peaq.xyz',
    'sei': 'https://seitrace.com',
  };

  /// The explorer host for [chainKey], or null when none is known.
  static String? baseUrl(String chainKey) =>
      bases[chainKey.trim().toLowerCase()];

  static bool supports(String chainKey) => baseUrl(chainKey) != null;

  /// Explorer page for a transaction, or null for an unknown chain or a hash
  /// that is not 32 bytes of hex.
  static String? txUrl(String chainKey, String txHash) {
    final base = baseUrl(chainKey);
    if (base == null) return null;
    final hash = _normalizeHex(txHash, 64);
    return hash == null ? null : '$base/tx/$hash';
  }

  /// Explorer page for an account, or null for an unknown chain or an address
  /// that is not 20 bytes of hex.
  static String? addressUrl(String chainKey, String address) {
    final base = baseUrl(chainKey);
    if (base == null) return null;
    final account = _normalizeHex(address, 40);
    return account == null ? null : '$base/address/$account';
  }

  /// `0x` + lowercase hex of exactly [hexLength] digits, or null.
  ///
  /// Lowercase on purpose: explorers accept any case, and a mixed-case value
  /// that fails its checksum is far more likely a typo than a real address.
  static String? _normalizeHex(String value, int hexLength) {
    final trimmed = value.trim();
    final clean = trimmed.startsWith('0x') || trimmed.startsWith('0X')
        ? trimmed.substring(2)
        : trimmed;
    if (!RegExp('^[0-9a-fA-F]{$hexLength}\$').hasMatch(clean)) return null;
    return '0x${clean.toLowerCase()}';
  }
}
