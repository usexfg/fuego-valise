import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../bloc/hearth/hearth_cubit.dart';
import '../../../utils/trading_tokens.dart';
import '../../../widgets/trading/trading_primitives.dart';

class AddLiquidityDialog extends StatefulWidget {
  const AddLiquidityDialog({super.key});

  @override
  State<AddLiquidityDialog> createState() => _AddLiquidityDialogState();
}

class _AddLiquidityDialogState extends State<AddLiquidityDialog> {
  final _xfgController = TextEditingController();
  final _heatController = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _xfgController.dispose();
    _heatController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: TradingTokens.surfaceRaised,
      shape: TradingTokens.sharpShape,
      titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      title: Text(
        'ADD LIQUIDITY',
        style: TradingTokens.mono(
          size: TradingTokens.sizePrimary,
          weight: FontWeight.w700,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_error != null) ...[
              TradingErrorBanner(
                message: _error!,
                onDismiss: () => setState(() => _error = null),
              ),
              const SizedBox(height: TradingTokens.spaceSm),
            ],
            Text('XFG AMOUNT', style: TradingTokens.label()),
            const SizedBox(height: TradingTokens.spaceXs),
            TextField(
              controller: _xfgController,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              style: TradingTokens.mono(size: TradingTokens.sizePrimary),
              decoration: TradingTokens.inputDecoration(hintText: '0.0000'),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Text('HΞ∆T AMOUNT', style: TradingTokens.label()),
            const SizedBox(height: TradingTokens.spaceXs),
            TextField(
              controller: _heatController,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              style: TradingTokens.mono(size: TradingTokens.sizePrimary),
              decoration: TradingTokens.inputDecoration(hintText: '0.0000'),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Text(
              'Provide equal-value amounts of XFG and HΞ∆T.',
              style: TradingTokens.prose(size: TradingTokens.sizeTertiary),
            ),
          ],
        ),
      ),
      actions: [
        OutlinedButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          style: TradingTokens.outlineButton(),
          child: const Text('CANCEL (ESC)'),
        ),
        ElevatedButton(
          onPressed: _submitting ? null : _submit,
          style: TradingTokens.solidButton(background: TradingTokens.positive),
          child: Text(_submitting ? 'SUBMITTING...' : 'ADD LIQUIDITY'),
        ),
      ],
    );
  }

  Future<void> _submit() async {
    final xfg = _xfgController.text.trim();
    final heat = _heatController.text.trim();
    final xfgVal = double.tryParse(xfg);
    final heatVal = double.tryParse(heat);
    if (xfgVal == null || xfgVal <= 0 || heatVal == null || heatVal <= 0) {
      setState(() => _error = 'Enter positive XFG and HΞ∆T amounts');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await context.read<HearthCubit>().addLiquidity(
        xfgAmount: xfg,
        heatAmount: heat,
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }
}

class RemoveLiquidityDialog extends StatefulWidget {
  const RemoveLiquidityDialog({super.key});

  @override
  State<RemoveLiquidityDialog> createState() => _RemoveLiquidityDialogState();
}

class _RemoveLiquidityDialogState extends State<RemoveLiquidityDialog> {
  final _sharesController = TextEditingController();
  final _minXfgController = TextEditingController();
  final _minHeatController = TextEditingController();
  bool _submitting = false;
  String? _error;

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
      backgroundColor: TradingTokens.surfaceRaised,
      shape: TradingTokens.sharpShape,
      titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      title: Text(
        'WITHDRAW LIQUIDITY',
        style: TradingTokens.mono(
          size: TradingTokens.sizePrimary,
          weight: FontWeight.w700,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_error != null) ...[
              TradingErrorBanner(
                message: _error!,
                onDismiss: () => setState(() => _error = null),
              ),
              const SizedBox(height: TradingTokens.spaceSm),
            ],
            Text(
              'Enter LP shares to burn. Your proportional pool reserves return.',
              style: TradingTokens.prose(size: TradingTokens.sizeTertiary),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Text('LP SHARES TO BURN', style: TradingTokens.label()),
            const SizedBox(height: TradingTokens.spaceXs),
            TextField(
              controller: _sharesController,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              style: TradingTokens.mono(size: TradingTokens.sizePrimary),
              decoration: TradingTokens.inputDecoration(hintText: '0.0000'),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Text('MIN XFG (SLIPPAGE)', style: TradingTokens.label()),
            const SizedBox(height: TradingTokens.spaceXs),
            TextField(
              controller: _minXfgController,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              style: TradingTokens.mono(size: TradingTokens.sizePrimary),
              decoration: TradingTokens.inputDecoration(hintText: '0.0000'),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Text('MIN HΞ∆T (SLIPPAGE)', style: TradingTokens.label()),
            const SizedBox(height: TradingTokens.spaceXs),
            TextField(
              controller: _minHeatController,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              style: TradingTokens.mono(size: TradingTokens.sizePrimary),
              decoration: TradingTokens.inputDecoration(hintText: '0.0000'),
            ),
          ],
        ),
      ),
      actions: [
        OutlinedButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          style: TradingTokens.outlineButton(),
          child: const Text('CANCEL (ESC)'),
        ),
        ElevatedButton(
          onPressed: _submitting ? null : _submit,
          style: TradingTokens.solidButton(background: TradingTokens.negative),
          child: Text(_submitting ? 'WITHDRAWING...' : 'WITHDRAW'),
        ),
      ],
    );
  }

  Future<void> _submit() async {
    final shares = _sharesController.text.trim();
    final sharesVal = double.tryParse(shares);
    if (sharesVal == null || sharesVal <= 0) {
      setState(() => _error = 'Enter a positive LP share amount');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await context.read<HearthCubit>().removeLiquidity(
        shares: shares,
        minXfg: _minXfgController.text.trim(),
        minHeat: _minHeatController.text.trim(),
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }
}
