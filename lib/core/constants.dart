/// Inlined from fuego_core — only what the wallet actually uses.

/// Default RPC port for Fuego daemon.
const int defaultRpcPort = 18180;

/// Atomic units per XFG coin (10^7).
const int atomicPerCoin = 10000000;

/// USD per ΗΞΔŦ at launch (suite `FCI_HEARTHSTONE_INITIAL_CENTS`).
const double heatLaunchUsd = 1.58;

/// XFG per ΗΞΔŦ at launch (suite `HEAT_LAUNCH_RATIO_NUM`).
const int xfgPerHeatAtLaunch = 8;

const double heatPerXfgAtLaunch = 1 / xfgPerHeatAtLaunch;

const double xfgLaunchUsd = heatLaunchUsd / xfgPerHeatAtLaunch;

/// Mainnet block that starts ΗΞΔŦ trading (suite `UPGRADE_HEIGHT_V11`).
const int heatLaunchHeight = 1111111;

/// Testnet block that starts it (suite `TESTNET_UPGRADE_HEIGHT_V11`).
const int testnetHeatLaunchHeight = 30;

/// Decimal places for XFG display.
const int decimalPlaces = 7;

/// Average block time in seconds.
const int avgBlockTime = 480;

/// walletd waits up to a minute for its node. Giving up sooner would report a
/// transaction that was sent as failed.
const Duration walletdSpendTimeout = Duration(minutes: 2);

/// Default transaction fee in atomic units.
const int txFee = 8000;

/// Network fee of a ΗΞΔŦ send, in XFG atomic units. ΗΞΔŦ cannot pay it:
/// consensus wants ΗΞΔŦ in to equal ΗΞΔŦ out.
const int heatSendFeeXfgAtomic = 8000;

/// Decoys per input. Mainnet refuses smaller rings.
const int defaultMixin = 8;

/// Limit order price step (suite `ORDER_PRICE_TICK`): 0.00001.
const int orderPriceTick = atomicPerCoin ~/ 100000;

/// Format atomic units to XFG string.
String formatXfg(int atomic) {
  return (atomic / atomicPerCoin).toStringAsFixed(decimalPlaces);
}
