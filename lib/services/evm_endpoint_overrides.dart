/// Endpoints the user configured per EVM chain, held once for the session.
///
/// Swap settings persist a primary and a fallback endpoint in secure storage,
/// but the wallet services are constructed in several places with no shared
/// instance to hand them to. This registry is the hand-off: the settings screen
/// records the pair when it loads and when it saves, and every
/// [Web3MultiChainService] built afterwards picks it up instead of the shipped
/// public endpoints.
///
/// Deliberately in memory only: the values themselves are already persisted,
/// and a stale entry cannot outlive the process that set it. Empty or blank
/// entries mean "use the shipped endpoints", never "fall back to nothing".
class EvmEndpointOverrides {
  const EvmEndpointOverrides._();

  static final Map<String, List<String>> _byChain = {};

  /// The endpoints configured for [chain], or null when none were set.
  static List<String>? forChain(String chain) {
    final urls = _byChain[chain.trim().toLowerCase()];
    return urls == null ? null : List<String>.unmodifiable(urls);
  }

  /// Remember [urls] for [chain]. Blank entries are dropped and duplicates
  /// removed while keeping order; an effectively empty list forgets the chain.
  static void remember(String chain, Iterable<String> urls) {
    final key = chain.trim().toLowerCase();
    final cleaned = <String>[];
    for (final raw in urls) {
      final url = raw.trim();
      if (url.isNotEmpty && !cleaned.contains(url)) cleaned.add(url);
    }
    if (cleaned.isEmpty) {
      _byChain.remove(key);
    } else {
      _byChain[key] = cleaned;
    }
  }

  /// Drop any configured endpoints for [chain].
  static void forget(String chain) =>
      _byChain.remove(chain.trim().toLowerCase());

  /// Test seam: clear every override.
  static void clear() => _byChain.clear();
}
