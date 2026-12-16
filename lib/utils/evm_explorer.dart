/// Block-explorer links for the EVM chains the wallet supports.
///
/// Only chains whose explorer host is listed in that chain's own documentation
/// are listed. A chain that is not listed returns `null`, so a caller hides the
/// link instead of guessing a host that would 404 or, worse, resolve to a
/// different chain and show someone else's transaction for the same hash.
///
/// The list is hand-written because `chains.yaml` carries no explorer field:
/// adding one would make every chain entry require a URL the generator cannot
/// verify, and a wrong-but-present URL is worse than a missing link.
///
/// Checked against each chain's docs in December 2026. Hosts that could not be
/// confirmed are deliberately absent rather than guessed:
///
/// - `pls`: scan.pulsechain.com is a directory of links, not an explorer, so it
///   has no transaction page.
/// - `moonriver`: Moonscan entered maintenance mode on 2026-08-01 and stopped
///   serving network data, and no replacement is documented.
/// - `peaq`: docs list Subscan only, which has no documented EVM `/tx/` path.
///
/// `rh`, `hyperevm`, `doma`, `beam` and `tempo` are also absent: no explorer is
/// documented for them in the registry here, and tempo is not EVM at all.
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
    // Cronoscan was deprecated on 2025-10-06; explorer.cronos.com replaced it.
    'cro': 'https://explorer.cronos.com',
    // monadscan.com is the Etherscan-powered explorer in Monad's docs;
    // monadvision.com is the other listed one, but this one has /tx/ pages.
    'monad': 'https://monadscan.com',
    // plasmascan.to is the explorer in Plasma's docs; explorer.plasma.to does
    // not exist.
    'xpl': 'https://plasmascan.to',
    'uni': 'https://uniscan.xyz',
    'bob': 'https://explorer.gobob.xyz',
    'linea': 'https://lineascan.build',
    'zksync': 'https://explorer.zksync.io',
    'ink': 'https://explorer.inkonchain.com',
    // Rootstock's docs now name explorer.rootstock.io; the old explorer.rsk.co
    // host still serves the same app.
    'rsk': 'https://explorer.rootstock.io',
    'gnosis': 'https://gnosisscan.io',
    'flare': 'https://flarescan.com',
    'kaia': 'https://kaiascan.io',
    'scroll': 'https://scrollscan.com',
    'abstract': 'https://abscan.org',
    'plume': 'https://explorer.plume.org',
    'soneium': 'https://soneium.blockscout.com',
    // Seitrace is archived; Seiscan is the explorer Sei's docs list.
    'sei': 'https://seiscan.io',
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
