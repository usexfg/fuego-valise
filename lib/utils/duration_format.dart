/// Duration formatting for block-derived estimates.
///
/// Block time is network-specific (480 s on mainnet, 10 s on testnet), so a
/// term must never be floored to whole days: a 10-block testnet epoch is ten
/// minutes, and flooring renders it as "0 days".
library;

/// Long form, e.g. "30 days", "10 minutes", "10 seconds".
String formatDuration(int seconds) {
  String unit(double value, String one, String many) {
    final text = value == value.roundToDouble()
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(1);
    return '$text ${value == 1 ? one : many}';
  }

  if (seconds >= 86400) return unit(seconds / 86400, 'day', 'days');
  if (seconds >= 3600) return unit(seconds / 3600, 'hour', 'hours');
  if (seconds >= 60) return unit(seconds / 60, 'minute', 'minutes');
  return unit(seconds.toDouble(), 'second', 'seconds');
}

/// Compact form for badges: "45s", "10m", "3h", "5d", "6mo".
String formatDurationShort(int seconds) {
  if (seconds < 60) return '${seconds}s';
  if (seconds < 3600) return '${seconds ~/ 60}m';
  if (seconds < 86400) return '${seconds ~/ 3600}h';
  if (seconds <= 30 * 86400) return '${seconds ~/ 86400}d';
  return '${(seconds / (30 * 86400)).round()}mo';
}
