import 'dart:math';

/// What walletd says a mint or a deposit earns now, taken from the highest
/// answer of every node it could ask.
class HearthEstimate {
  final int amount;
  final int otherNodes;

  /// True when the figure rests on one remote node's word.
  final bool singleNode;

  const HearthEstimate({
    required this.amount,
    required this.otherNodes,
    required this.singleNode,
  });

  factory HearthEstimate.fromReply(Map<String, dynamic> reply) {
    final {
      'amount': int amount,
      'otherNodes': int otherNodes,
      'singleNode': bool singleNode,
    } = reply;
    return HearthEstimate(
      amount: amount,
      otherNodes: otherNodes,
      singleNode: singleNode,
    );
  }

  String checkedBy({required String ifItLies}) {
    if (singleNode) {
      return 'Nobody. Only the node you are connected to answered. '
          'If it lies, $ifItLies.';
    }
    return switch (otherNodes) {
      0 => 'Your own node',
      1 => '1 other node',
      _ => '$otherNodes other nodes',
    };
  }
}

/// Swap fees each LP share has gathered, in percent. A share starts out worth
/// sqrt(XFG x HEAT) and only fees raise that, so a node that hides shares shows
/// up here as an implausibly large figure.
double feesPerSharePercent({
  required int xfg,
  required int heat,
  required int shares,
}) => max(0, (sqrt(xfg.toDouble() * heat) / shares - 1) * 100);
