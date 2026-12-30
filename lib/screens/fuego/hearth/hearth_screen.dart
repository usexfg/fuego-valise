import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../bloc/hearth/hearth_cubit.dart';
import '../../../bloc/wallet/wallet_cubit.dart';
import '../../../core/constants.dart';
import '../../../models/candlestick.dart';
import '../../../models/heat_amm.dart';
import '../../../models/hearth_orders.dart';
import '../../../services/price_history_service.dart';
import '../../../utils/hearth_amount.dart';
import '../../../utils/hearth_theme.dart';
import '../../../widgets/fuego_chart.dart';
import '../../../widgets/trading/trading_series.dart';
import 'hearth_action_dialog.dart';
import 'liquidity_dialogs.dart';
import '../../../utils/xfg_ticker.dart';

class HearthScreen extends StatefulWidget {
  const HearthScreen({super.key});

  @override
  State<HearthScreen> createState() => _HearthScreenState();
}

class _HearthScreenState extends State<HearthScreen>
    with TickerProviderStateMixin {
  late TabController _tabController;
  final _amountController = TextEditingController();
  final _priceController = TextEditingController();
  bool _sellXfg = true;

  late AnimationController _pulseController;
  late Animation<double> _pulseAnim;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 4, vsync: this);
    _pulseController = AnimationController(
      duration: const Duration(milliseconds: 1400),
      vsync: this,
    )..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 0.35, end: 1.0).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );
    context.read<HearthCubit>().loadPool();
    _amountController.addListener(_onAmountEdited);
    _priceController.addListener(context.read<HearthCubit>().dropQuote);
    PriceHistoryService().loadAll();
  }

  String _amountUsd = '';

  String _lastAmount = '';
  String? _problem;

  void _onAmountEdited() {
    if (_amountController.text == _lastAmount) return;
    _lastAmount = _amountController.text;
    context.read<HearthCubit>().dropQuote();
    _problem = null;
    _updateUsd();
  }

  void _updateUsd() {
    final atomic = tryParseHearthAmount(_amountController.text);
    final state = context.read<HearthCubit>().state;
    final unitUsd = _sellXfg ? _xfgUsd(state) : state.heatUsd;
    final amountUsd = atomic == null || unitUsd == null
        ? ''
        : _usd(atomic / atomicPerCoin * unitUsd);
    setState(() => _amountUsd = amountUsd);
  }

  void _chooseSide(bool sellXfg) {
    context.read<HearthCubit>().dropQuote();
    setState(() {
      _sellXfg = sellXfg;
      _problem = null;
    });
    _amountController.clear();
  }

  static double? _xfgUsd(HearthState state) {
    final heatPerXfg = state.pool?.heatPerXfg;
    final heatUsd = state.heatUsd;
    if (heatPerXfg == null || heatUsd == null) return null;
    return heatPerXfg * heatUsd;
  }

  static String _usd(double? value) =>
      value == null ? '—' : '\$${TradingSeries.price(value)}';

  @override
  void dispose() {
    _tabController.dispose();
    _pulseController.dispose();
    _amountController.removeListener(_onAmountEdited);
    _amountController.dispose();
    _priceController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final screenH = MediaQuery.of(context).size.height;
    return BlocBuilder<HearthCubit, HearthState>(
      builder: (context, state) {
        return Scaffold(
          backgroundColor: HearthTheme.bgPure,
          body: state.isLoading
              ? const Center(
                  child: CircularProgressIndicator(
                    color: HearthTheme.askPrimary,
                  ),
                )
              : Column(
                  children: [
                    _buildHeader(state),
                    Expanded(
                      child: SingleChildScrollView(
                        child: Column(
                          children: [
                            SizedBox(
                              height: screenH * 0.30,
                              child: _buildHistoryChart(),
                            ),
                            if (state.pool != null)
                              _buildPoolStats(state.pool!),
                            if (state.pool != null) _buildHeatPriceBar(state),
                            const SizedBox(height: 16),
                            _buildTabSection(state),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
        );
      },
    );
  }

  Widget _buildHistoryChart() {
    return ValueListenableBuilder<List<Candlestick>?>(
      valueListenable: PriceHistoryService().history,
      builder: (context, history, _) {
        if (history == null) {
          return const ColoredBox(
            color: HearthTheme.bgPure,
            child: Center(
              child: Text(
                'No chart data',
                style: TextStyle(color: HearthTheme.textMuted),
              ),
            ),
          );
        }
        return FuegoChart(
          candles: history.isNotEmpty
              ? history
              : PriceHistoryService().launchSeries(),
          pair: 'XFG/USD',
          lineColor: HearthTheme.chartLine,
          bgColor: HearthTheme.bgPure,
        );
      },
    );
  }

  Widget _buildHeader(HearthState state) {
    final heatPerXfg = state.pool?.heatPerXfg;
    final heatUsd = state.heatUsd;
    final xfgUsd = _xfgUsd(state);

    return Container(
      color: HearthTheme.bgDeep,
      padding: EdgeInsets.only(
        top: MediaQuery.of(context).padding.top,
        left: 12,
        right: 12,
        bottom: 10,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // XFG-denominated (left) — flexible to prevent overflow
          Flexible(
            flex: 2,
            child: AnimatedBuilder(
              animation: _pulseAnim,
              builder: (context, _) {
                return FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'XFG = ${_usd(xfgUsd)}',
                    style: HearthTheme.mono(
                      size: 13,
                      weight: FontWeight.w700,
                      color: HearthTheme.xfgEmber.withValues(
                        alpha: 0.4 + _pulseAnim.value * 0.6,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(width: 6),
          // Center: XFG priced in ΗΞΔŦ — expanded but ellipsized
          Expanded(
            flex: 3,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                heatPerXfg == null
                    ? 'Launch rate ${heatPerXfgAtLaunch.toStringAsFixed(4)} HΞ∆T'
                    : '1 XFG ≈ ${heatPerXfg.toStringAsFixed(4)} HΞ∆T',
                style: HearthTheme.mono(
                  size: 13,
                  weight: FontWeight.w700,
                  color: HearthTheme.askPrimary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: _metricChip(
              _formatVol(state.pool?.epochSwapFees ?? 0),
              HearthTheme.textSecondary,
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            flex: 2,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                'HΞ∆T ≋ ${_usd(heatUsd)}',
                style: HearthTheme.mono(
                  size: 13,
                  weight: FontWeight.w700,
                  color: HearthTheme.heatFlame,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _metricChip(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: color.withOpacity(0.08),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: HearthTheme.mono(
          size: 11,
          weight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }

  String _formatVol(int atomic) {
    final v = atomic / atomicPerCoin;
    if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}K HΞ∆T';
    return '${v.toStringAsFixed(0)} HΞ∆T';
  }

  Widget _buildPoolStats(PoolInfo pool) {
    return Container(
      color: HearthTheme.bgDeep,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          _poolStat('XFG Res', pool.xfgBalance),
          _poolDivider(),
          _poolStat('HΞ∆T Res', pool.heatBalance),
          _poolDivider(),
          _poolStat('LP Shares', wholeCoins(pool.totalLpShares)),
          _poolDivider(),
          BlocSelector<WalletCubit, WalletState, int?>(
            selector: (wallet) =>
                wallet.heatBalanceAvailable ? wallet.lpShares : null,
            builder: (_, held) => _poolStat(
              'Your LP',
              held == null ? '?' : formatHearthAmount(held),
            ),
          ),
        ],
      ),
    );
  }

  Widget _poolStat(String label, String value) {
    return Expanded(
      child: Column(
        children: [
          Text(
            value,
            style: HearthTheme.mono(
              size: 11,
              weight: FontWeight.w600,
              color: HearthTheme.textPrimary,
            ),
          ),
          const SizedBox(height: 2),
          Text(label, style: HearthTheme.label(size: 9)),
        ],
      ),
    );
  }

  Widget _buildHeatPriceBar(HearthState state) {
    final heatPerXfg = state.pool?.heatPerXfg;
    final xfgPerHeat = heatPerXfg == null
        ? '—'
        : (1 / heatPerXfg).toStringAsFixed(2);

    return Container(
      color: HearthTheme.bgDeep,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Current Mint Rate',
                  style: HearthTheme.label(
                    size: 10,
                    color: HearthTheme.textMuted,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$xfgPerHeat XFG / 1 HΞ∆T',
                  style: HearthTheme.mono(
                    size: 15,
                    weight: FontWeight.w700,
                    color: HearthTheme.textWhite,
                  ),
                ),
              ],
            ),
          ),
          Container(
            width: 1,
            height: 36,
            color: HearthTheme.divider,
            margin: const EdgeInsets.symmetric(horizontal: 12),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  '1 XFG Value',
                  style: HearthTheme.label(
                    size: 10,
                    color: HearthTheme.textMuted,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${_usd(_xfgUsd(state))} ≋',
                  style: HearthTheme.mono(
                    size: 15,
                    weight: FontWeight.w700,
                    color: HearthTheme.askPrimary,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _poolDivider() {
    return Container(
      width: 1,
      height: 28,
      color: HearthTheme.divider,
      margin: const EdgeInsets.symmetric(horizontal: 4),
    );
  }

  Widget _buildTabSection(HearthState state) {
    return Container(
      color: HearthTheme.bgDeep,
      child: Column(
        children: [
          Container(
            decoration: const BoxDecoration(
              border: Border(
                bottom: BorderSide(color: HearthTheme.divider, width: 0.5),
              ),
            ),
            child: TabBar(
              controller: _tabController,
              labelColor: HearthTheme.askPrimary,
              unselectedLabelColor: HearthTheme.textMuted,
              indicatorColor: HearthTheme.askPrimary,
              indicatorSize: TabBarIndicatorSize.label,
              labelStyle: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
              unselectedLabelStyle: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
              dividerColor: Colors.transparent,
              tabs: const [
                Tab(text: 'Order Book'),
                Tab(text: 'Trade'),
                Tab(text: 'Liquidity'),
                Tab(text: 'My Orders'),
              ],
            ),
          ),
          SizedBox(
            height: 420,
            child: TabBarView(
              controller: _tabController,
              children: [
                _buildOrderBookTab(state),
                _buildTradeTab(state),
                _buildLiquidityTab(state),
                _buildMyOrdersTab(state),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ───────────────────── ORDER BOOK ─────────────────────

  Widget _buildOrderBookTab(HearthState state) {
    if (state.orderBookState == null) {
      return const Center(
        child: Text(
          'No order book data',
          style: TextStyle(color: HearthTheme.textMuted, fontSize: 13),
        ),
      );
    }
    final book = state.orderBookState!;
    final maxTotal = book.asks.isNotEmpty
        ? book.asks
              .map((e) => double.tryParse(e.amount) ?? 0)
              .reduce((a, b) => a > b ? a : b)
        : 1.0;
    final maxBidTotal = book.bids.isNotEmpty
        ? book.bids
              .map((e) => double.tryParse(e.amount) ?? 0)
              .reduce((a, b) => a > b ? a : b)
        : 1.0;
    final globalMax = maxTotal > maxBidTotal ? maxTotal : maxBidTotal;

    return Column(
      children: [
        _orderBookHeader(),
        Expanded(
          flex: 4,
          child: ListView.builder(
            itemCount: book.asks.length,
            reverse: true,
            itemBuilder: (context, i) =>
                _depthRow(book.asks[i], false, globalMax),
          ),
        ),
        _spreadBar(book, state),
        Expanded(
          flex: 4,
          child: ListView.builder(
            itemCount: book.bids.length,
            itemBuilder: (context, i) =>
                _depthRow(book.bids[i], true, globalMax),
          ),
        ),
      ],
    );
  }

  Widget _orderBookHeader() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'Price (HΞ∆T)',
              style: HearthTheme.label(size: 10, color: HearthTheme.textMuted),
            ),
          ),
          Expanded(
            child: Text(
              'Amount (XFG)',
              style: HearthTheme.label(size: 10, color: HearthTheme.textMuted),
              textAlign: TextAlign.right,
            ),
          ),
          Expanded(
            child: Text(
              'Orders',
              style: HearthTheme.label(size: 10, color: HearthTheme.textMuted),
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }

  Widget _depthRow(OrderBookLevel level, bool isBid, double globalMax) {
    final amount = double.tryParse(level.amount) ?? 0.0;
    final pct = globalMax > 0 ? (amount / globalMax).clamp(0.0, 1.0) : 0.0;
    final color = isBid ? HearthTheme.bidPrimary : HearthTheme.askPrimary;
    final depthColor = isBid ? HearthTheme.bidDepth : HearthTheme.askDepth;
    return Stack(
      children: [
        Positioned.fill(
          child: Align(
            alignment: Alignment.centerRight,
            child: FractionallySizedBox(
              widthFactor: pct,
              child: Container(color: depthColor),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3.5),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  formatHearthAmount(int.parse(level.price)),
                  style: HearthTheme.mono(
                    size: 12,
                    weight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
              Expanded(
                child: Text(
                  formatHearthAmount(int.parse(level.amount)),
                  style: HearthTheme.mono(
                    size: 11,
                    color: HearthTheme.textSecondary,
                  ),
                  textAlign: TextAlign.right,
                ),
              ),
              Expanded(
                child: Text(
                  '${level.orderCount}',
                  style: HearthTheme.mono(
                    size: 11,
                    color: HearthTheme.textMuted,
                  ),
                  textAlign: TextAlign.right,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _spreadBar(OrderBookState book, HearthState state) {
    final spot = state.pool?.spotPrice ?? 0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: const BoxDecoration(
        color: HearthTheme.bgCard,
        border: Border(
          top: BorderSide(color: HearthTheme.divider, width: 0.5),
          bottom: BorderSide(color: HearthTheme.divider, width: 0.5),
        ),
      ),
      child: Text(
        spot > 0 ? 'Pool ${formatHearthAmount(spot)}' : 'Pool price unknown',
        textAlign: TextAlign.center,
        style: HearthTheme.mono(
          size: 14,
          weight: FontWeight.w700,
          color: HearthTheme.textWhite,
        ),
      ),
    );
  }

  // ───────────────────── MY ORDERS ──────────────────────

  Widget _buildMyOrdersTab(HearthState state) {
    final orders = state.myOrders;
    final unmined = state.unmined ?? const <UnminedTransaction>[];
    if (unmined.isEmpty && (orders == null || orders.isEmpty)) {
      return Center(
        child: Text(
          orders == null ? 'Orders not loaded' : 'No orders',
          style: const TextStyle(color: HearthTheme.textMuted, fontSize: 13),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        if (unmined.isNotEmpty) ...[
          Text('Waiting for a block', style: HearthTheme.label(size: 11)),
          const SizedBox(height: 6),
          for (final transaction in unmined) _unminedCard(transaction),
        ],
        for (final order in orders ?? const <MyLimitOrder>[])
          _orderCard(order, state),
      ],
    );
  }

  Widget _unminedCard(UnminedTransaction transaction) {
    final hours = (transaction.releasableInSecs / Duration.secondsPerHour)
        .ceil();
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: HearthTheme.bgCard,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            transaction.txHash,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: HearthTheme.mono(size: 12, color: HearthTheme.textWhite),
          ),
          Text(
            transaction.releasable
                ? 'No block took it in 12 hours. Its funds are still locked.'
                : 'Its funds are locked. Release opens in about $hours h.',
            style: HearthTheme.label(size: 10),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: transaction.releasable
                  ? () => _confirmRelease(transaction)
                  : null,
              child: const Text('Release'),
            ),
          ),
        ],
      ),
    );
  }

  void _confirmRelease(UnminedTransaction transaction) {
    final cubit = context.read<HearthCubit>();
    confirmHearthAction(
      context,
      title: 'Release Transaction',
      details: [
        ('Transaction', transaction.txHash),
        ('Effect', 'Its funds become spendable again.'),
        (
          'Risk',
          'This does not cancel it. A node that kept it can still get it mined '
              'if you have not spent those funds. If you repeat the action '
              'with other funds, both can happen.',
        ),
      ],
      send: () => cubit.releaseTransaction(transaction.txHash),
    );
  }

  Widget _orderCard(MyLimitOrder order, HearthState state) {
    final side = order.isSell ? 'Sell XFG' : 'Buy XFG';
    final status = order.resting ? 'filling' : 'not filling';
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: HearthTheme.bgCard,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$side at ${formatHearthAmount(order.targetPrice)} ($status)',
            style: HearthTheme.mono(size: 12, color: HearthTheme.textWhite),
          ),
          Text(
            'Withdrawable: ${_payout(order)}. Expires at block '
            '${order.expiration}.',
            style: HearthTheme.label(size: 10),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: state.tradingOpen && order.canWithdraw
                    ? () => _confirmWithdraw(order)
                    : null,
                child: const Text('Withdraw'),
              ),
              TextButton(
                onPressed: state.tradingOpen && order.resting
                    ? () => _confirmCancel(order)
                    : null,
                child: const Text('Cancel'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _payout(MyLimitOrder order) =>
      '${formatHearthAmount(wholeNotes(order.payoutXfg, smallestXfgNote))} XFG '
      'and ${formatHearthAmount(wholeNotes(order.payoutHeat, smallestHeatNote))} '
      'HΞ∆T';

  static (String, String) get _feeDetail => ('Network fee', networkFeeText);

  void _confirmWithdraw(MyLimitOrder order) {
    final cubit = context.read<HearthCubit>();
    confirmHearthAction(
      context,
      title: 'Withdraw Order',
      details: [('You receive', _payout(order)), _feeDetail],
      send: () => cubit.withdrawLimitOrder(order.orderId),
    );
  }

  void _confirmCancel(MyLimitOrder order) {
    final cubit = context.read<HearthCubit>();
    confirmHearthAction(
      context,
      title: 'Cancel Order',
      details: [
        ('Effect', 'The order stops filling. Withdraw returns its funds.'),
        _feeDetail,
      ],
      send: () => cubit.cancelLimitOrder(order.orderId),
    );
  }

  // ───────────────────── TRADE FORM ─────────────────────

  Widget _buildTradeTab(HearthState state) {
    final isLimit = state.orderType == OrderType.limit;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!state.tradingOpen) _closedNotice(state),
          _buySellToggle(state),
          const SizedBox(height: 12),
          _orderTypeRow(state),
          const SizedBox(height: 12),
          _amountInput(state),
          if (isLimit) ...[const SizedBox(height: 10), _limitPriceInput(state)],
          const SizedBox(height: 12),
          _submitButton(state, isLimit),
          if (_problem != null || state.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _problem ?? state.error!,
                style: HearthTheme.label(
                  size: 10,
                  color: HearthTheme.askPrimary,
                ),
              ),
            ),
          if (!isLimit && state.quote != null) ...[
            const SizedBox(height: 10),
            _quoteDisplay(state.quote!, state),
            const SizedBox(height: 8),
            _confirmSwapButton(state.quote!),
          ],
        ],
      ),
    );
  }

  Widget _buySellToggle(HearthState state) {
    return Container(
      decoration: BoxDecoration(
        color: HearthTheme.bgInput,
        borderRadius: BorderRadius.circular(6),
      ),
      padding: const EdgeInsets.all(3),
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              onTap: () => _chooseSide(true),
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 10),
                decoration: BoxDecoration(
                  color: _sellXfg ? HearthTheme.askPrimary : Colors.transparent,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  'Sell XFG',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: _sellXfg
                        ? HearthTheme.textWhite
                        : HearthTheme.textMuted,
                  ),
                ),
              ),
            ),
          ),
          if (state.orderType == OrderType.market)
            Expanded(
              child: GestureDetector(
                onTap: () => _chooseSide(false),
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                    color: !_sellXfg
                        ? HearthTheme.bidPrimary
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    'Buy XFG',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: !_sellXfg
                          ? HearthTheme.textWhite
                          : HearthTheme.textMuted,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _orderTypeRow(HearthState state) {
    return Row(
      children: [
        _typeChip('Market', state.orderType == OrderType.market, () {
          context.read<HearthCubit>().setOrderType(OrderType.market);
          _priceController.clear();
        }),
        const SizedBox(width: 8),
        _typeChip('Limit', state.orderType == OrderType.limit, () {
          _chooseSide(true);
          context.read<HearthCubit>().setOrderType(OrderType.limit);
        }),
      ],
    );
  }

  Widget _typeChip(String label, bool active, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: active ? HearthTheme.bgElevated : Colors.transparent,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: active ? HearthTheme.textMuted : HearthTheme.border,
            width: 0.5,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: active ? HearthTheme.textWhite : HearthTheme.textMuted,
          ),
        ),
      ),
    );
  }

  Widget _amountInput(HearthState state) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _sellXfg ? 'Sell Amount (XFG)' : 'Sell Amount (HΞ∆T)',
          style: HearthTheme.label(size: 10),
        ),
        const SizedBox(height: 6),
        Container(
          decoration: BoxDecoration(
            color: HearthTheme.bgInput,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: HearthTheme.border, width: 0.5),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _amountController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  style: HearthTheme.mono(
                    size: 15,
                    weight: FontWeight.w600,
                    color: HearthTheme.textWhite,
                  ),
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    hintText: '0.00',
                    hintStyle: HearthTheme.mono(
                      size: 15,
                      color: HearthTheme.textDim,
                    ),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              ),
              if (_amountUsd.isNotEmpty)
                Text(
                  _amountUsd,
                  style: HearthTheme.mono(
                    size: 11,
                    color: HearthTheme.textSecondary,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        _percentShortcuts(),
      ],
    );
  }

  void _fillShareOfBalance(int percent) {
    final wallet = context.read<WalletCubit>().state;
    final balance = _sellXfg
        ? max(0, wallet.unlockedBalance - networkFeeReserve)
        : wallet.unlockedHeatBalance;
    final amount = wholeNotes(
      mulDiv(balance, percent, 100),
      _sellXfg ? smallestXfgNote : smallestHeatNote,
    );
    if (amount == 0) {
      setState(() => _problem = _nothingToSell(wallet));
      return;
    }
    _amountController.text = formatHearthAmount(amount);
  }

  String _nothingToSell(WalletState wallet) {
    if (_sellXfg) {
      return 'No XFG to sell once ${formatHearthAmount(networkFeeReserve)} XFG '
          'is kept back for the fee.';
    }
    return wallet.heatBalanceAvailable
        ? 'No HΞ∆T to sell in this wallet.'
        : 'Your HΞ∆T balance has not been read yet.';
  }

  Widget _percentShortcuts() {
    return Row(
      children: [25, 50, 75, 100].map((pct) {
        return Expanded(
          child: GestureDetector(
            onTap: () => _fillShareOfBalance(pct),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 2),
              padding: const EdgeInsets.symmetric(vertical: 4),
              decoration: BoxDecoration(
                color: HearthTheme.bgSurface,
                borderRadius: BorderRadius.circular(3),
              ),
              child: Text(
                '$pct%',
                textAlign: TextAlign.center,
                style: HearthTheme.label(
                  size: 10,
                  color: HearthTheme.textSecondary,
                ),
              ),
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _limitPriceInput(HearthState state) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Limit Price (HΞ∆T per XFG)', style: HearthTheme.label(size: 10)),
        const SizedBox(height: 6),
        Container(
          decoration: BoxDecoration(
            color: HearthTheme.bgInput,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: HearthTheme.border, width: 0.5),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: TextField(
            controller: _priceController,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: HearthTheme.mono(
              size: 15,
              weight: FontWeight.w600,
              color: HearthTheme.textWhite,
            ),
            decoration: InputDecoration(
              border: InputBorder.none,
              hintText: state.pool?.heatPerXfg?.toStringAsFixed(4) ?? '0.00',
              hintStyle: HearthTheme.mono(size: 15, color: HearthTheme.textDim),
              contentPadding: EdgeInsets.zero,
            ),
          ),
        ),
      ],
    );
  }

  Widget _closedNotice(HearthState state) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Text(
        state.height == null
            ? 'Block height unknown. Trading is disabled.'
            : 'Hearth trading opens at block ${state.activationHeight}.',
        style: HearthTheme.label(size: 11, color: HearthTheme.askPrimary),
      ),
    );
  }

  Widget _submitButton(HearthState state, bool isLimit) {
    final color = _sellXfg ? HearthTheme.askPrimary : HearthTheme.bidPrimary;
    final enabled = state.tradingOpen && !state.isQuoting;
    return SizedBox(
      height: 44,
      child: ElevatedButton(
        onPressed: enabled
            ? () => isLimit ? _confirmSellOrder() : _requestQuote()
            : null,
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          foregroundColor: HearthTheme.textWhite,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
          elevation: 0,
        ),
        child: Text(
          isLimit
              ? 'Place Sell Order'
              : (_sellXfg ? 'Quote XFG → HΞ∆T' : 'Quote HΞ∆T → XFG'),
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
        ),
      ),
    );
  }

  static const _amountRule =
      'Enter an amount above zero with at most 7 decimal places.';

  void _requestQuote() {
    final amount = tryParseHearthAmount(_amountController.text);
    final problem = amount == null
        ? _amountRule
        : !_sellXfg && amount % smallestHeatNote != 0
        ? heatStepRule
        : null;
    setState(() => _problem = problem);
    if (amount == null || problem != null) return;
    context.read<HearthCubit>().getQuote(sellXfg: _sellXfg, amount: amount);
  }

  void _confirmSellOrder() {
    final amount = tryParseHearthAmount(_amountController.text);
    final priceText = _priceController.text;
    final price = tryParseHearthAmount(priceText);
    final problem = amount == null || price == null
        ? _amountRule
        : amount < atomicPerCoin
        ? 'A sell order needs at least 1 XFG.'
        : price % orderPriceTick != 0
        ? 'The price moves in steps of 0.00001.'
        : null;
    setState(() => _problem = problem);
    if (problem != null) return;
    final cubit = context.read<HearthCubit>();
    confirmHearthAction(
      context,
      title: 'Place Sell Order',
      details: [
        ('XFG escrowed', formatHearthAmount(amount!)),
        ('Price (HΞ∆T per XFG)', formatHearthAmount(price!)),
        ('Stops filling after', 'about 1260 blocks'),
        _feeDetail,
      ],
      send: () => cubit.placeSellOrder(amount: amount, price: priceText),
    );
  }

  static String _inputUnit(HearthQuote quote) => quote.sellXfg ? 'XFG' : 'HΞ∆T';
  static String _outputUnit(HearthQuote quote) =>
      quote.sellXfg ? 'HΞ∆T' : 'XFG (before fee)';

  List<(String, String)> _swapDetails(HearthQuote quote) => [
    ('You sell', '${formatHearthAmount(quote.input)} ${_inputUnit(quote)}'),
    (
      'Pool quote now',
      '${formatHearthAmount(quote.output)} '
          '${_outputUnit(quote)}',
    ),
    (
      'You receive at least',
      '${formatHearthAmount(quote.minOutput)} '
          '${_outputUnit(quote)}',
    ),
    ('1% slippage allowance', 'Stays with the pool. Expect the minimum.'),
    (
      'Checked by',
      quote.checked.checkedBy(
        ifItLies: 'you get a worse price than the pool offers',
      ),
    ),
    _feeDetail,
  ];

  Widget _confirmSwapButton(HearthQuote quote) {
    return SizedBox(
      height: 42,
      child: ElevatedButton(
        onPressed: () {
          final cubit = context.read<HearthCubit>();
          confirmHearthAction(
            context,
            title: 'Confirm Swap',
            details: _swapDetails(quote),
            send: () => cubit.executeSwap(quote),
          );
        },
        style: ElevatedButton.styleFrom(
          backgroundColor: HearthTheme.bidPrimary,
          foregroundColor: HearthTheme.textWhite,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
          elevation: 0,
        ),
        child: const Text(
          'Confirm Swap',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
        ),
      ),
    );
  }

  Widget _quoteDisplay(HearthQuote quote, HearthState state) {
    final heatAtomic = quote.sellXfg ? quote.output : quote.input;
    final heatUsd = state.heatUsd;
    final usd = heatUsd == null ? null : heatAtomic / atomicPerCoin * heatUsd;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: HearthTheme.bgCard,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (label, value) in _swapDetails(quote))
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(label, style: HearthTheme.label(size: 10)),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    value,
                    textAlign: TextAlign.right,
                    style: HearthTheme.mono(
                      size: 12,
                      color: HearthTheme.textWhite,
                    ),
                  ),
                ),
              ],
            ),
          Text(
            '≈ ${_usd(usd)}  ·  price impact ${quote.priceImpactBps / 100}%',
            style: HearthTheme.mono(size: 10, color: HearthTheme.textMuted),
          ),
        ],
      ),
    );
  }

  // ───────────────────── LIQUIDITY ─────────────────────

  Widget _buildLiquidityTab(HearthState state) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: HearthTheme.bgCard,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      'PROVIDE LIQUIDITY',
                      style: HearthTheme.label(
                        size: 10,
                        color: HearthTheme.askPrimary,
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: HearthTheme.bidPrimary.withOpacity(0.15),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        'AUTO-COMPOUND',
                        style: HearthTheme.label(
                          size: 8,
                          color: HearthTheme.bidPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Fees auto-compound into pool reserves. Your LP shares appreciate as the pool earns.',
                  style: HearthTheme.mono(
                    size: 11,
                    color: HearthTheme.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          if (!state.tradingOpen) _closedNotice(state),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 44,
                  child: OutlinedButton(
                    onPressed: state.tradingOpen
                        ? () => _showAddLiquidity(context)
                        : null,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: HearthTheme.bidPrimary,
                      side: const BorderSide(
                        color: HearthTheme.bidPrimary,
                        width: 1,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                    child: const Text(
                      'Add Liquidity',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 44,
                  child: OutlinedButton(
                    onPressed: state.tradingOpen
                        ? () => _showRemoveLiquidity(context)
                        : null,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: HearthTheme.askPrimary,
                      side: const BorderSide(
                        color: HearthTheme.askPrimary,
                        width: 1,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                    child: const Text(
                      'Withdraw Earnings',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }

  void _showAddLiquidity(BuildContext context) {
    showDialog(
      context: context,
      builder: (_) => BlocProvider.value(
        value: context.read<HearthCubit>(),
        child: const AddLiquidityDialog(),
      ),
    );
  }

  void _showRemoveLiquidity(BuildContext context) {
    final wallet = context.read<WalletCubit>().state;
    showDialog(
      context: context,
      builder: (_) => BlocProvider.value(
        value: context.read<HearthCubit>(),
        child: RemoveLiquidityDialog(
          sharesHeld: wallet.heatBalanceAvailable ? wallet.lpShares : null,
        ),
      ),
    );
  }
}
