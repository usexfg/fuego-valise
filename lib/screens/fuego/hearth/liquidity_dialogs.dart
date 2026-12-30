import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../bloc/hearth/hearth_cubit.dart';
import '../../../core/constants.dart';
import '../../../models/hearth_estimate.dart';
import '../../../models/heat_amm.dart';
import '../../../utils/hearth_amount.dart';
import '../../../utils/hearth_theme.dart';
import 'hearth_action_dialog.dart';

class AddLiquidityDialog extends StatefulWidget {
  const AddLiquidityDialog({super.key});

  @override
  State<AddLiquidityDialog> createState() => _AddLiquidityDialogState();
}

class _AddLiquidityDialogState extends State<AddLiquidityDialog> {
  final _xfgController = TextEditingController();
  final _heatController = TextEditingController();
  String? _problem;
  bool _checking = false;

  @override
  void dispose() {
    _xfgController.dispose();
    _heatController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: HearthTheme.bgCard,
      title: Text(
        'Add Liquidity',
        style: HearthTheme.mono(
          size: 16,
          weight: FontWeight.w700,
          color: HearthTheme.textWhite,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _dialogInput(_xfgController, 'XFG Amount'),
            const SizedBox(height: 12),
            _dialogInput(_heatController, 'HΞ∆T Amount'),
            const SizedBox(height: 8),
            Text(
              'Both amounts must match the pool ratio within 1%.',
              style: HearthTheme.label(size: 10, color: HearthTheme.textMuted),
            ),
            if (_problem != null) _problemText(_problem!),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(
            'Cancel',
            style: HearthTheme.mono(size: 12, color: HearthTheme.textSecondary),
          ),
        ),
        ElevatedButton(
          onPressed: _checking ? null : _submit,
          style: ElevatedButton.styleFrom(
            backgroundColor: HearthTheme.bidPrimary,
            foregroundColor: HearthTheme.textWhite,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          child: Text(_checking ? 'Checking…' : 'Add'),
        ),
      ],
    );
  }

  Widget _dialogInput(TextEditingController controller, String label) {
    return Container(
      decoration: BoxDecoration(
        color: HearthTheme.bgInput,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: HearthTheme.border, width: 0.5),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: TextField(
        controller: controller,
        keyboardType: TextInputType.number,
        style: HearthTheme.mono(
          size: 14,
          weight: FontWeight.w600,
          color: HearthTheme.textWhite,
        ),
        decoration: InputDecoration(
          border: InputBorder.none,
          hintText: label,
          hintStyle: HearthTheme.mono(size: 13, color: HearthTheme.textDim),
        ),
      ),
    );
  }

  Future<void> _submit() async {
    final xfg = tryParseHearthAmount(_xfgController.text);
    final heat = tryParseHearthAmount(_heatController.text);
    if (xfg == null || heat == null) {
      setState(() => _problem = _amountRule);
      return;
    }
    if (heat % smallestHeatNote != 0) {
      setState(() => _problem = heatStepRule);
      return;
    }
    final cubit = context.read<HearthCubit>();
    final navigator = Navigator.of(context);
    setState(() {
      _problem = null;
      _checking = true;
    });
    final HearthEstimate estimate;
    try {
      estimate = await cubit.estimateAddLiquidity(
        xfgAmount: xfg,
        heatAmount: heat,
      );
    } catch (e) {
      if (mounted) setState(() => _problem = '$e');
      return;
    } finally {
      if (mounted) setState(() => _checking = false);
    }
    if (!mounted) return;
    final feesPerShare = feesPerSharePercent(
      xfg: xfg,
      heat: heat,
      shares: estimate.amount,
    );
    final sent = await confirmHearthAction(
      context,
      title: 'Add Liquidity',
      details: [
        ('XFG in', formatHearthAmount(xfg)),
        ('HΞ∆T in', formatHearthAmount(heat)),
        ('LP shares you get, at least', formatHearthAmount(estimate.amount)),
        (
          'Fees each share has earned since launch',
          '${feesPerShare.toStringAsFixed(2)}%',
        ),
        (
          'Checked by',
          estimate.checkedBy(
            ifItLies: 'part of your deposit goes to other liquidity providers',
          ),
        ),
        (
          'Privacy',
          'Your exact share count is public. When you withdraw, anyone can see '
              'that it came from this deposit, unless other deposits have the '
              'same share count. Your address stays hidden.',
        ),
        ('Network fee', networkFeeText),
      ],
      send: () => cubit.addLiquidity(
        xfgAmount: xfg,
        heatAmount: heat,
        confirmed: estimate,
      ),
    );
    if (sent) navigator.pop();
  }
}

class RemoveLiquidityDialog extends StatefulWidget {
  const RemoveLiquidityDialog({super.key, required this.sharesHeld});

  /// Null when walletd did not report it.
  final int? sharesHeld;

  @override
  State<RemoveLiquidityDialog> createState() => _RemoveLiquidityDialogState();
}

class _RemoveLiquidityDialogState extends State<RemoveLiquidityDialog> {
  late final _sharesController = TextEditingController()
    ..addListener(() => setState(() {}));
  final _minXfgController = TextEditingController();
  final _minHeatController = TextEditingController();
  String? _problem;
  bool _checking = false;

  @override
  void dispose() {
    _sharesController.dispose();
    _minXfgController.dispose();
    _minHeatController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: HearthTheme.bgCard,
      title: Text(
        'Withdraw Earnings',
        style: HearthTheme.mono(
          size: 16,
          weight: FontWeight.w700,
          color: HearthTheme.textWhite,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Enter the number of LP shares to burn. Your proportional share of pool reserves will be returned.',
              style: HearthTheme.mono(
                size: 11,
                color: HearthTheme.textSecondary,
              ),
            ),
            const SizedBox(height: 12),
            if (widget.sharesHeld case final held?) ...[
              Text(
                'You hold ${formatHearthAmount(held)} LP shares.',
                style: HearthTheme.mono(size: 11),
              ),
              const SizedBox(height: 12),
            ],
            _dialogInput(_sharesController, 'LP Shares to Burn'),
            const SizedBox(height: 12),
            _dialogInput(_minXfgController, 'Min XFG (slippage)'),
            const SizedBox(height: 12),
            _dialogInput(_minHeatController, 'Min HΞΔŦ (slippage)'),
            _payoutEstimate(context.watch<HearthCubit>().state.pool),
            if (_problem != null) _problemText(_problem!),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(
            'Cancel',
            style: HearthTheme.mono(size: 12, color: HearthTheme.textSecondary),
          ),
        ),
        ElevatedButton(
          onPressed: _checking ? null : _submit,
          style: ElevatedButton.styleFrom(
            backgroundColor: HearthTheme.askPrimary,
            foregroundColor: HearthTheme.textWhite,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          child: Text(_checking ? 'Checking…' : 'Withdraw'),
        ),
      ],
    );
  }

  Widget _dialogInput(TextEditingController controller, String label) {
    return Container(
      decoration: BoxDecoration(
        color: HearthTheme.bgInput,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: HearthTheme.border, width: 0.5),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: TextField(
        controller: controller,
        keyboardType: TextInputType.number,
        style: HearthTheme.mono(
          size: 14,
          weight: FontWeight.w600,
          color: HearthTheme.textWhite,
        ),
        decoration: InputDecoration(
          border: InputBorder.none,
          hintText: label,
          hintStyle: HearthTheme.mono(size: 13, color: HearthTheme.textDim),
        ),
      ),
    );
  }

  Widget _payoutEstimate(PoolInfo? pool) {
    final shares = tryParseHearthAmount(_sharesController.text);
    if (pool == null || shares == null || shares > pool.totalLpShares) {
      return const SizedBox.shrink();
    }
    final xfg = mulDiv(shares, pool.reserveXfg, pool.totalLpShares);
    final heat = mulDiv(shares, pool.reserveHeat, pool.totalLpShares);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        'These shares are worth ${formatHearthAmount(xfg)} XFG and '
        '${formatHearthAmount(heat)} HΞ∆T now. You receive your minimums or '
        '1% under that, whichever is more. A minimum at the full figure costs '
        'nothing extra, but any swap mined first cancels the removal.',
        style: HearthTheme.label(size: 10, color: HearthTheme.textSecondary),
      ),
    );
  }

  Future<void> _submit() async {
    final shares = tryParseHearthAmount(_sharesController.text);
    final minXfg = tryParseHearthAmount(_minXfgController.text);
    final minHeat = tryParseHearthAmount(_minHeatController.text);
    if (shares == null || minXfg == null || minHeat == null) {
      setState(() => _problem = _amountRule);
      return;
    }
    if (widget.sharesHeld case final held? when shares > held) {
      setState(
        () => _problem = 'You hold ${formatHearthAmount(held)} LP shares.',
      );
      return;
    }
    final cubit = context.read<HearthCubit>();
    final navigator = Navigator.of(context);
    setState(() {
      _problem = null;
      _checking = true;
    });
    final HearthEstimate estimate;
    try {
      estimate = await cubit.estimateRemoveLiquidity(shares);
    } catch (e) {
      if (mounted) setState(() => _problem = '$e');
      return;
    } finally {
      if (mounted) setState(() => _checking = false);
    }
    if (!mounted) return;
    final sent = await confirmHearthAction(
      context,
      title: 'Withdraw Liquidity',
      details: [
        ('LP shares burned', formatHearthAmount(shares)),
        (
          'Pool pays now, XFG (before fee)',
          formatHearthAmount(estimate.amount),
        ),
        ('At least XFG (before fee)', formatHearthAmount(minXfg)),
        ('At least HΞ∆T', formatHearthAmount(minHeat)),
        (
          'Checked by',
          estimate.checkedBy(ifItLies: 'you withdraw less than your share'),
        ),
        (
          'Privacy',
          'Anyone can see which deposit this comes from, unless other deposits '
              'have the same share count. Your address stays hidden.',
        ),
        ('Network fee', networkFeeText),
      ],
      send: () => cubit.removeLiquidity(
        shares: shares,
        minXfg: minXfg,
        minHeat: minHeat,
        acceptSingleNode: estimate.singleNode,
      ),
    );
    if (sent) navigator.pop();
  }
}

const _amountRule =
    'Every field needs an amount above zero with at most 7 decimal places.';

Widget _problemText(String text) => Padding(
  padding: const EdgeInsets.only(top: 8),
  child: Text(
    text,
    style: HearthTheme.label(size: 10, color: HearthTheme.askPrimary),
  ),
);
