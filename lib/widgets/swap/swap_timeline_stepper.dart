import 'package:flutter/material.dart';
import '../../services/swap_daemon_client.dart';
import '../../utils/trading_tokens.dart';

class SwapTimelineStepper extends StatelessWidget {
  const SwapTimelineStepper({super.key, required this.swap});

  final SwapInfo swap;

  static const List<_StepDef> _adaptorSteps = [
    _StepDef(id: 10, label: 'KEYS', icon: Icons.vpn_key),
    _StepDef(id: 11, label: 'ESCROW', icon: Icons.lock),
    _StepDef(id: 12, label: 'PRESIGS', icon: Icons.draw),
    _StepDef(id: 13, label: 'CTR LOCK', icon: Icons.anchor),
    _StepDef(id: 17, label: 'SPV', icon: Icons.verified),
    _StepDef(id: 18, label: 'SECRET SPV', icon: Icons.key),
    _StepDef(id: 14, label: 'REVEALED', icon: Icons.check_circle),
    _StepDef(id: 15, label: 'COMPLETE', icon: Icons.done_all),
  ];

  static const List<_StepDef> _afkSteps = [
    _StepDef(id: 100, label: 'LOCKED', icon: Icons.lock),
    _StepDef(id: 101, label: 'ACCEPTED', icon: Icons.handshake),
    _StepDef(id: 102, label: 'CLAIMED', icon: Icons.verified),
    _StepDef(id: 103, label: 'REFUNDED', icon: Icons.replay),
  ];

  static const Map<int, int> _adaptorIndex = {
    10: 0,
    11: 1,
    12: 2,
    13: 3,
    17: 4,
    18: 5,
    14: 6,
    15: 7,
  };

  static const Map<int, int> _afkIndex = {100: 0, 101: 1, 102: 2, 103: 3};

  static const Map<String, int> _nameToAdaptorId = {
    'ADAPTOR_KEYS_EXCHANGED': 10,
    'ADAPTOR_ESCROW_FUNDED': 11,
    'ADAPTOR_PRESIGS_READY': 12,
    'ADAPTOR_CTR_LOCKED': 13,
    'ADAPTOR_WAITING_SPV': 17,
    'ADAPTOR_SECRET_CONFIRMED_SPV': 18,
    'ADAPTOR_SECRET_REVEALED': 14,
    'ADAPTOR_XFG_SPENT': 15,
    'ADAPTOR_REFUNDED': 16,
  };

  static const Map<String, int> _nameToAfkId = {
    'AFK_OFFER_LOCKED': 100,
    'AFK_OFFER_ACCEPTED': 101,
    'AFK_CLAIMED': 102,
    'AFK_REFUNDED': 103,
  };

  bool get _isAfk => _nameToAfkId.containsKey(swap.state);

  List<_StepDef> get _steps => _isAfk ? _afkSteps : _adaptorSteps;

  int _stepIndex(String state) {
    if (_isAfk) {
      final id = _nameToAfkId[state];
      return id != null ? (_afkIndex[id] ?? 0) : 0;
    }
    final id = _nameToAdaptorId[state];
    if (id != null) return _adaptorIndex[id] ?? 0;
    final numeric = int.tryParse(state);
    if (numeric != null) {
      if (_adaptorIndex.containsKey(numeric)) return _adaptorIndex[numeric]!;
      if (_afkIndex.containsKey(numeric)) return _afkIndex[numeric]!;
    }
    return 0;
  }

  bool _isCompleted(int stepPos, int currentPos) {
    return swap.isTerminal ? stepPos <= currentPos : stepPos < currentPos;
  }

  String _formatTimestamp(int seconds) {
    if (seconds <= 0) return '';
    try {
      final dt = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      final y = dt.year.toString().padLeft(4, '0');
      final m = dt.month.toString().padLeft(2, '0');
      final d = dt.day.toString().padLeft(2, '0');
      final hh = dt.hour.toString().padLeft(2, '0');
      final mm = dt.minute.toString().padLeft(2, '0');
      return '$y-$m-$d $hh:$mm';
    } catch (_) {
      return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final steps = _steps;
    final currentPos = _stepIndex(swap.state);
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= TradingTokens.breakpointMedium) {
          return _buildHorizontal(steps, currentPos);
        }
        return _buildVertical(steps, currentPos);
      },
    );
  }

  Widget _buildHorizontal(List<_StepDef> steps, int currentPos) {
    final ts = _formatTimestamp(swap.updatedAt);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (int i = 0; i < steps.length; i++) ...[
              Expanded(child: _buildStep(steps[i], i, currentPos)),
              if (i < steps.length - 1)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 11),
                    child: Container(
                      height: 2,
                      color: i < currentPos
                          ? TradingTokens.positive
                          : TradingTokens.borderDefault,
                    ),
                  ),
                ),
            ],
          ],
        ),
        if (ts.isNotEmpty) ...[
          const SizedBox(height: TradingTokens.spaceXs),
          Text(
            'UPD $ts',
            style: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              color: TradingTokens.textTertiary,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildVertical(List<_StepDef> steps, int currentPos) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (int i = 0; i < steps.length; i++)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Column(
                children: [
                  _buildSquare(steps[i], i, currentPos),
                  if (i < steps.length - 1)
                    Container(
                      width: 2,
                      height: 18,
                      color: i < currentPos
                          ? TradingTokens.positive
                          : TradingTokens.borderDefault,
                    ),
                ],
              ),
              const SizedBox(width: TradingTokens.spaceSm),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        steps[i].label,
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeTertiary,
                          weight: i == currentPos
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: _isCompleted(i, currentPos)
                              ? TradingTokens.positive
                              : i == currentPos
                              ? TradingTokens.accent
                              : TradingTokens.textTertiary,
                        ),
                      ),
                      if (i == currentPos) ...[
                        Text(
                          swap.displayState,
                          style: TradingTokens.mono(
                            size: TradingTokens.sizeTertiary,
                            color: TradingTokens.textSecondary,
                          ),
                        ),
                        if (swap.updatedAt > 0)
                          Text(
                            _formatTimestamp(swap.updatedAt),
                            style: TradingTokens.mono(
                              size: TradingTokens.sizeTertiary,
                              color: TradingTokens.textTertiary,
                            ),
                          ),
                      ],
                      const SizedBox(height: TradingTokens.spaceXs),
                    ],
                  ),
                ),
              ),
            ],
          ),
      ],
    );
  }

  Widget _buildStep(_StepDef step, int pos, int currentPos) {
    final completed = _isCompleted(pos, currentPos);
    final current = pos == currentPos;
    return Column(
      children: [
        _buildSquare(step, pos, currentPos),
        const SizedBox(height: TradingTokens.spaceXs),
        Text(
          step.label,
          textAlign: TextAlign.center,
          style: TradingTokens.mono(
            size: TradingTokens.sizeTertiary,
            weight: current ? FontWeight.w700 : FontWeight.w500,
            color: completed
                ? TradingTokens.positive
                : current
                ? TradingTokens.accent
                : TradingTokens.textTertiary,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }

  Widget _buildSquare(_StepDef step, int pos, int currentPos) {
    final completed = _isCompleted(pos, currentPos);
    final current = pos == currentPos;
    final Color bg = completed
        ? TradingTokens.positive
        : current
        ? TradingTokens.accentTint
        : TradingTokens.surfacePanel;
    final Color border = completed
        ? TradingTokens.positive
        : current
        ? TradingTokens.accent
        : TradingTokens.borderDefault;
    final Widget icon = completed
        ? const Icon(Icons.check, size: 12, color: TradingTokens.onSolid)
        : Icon(
            step.icon,
            size: 12,
            color: current ? TradingTokens.accent : TradingTokens.textTertiary,
          );

    return Container(
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: border, width: TradingTokens.hairlineWidth),
      ),
      child: Center(child: icon),
    );
  }
}

class _StepDef {
  const _StepDef({required this.id, required this.label, required this.icon});
  final int id;
  final String label;
  final IconData icon;
}
