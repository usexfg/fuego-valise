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

/// Least network fee of a transaction, in XFG atomic units. From v11 the fee is
/// 1000 atoms per output where that is more, and walletd settles it.
const int txFee = 8000;

/// XFG a "max" amount leaves for the fee: enough for 300 outputs.
const int networkFeeReserve = 300000;

/// Amounts move in notes from v11: these are the smallest XFG and ΗΞΔŦ ones.
const int smallestXfgNote = 1000;
const int smallestHeatNote = 100000;
const String heatStepRule = 'ΗΞΔŦ moves in steps of 0.01.';

/// The part of [atomic] that notes of this size can carry.
int wholeNotes(int atomic, int smallestNote) => atomic - atomic % smallestNote;

/// Decoys per input. Mainnet refuses smaller rings.
const int defaultMixin = 8;

/// Limit order price step (suite `ORDER_PRICE_TICK`): 0.00001.
const int orderPriceTick = atomicPerCoin ~/ 100000;

/// Format atomic units to XFG string.
String formatXfg(int atomic) {
  return (atomic / atomicPerCoin).toStringAsFixed(decimalPlaces);
}

final String networkFeeText = 'from ${formatXfg(txFee)} XFG';
