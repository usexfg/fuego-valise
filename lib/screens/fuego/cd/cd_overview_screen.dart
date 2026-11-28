import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../bloc/cd/cd_cubit.dart';
import '../../../utils/theme.dart';
import 'cd_v12_cover.dart';

class _PoolSummary extends StatelessWidget {
  final CdState state;

  const _PoolSummary(this.state);

  static double _cdAmount(String amount) =>
      double.tryParse(amount.replaceAll(',', '').trim()) ?? 0;

  double get _poolTotal => state.myCds
      .where((cd) => !cd.forSale)
      .fold<double>(0, (sum, cd) => sum + _cdAmount(cd.amount));

  @override
  Widget build(BuildContext context) {
    final apy = state.apy;
    final currentApy = apy?.currentApy ?? 0;
    final averageApy = apy?.averageApy ?? currentApy;
    final cdWord = state.myCds.length == 1 ? 'CD' : 'CDs';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.surfaceColor,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'POOL',
            style: TextStyle(
              color: AppTheme.textSecondary,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.4,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '${_poolTotal.toStringAsFixed(0)} HEAT',
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 28,
              fontWeight: FontWeight.w700,
              fontFamily: AppTheme.numberFontFamily,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '${state.myCds.length} open $cdWord',
            style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: 8),
          Text(
            currentApy > 0
                ? '${currentApy.toStringAsFixed(1)}% APY'
                : '${averageApy.toStringAsFixed(1)}% avg APY',
            style: TextStyle(
              color: AppTheme.successColor,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              fontFamily: AppTheme.numberFontFamily,
            ),
          ),
        ],
      ),
    );
  }
}

class CdOverviewScreen extends StatelessWidget {
  const CdOverviewScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<CdCubit, CdState>(
      builder: (context, state) {
        return Scaffold(
          backgroundColor: AppTheme.backgroundColor,
          appBar: AppBar(
            title: const Text('Certificates of Deposit'),
            backgroundColor: AppTheme.surfaceColor,
            actions: [
              if (state.apy != null)
                Center(
                  child: Container(
                    margin: const EdgeInsets.only(right: 12),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.successColor.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '${state.apy!.currentApy.toStringAsFixed(1)}% APY',
                      style: TextStyle(
                        color: AppTheme.successColor,
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                        fontFamily: AppTheme.numberFontFamily,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _PoolSummary(state),
              const SizedBox(height: 8),
              const CdV12Cover(),
            ],
          ),
        );
      },
    );
  }
}
