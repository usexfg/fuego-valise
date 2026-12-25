import '../core/constants.dart';
import '../services/swap_daemon_client.dart';

final BigInt _maxAmount = BigInt.from(0x7fffffffffffffff);

/// Atomic units of a typed XFG, HEAT, price or share amount. Refuses anything
/// that is not a positive decimal with at most seven places; never rounds.
int parseHearthAmount(String text) => int.parse(
  SwapDaemonClient.decimalToAtomic(text, decimalPlaces, maximum: _maxAmount),
);

int? tryParseHearthAmount(String text) {
  try {
    return parseHearthAmount(text);
  } on FormatException {
    return null;
  }
}

/// Exact decimal form of an atomic amount.
String formatHearthAmount(int atomic) {
  final fraction = (atomic % atomicPerCoin).toString();
  return '${atomic ~/ atomicPerCoin}.${fraction.padLeft(decimalPlaces, '0')}';
}

/// [atomic] less 1% slippage, rounded down.
int lessSlippage(int atomic) =>
    (BigInt.from(atomic) * BigInt.from(99) ~/ BigInt.from(100)).toInt();

/// floor(a * b / c) without overflowing 64 bits.
int mulDiv(int a, int b, int c) =>
    (BigInt.from(a) * BigInt.from(b) ~/ BigInt.from(c)).toInt();
