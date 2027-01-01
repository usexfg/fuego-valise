import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../bloc/hearth/hearth_cubit.dart';
import '../../../bloc/wallet/wallet_cubit.dart';
import '../../../models/candlestick.dart';
import '../../../models/heat_amm.dart';
import '../../../services/price_history_service.dart';
import '../../../utils/trading_tokens.dart';
import '../../../widgets/fuego_chart.dart';
import '../../../widgets/trading/trading_primitives.dart';
import 'liquidity_dialogs.dart';

class HearthScreen extends StatefulWidget {
  const HearthScreen({super.key});

  @override
  State<HearthScreen> createState() => _HearthScreenState();
}

class _HearthScreenState extends State<HearthScreen>
    with SingleTickerProviderStateMixin {
  static const double _heatPegUsd = 1.58;
  static const double _fatFingerPctThreshold = 0.20;

  late TabController _tabController;
  final _amountController = TextEditingController();
  final _priceController = TextEditingController();
  final _amountFocus = FocusNode();
  final _priceFocus = FocusNode();

  bool _sellXfg = true;
  List<Candlestick>? _candles;
  bool _candlesLoading = true;
  String _amountUsd = '';
  String? _validationError;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    context.read<HearthCubit>().loadPool();
    _amountController.addListener(_updateUsd);
    _loadPriceData();
  }

  Future<void> _loadPriceData() async {
    final candles = await PriceHistoryService().loadAll();
    if (!mounted) return;
    setState(() {
      _candles = candles;
      _candlesLoading = false;
    });
  }

  void _updateUsd() {
    final val = double.tryParse(_amountController.text.trim());
    if (val == null || val <= 0) {
      if (_amountUsd.isNotEmpty) setState(() => _amountUsd = '');
      return;
    }
    if (_sellXfg) {
      final spot =
          double.tryParse(context.read<HearthCubit>().state.pool?.price ?? '') ??
          0;
      if (spot <= 0) {
        if (_amountUsd.isNotEmpty) setState(() => _amountUsd = '');
        return;
      }
      setState(
        () => _amountUsd = '≈\$${(val * spot * _heatPegUsd).toStringAsFixed(2)}',
      );
    } else {
      setState(() => _amountUsd = '≈\$${(val * _heatPegUsd).toStringAsFixed(2)}');
    }
  }

  void _setSide(bool sellXfg) {
    if (_sellXfg == sellXfg) return;
    setState(() {
      _sellXfg = sellXfg;
      _validationError = null;
      _amountController.clear();
      _amountUsd = '';
    });
  }

  void _applyBalancePercent(int pct) {
    WalletState? walletState;
    try {
      walletState = context.read<WalletCubit>().state;
    } catch (_) {
      walletState = null;
    }
    final atomic = _sellXfg
        ? (walletState?.unlockedBalance ?? 0)
        : (walletState?.unlockedHeatBalance ?? 0);
    if (atomic <= 0) {
      setState(
        () => _validationError =
            'No unlocked ${_sellXfg ? 'XFG' : 'HΞ∆T'} balance available',
      );
      return;
    }
    final amount = (atomic / 1e7) * (pct / 100.0);
    setState(() => _validationError = null);
    _amountController.text = amount.toStringAsFixed(4);
  }

  void _prefillFromBook(OrderBookLevel level, bool isBid) {
    context.read<HearthCubit>().setOrderType(OrderType.limit);
    _priceController.text = level.price;
    setState(() {
      _sellXfg = isBid;
      _validationError = null;
    });
    if (_tabController.index == 0) {
      _tabController.index = 1;
    }
    _amountFocus.requestFocus();
  }

  (double abs, double pct)? _candleChange() {
    final c = _candles;
    if (c == null || c.length < 2) return null;
    final prev = c[c.length - 2].close;
    final last = c.last.close;
    if (prev <= 0) return null;
    return (last - prev, ((last - prev) / prev) * 100.0);
  }

  Future<void> _submitOrder(HearthState state, bool isLimit) async {
    if (!state.isConnected || state.pool == null) {
      setState(() => _validationError = 'Feed disconnected — order entry disabled');
      return;
    }
    final amountStr = _amountController.text.trim();
    final amount = double.tryParse(amountStr);
    if (amount == null || amount <= 0) {
      setState(() => _validationError = 'Enter an amount greater than 0');
      return;
    }

    if (isLimit) {
      final priceStr = _priceController.text.trim();
      final price = double.tryParse(priceStr);
      if (price == null || price <= 0) {
        setState(() => _validationError = 'Enter a valid limit price > 0');
        return;
      }
      final spot = double.tryParse(state.pool?.price ?? '') ?? 0;
      String? priceWarning;
      if (spot > 0 && ((price - spot).abs() / spot) > _fatFingerPctThreshold) {
        final pctOff = (((price - spot) / spot) * 100).toStringAsFixed(1);
        priceWarning =
            'Limit price is $pctOff% away from spot (${spot.toStringAsFixed(4)} HΞ∆T).';
      }
      setState(() => _validationError = null);
      final confirmed = await _confirmOrderDialog(
        title: _sellXfg ? 'Confirm Sell Limit Order' : 'Confirm Buy Limit Order',
        isBuy: !_sellXfg,
        rows: [
          ('SIDE', _sellXfg ? 'SELL XFG' : 'BUY XFG'),
          ('TYPE', 'LIMIT'),
          ('AMOUNT', '$amountStr ${_sellXfg ? 'XFG' : 'HΞ∆T'}'),
          ('LIMIT PRICE', '$priceStr HΞ∆T/XFG'),
          if (_amountUsd.isNotEmpty) ('EST. VALUE', _amountUsd),
        ],
        warning: priceWarning,
        actionLabel: _sellXfg ? 'PLACE SELL ORDER' : 'PLACE BUY ORDER',
      );
      if (!confirmed || !mounted) return;
      try {
        await context.read<HearthCubit>().placeLimitOrder(
          sellXfg: _sellXfg,
          amount: amountStr,
          price: priceStr,
        );
        if (mounted) {
          _amountController.clear();
          _priceController.clear();
        }
      } catch (_) {}
      return;
    }

    setState(() => _validationError = null);
    await context.read<HearthCubit>().getQuote(
      sellXfg: _sellXfg,
      amount: amountStr,
    );
  }

  Future<void> _confirmMarketSwap(HearthState state) async {
    final q = state.quote;
    final input = _amountController.text.trim();
    if (!state.isConnected || q == null || input.isEmpty) return;
    final impactPct = (int.tryParse(q.priceImpactBps) ?? 0) / 100.0;
    final confirmed = await _confirmOrderDialog(
      title: _sellXfg ? 'Confirm Market Sell' : 'Confirm Market Buy',
      isBuy: !_sellXfg,
      rows: [
        ('SIDE', _sellXfg ? 'SELL XFG → HΞ∆T' : 'BUY XFG ← HΞ∆T'),
        ('INPUT', '$input ${_sellXfg ? 'XFG' : 'HΞ∆T'}'),
        ('MIN OUTPUT', '${q.outputAmount} ${_sellXfg ? 'HΞ∆T' : 'XFG'}'),
        ('FEE', q.fee),
        ('PRICE IMPACT', '${impactPct.toStringAsFixed(2)}%'),
      ],
      warning: impactPct >= 5.0
          ? 'High price impact (${impactPct.toStringAsFixed(2)}%).'
          : null,
      actionLabel: _sellXfg ? 'EXECUTE SELL' : 'EXECUTE BUY',
    );
    if (!confirmed || !mounted) return;
    try {
      await context.read<HearthCubit>().executeSwap(
        sellXfg: _sellXfg,
        inputAmount: input,
        minOutput: q.outputAmount,
      );
      if (mounted) _amountController.clear();
    } catch (_) {}
  }

  Future<bool> _confirmOrderDialog({
    required String title,
    required bool isBuy,
    required List<(String, String)> rows,
    required String actionLabel,
    String? warning,
  }) async {
    final directional = isBuy ? TradingTokens.positive : TradingTokens.negative;
    final res = await showDialog<bool>(
      context: context,
      barrierColor: TradingTokens.surfaceOverlay,
      builder: (ctx) => AlertDialog(
        backgroundColor: TradingTokens.surfaceRaised,
        shape: TradingTokens.sharpShape,
        titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
        actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        title: Row(
          children: [
            Text(
              isBuy ? '▲' : '▼',
              style: TradingTokens.mono(
                size: TradingTokens.sizeStandard,
                weight: FontWeight.w700,
                color: directional,
              ),
            ),
            const SizedBox(width: TradingTokens.spaceXs),
            Expanded(
              child: Text(
                title.toUpperCase(),
                style: TradingTokens.mono(
                  size: TradingTokens.sizeStandard,
                  weight: FontWeight.w700,
                  color: TradingTokens.textPrimary,
                ),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (k, v) in rows)
              Container(
                padding: const EdgeInsets.symmetric(
                  vertical: TradingTokens.spaceXs,
                ),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: TradingTokens.borderSubtle),
                  ),
                ),
                child: Row(
                  children: [
                    Text(k, style: TradingTokens.label()),
                    const Spacer(),
                    Text(
                      v,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                        weight: FontWeight.w600,
                        color: TradingTokens.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            if (warning != null) ...[
              const SizedBox(height: TradingTokens.spaceSm),
              Container(
                padding: const EdgeInsets.all(TradingTokens.spaceSm),
                decoration: BoxDecoration(
                  color: TradingTokens.accentTint,
                  border: Border.all(color: TradingTokens.accentSubtle),
                ),
                child: Text(
                  warning,
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    color: TradingTokens.accent,
                    weight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ],
        ),
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx, false),
            style: TradingTokens.outlineButton(),
            child: const Text('CANCEL (ESC)'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TradingTokens.solidButton(background: directional),
            child: Text(actionLabel),
          ),
        ],
      ),
    );
    return res == true;
  }

  void _showShortcuts() {
    showTradingShortcutsDialog(
      context,
      title: 'Hearth Shortcuts',
      bindings: const [
        ('Alt+B', 'Switch ticket to Buy XFG'),
        ('Alt+S', 'Switch ticket to Sell XFG'),
        ('Alt+M', 'Order type: Market'),
        ('Alt+L', 'Order type: Limit'),
        ('Alt+R', 'Refresh pool & order book'),
        ('Alt+1 / 2 / 3', 'Focus Book / Ticket / Liquidity tab'),
        ('Shift+/', 'Show keyboard shortcuts'),
        ('Esc', 'Close active dialog'),
      ],
    );
  }

  @override
  void dispose() {
    _tabController.dispose();
    _amountController
      ..removeListener(_updateUsd)
      ..dispose();
    _priceController.dispose();
    _amountFocus.dispose();
    _priceFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<HearthCubit, HearthState>(
      builder: (context, state) {
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyB, alt: true): () =>
                _setSide(false),
            const SingleActivator(LogicalKeyboardKey.keyS, alt: true): () =>
                _setSide(true),
            const SingleActivator(LogicalKeyboardKey.keyM, alt: true): () =>
                context.read<HearthCubit>().setOrderType(OrderType.market),
            const SingleActivator(LogicalKeyboardKey.keyL, alt: true): () =>
                context.read<HearthCubit>().setOrderType(OrderType.limit),
            const SingleActivator(LogicalKeyboardKey.keyR, alt: true): () =>
                context.read<HearthCubit>().loadPool(),
            const SingleActivator(LogicalKeyboardKey.digit1, alt: true): () =>
                _tabController.index = 0,
            const SingleActivator(LogicalKeyboardKey.digit2, alt: true): () =>
                _tabController.index = 1,
            const SingleActivator(LogicalKeyboardKey.digit3, alt: true): () =>
                _tabController.index = 2,
            const SingleActivator(LogicalKeyboardKey.slash, shift: true):
                _showShortcuts,
          },
          child: Focus(
            autofocus: false,
            child: Scaffold(
              backgroundColor: TradingTokens.surfaceBase,
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildHeaderBar(state),
                  if (state.error != null)
                    TradingErrorBanner(
                      message: state.error!,
                      onRetry: () => context.read<HearthCubit>().loadPool(),
                      onDismiss: () => context.read<HearthCubit>().clearError(),
                    ),
                  if (state.lastResult != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: TradingTokens.spaceSm,
                        vertical: TradingTokens.spaceXs,
                      ),
                      decoration: BoxDecoration(
                        color: TradingTokens.positiveTint,
                        border: Border(
                          bottom: BorderSide(color: TradingTokens.positiveSubtle),
                        ),
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.check,
                            size: 12,
                            color: TradingTokens.positive,
                          ),
                          const SizedBox(width: TradingTokens.spaceXs),
                          Text(
                            state.lastResult!,
                            style: TradingTokens.mono(
                              size: TradingTokens.sizeTertiary,
                              color: TradingTokens.positive,
                              weight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        if (constraints.maxWidth >= TradingTokens.breakpointWide) {
                          return _buildWideWorkspace(state);
                        }
                        return _buildCompactWorkspace(state);
                      },
                    ),
                  ),
                  _buildStatusBar(state),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeaderBar(HearthState state) {
    final spotParsed = double.tryParse(state.pool?.price ?? '');
    final hasLiveSpot = spotParsed != null && spotParsed > 0;
    final xfgUsd = hasLiveSpot ? spotParsed * _heatPegUsd : null;
    final change = _candleChange();

    return Container(
      padding: EdgeInsets.only(
        top: MediaQuery.of(context).padding.top,
        left: TradingTokens.spaceSm,
        right: TradingTokens.spaceSm,
      ),
      decoration: BoxDecoration(
        color: TradingTokens.surfacePanel,
        border: Border(
          bottom: BorderSide(color: TradingTokens.borderDefault),
        ),
      ),
      child: SizedBox(
        height: TradingTokens.headerBarHeight,
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    Text(
                      'XFG/HΞ∆T',
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeStandard,
                        weight: FontWeight.w700,
                        color: TradingTokens.textPrimary,
                      ),
                    ),
                    const SizedBox(width: TradingTokens.spaceSm),
                    Text(
                      hasLiveSpot ? spotParsed.toStringAsFixed(4) : '—',
                      style: TradingTokens.mono(
                        size: TradingTokens.sizePrimary,
                        weight: FontWeight.w700,
                        color: hasLiveSpot
                            ? TradingTokens.textPrimary
                            : TradingTokens.textDisabled,
                      ),
                    ),
                    const SizedBox(width: TradingTokens.spaceSm),
                    if (change != null)
                      TradingDirectionText(
                        text:
                            '${change.$1 >= 0 ? '+' : ''}${change.$1.toStringAsFixed(4)} (${change.$2 >= 0 ? '+' : ''}${change.$2.toStringAsFixed(2)}%)',
                        positive: change.$1 >= 0,
                        size: TradingTokens.sizeTertiary,
                      )
                    else
                      Text(
                        '—',
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeTertiary,
                          color: TradingTokens.textTertiary,
                        ),
                      ),
                    if (xfgUsd != null) ...[
                      const SizedBox(width: TradingTokens.spaceSm),
                      Text(
                        'XFG \$${xfgUsd.toStringAsFixed(2)}',
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeTertiary,
                          color: TradingTokens.textSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(width: TradingTokens.spaceXs),
            TradingStatusBadge(
              label: state.isConnected
                  ? 'LIVE'
                  : (state.isLoading ? 'SYNC' : 'OFFLINE'),
              color: state.isConnected
                  ? TradingTokens.positive
                  : (state.isLoading
                        ? TradingTokens.accent
                        : TradingTokens.negative),
            ),
            const SizedBox(width: TradingTokens.spaceXs),
            TradingFocusable(
              onTap: () => context.read<HearthCubit>().loadPool(),
              tooltip: 'Refresh pool & book (Alt+R)',
              padding: const EdgeInsets.all(TradingTokens.spaceXs),
              child: Icon(
                Icons.refresh,
                size: 14,
                color: TradingTokens.textSecondary,
              ),
            ),
            TradingFocusable(
              onTap: _showShortcuts,
              tooltip: 'Keyboard shortcuts (Shift+?)',
              padding: const EdgeInsets.all(TradingTokens.spaceXs),
              child: Icon(
                Icons.keyboard,
                size: 14,
                color: TradingTokens.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWideWorkspace(HearthState state) {
    return Container(
      color: TradingTokens.surfaceBase,
      padding: const EdgeInsets.all(TradingTokens.hairlineWidth),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            flex: 5,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: 3, child: _buildChartPanel(state)),
                const SizedBox(height: TradingTokens.hairlineWidth),
                Expanded(flex: 2, child: _buildLiquidityPanel(state)),
              ],
            ),
          ),
          const SizedBox(width: TradingTokens.hairlineWidth),
          Expanded(flex: 3, child: _buildOrderBookPanel(state)),
          const SizedBox(width: TradingTokens.hairlineWidth),
          Expanded(flex: 3, child: _buildOrderTicketPanel(state)),
        ],
      ),
    );
  }

  Widget _buildCompactWorkspace(HearthState state) {
    final levelCount =
        (state.orderBookState?.asks.length ?? 0) +
        (state.orderBookState?.bids.length ?? 0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(height: 220, child: _buildChartPanel(state)),
        _buildPoolStatsStrip(state.pool),
        Container(
          height: 30,
          decoration: BoxDecoration(
            color: TradingTokens.surfacePanel,
            border: Border(
              top: BorderSide(color: TradingTokens.borderDefault),
              bottom: BorderSide(color: TradingTokens.borderDefault),
            ),
          ),
          child: TabBar(
            controller: _tabController,
            labelColor: TradingTokens.textPrimary,
            unselectedLabelColor: TradingTokens.textTertiary,
            indicatorColor: TradingTokens.accent,
            indicatorWeight: 2,
            dividerColor: Colors.transparent,
            labelStyle: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              weight: FontWeight.w700,
            ),
            unselectedLabelStyle: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              weight: FontWeight.w500,
            ),
            tabs: [
              Tab(text: 'BOOK ($levelCount)'),
              const Tab(text: 'TICKET'),
              const Tab(text: 'LIQUIDITY'),
            ],
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: _tabController,
            children: [
              _buildOrderBookPanel(state),
              _buildOrderTicketPanel(state),
              _buildLiquidityPanel(state),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildChartPanel(HearthState state) {
    final hasCandles = _candles != null && _candles!.isNotEmpty;
    return TradingPanel(
      title: 'CHART',
      isLoading: _candlesLoading,
      isEmpty: !hasCandles,
      emptyMessage: 'No price history available',
      trailing: Text(
        'HΞ∆T PEG \$${_heatPegUsd.toStringAsFixed(2)}',
        style: TradingTokens.mono(
          size: TradingTokens.sizeTertiary,
          color: TradingTokens.textTertiary,
        ),
      ),
      child: hasCandles
          ? FuegoChart(
              candles: _candles!,
              pair: 'XFG/HΞ∆T',
              bgColor: TradingTokens.surfaceBase,
            )
          : const SizedBox.shrink(),
    );
  }

  Widget _buildPoolStatsStrip(PoolInfo? pool) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: TradingTokens.spaceSm,
        vertical: TradingTokens.spaceXs,
      ),
      decoration: BoxDecoration(
        color: TradingTokens.surfacePanel,
        border: Border(
          top: BorderSide(color: TradingTokens.borderDefault),
        ),
      ),
      child: Row(
        children: [
          _statCell('XFG RES', pool?.xfgBalance ?? '—'),
          _statDivider(),
          _statCell('HΞ∆T RES', pool?.heatBalance ?? '—'),
          _statDivider(),
          _statCell('LP SUPPLY', pool?.heatTotalSupply ?? '—'),
          _statDivider(),
          _statCell('EPOCH FEES', _formatVol(pool?.epochSwapFees.toString())),
        ],
      ),
    );
  }

  Widget _statCell(String label, String value) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(label, style: TradingTokens.label()),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TradingTokens.mono(
              size: TradingTokens.sizeSecondary,
              weight: FontWeight.w600,
              color: TradingTokens.textPrimary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _statDivider() => Container(
    width: TradingTokens.hairlineWidth,
    height: 22,
    color: TradingTokens.borderSubtle,
    margin: const EdgeInsets.symmetric(horizontal: TradingTokens.spaceXs),
  );

  String _formatVol(String? vol) {
    if (vol == null) return '—';
    final v = double.tryParse(vol);
    if (v == null) return '—';
    if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}K HΞ∆T';
    return '${v.toStringAsFixed(0)} HΞ∆T';
  }

  Widget _buildOrderBookPanel(HearthState state) {
    final book = state.orderBookState;
    final hasLevels =
        book != null && (book.asks.isNotEmpty || book.bids.isNotEmpty);
    final levelCount =
        (book?.asks.length ?? 0) + (book?.bids.length ?? 0);

    double globalMax = 1.0;
    if (book != null) {
      for (final e in [...book.asks, ...book.bids]) {
        final v = double.tryParse(e.amount) ?? 0;
        if (v > globalMax) globalMax = v;
      }
    }

    return TradingPanel(
      title: 'ORDER BOOK',
      count: levelCount,
      isLoading: state.isLoading && book == null,
      isEmpty: !hasLevels,
      emptyMessage: 'No active book depth',
      emptyActionLabel: 'REFRESH',
      onEmptyAction: () => context.read<HearthCubit>().loadPool(),
      disconnected: !state.isConnected && !state.isLoading,
      lastUpdatedAt: state.lastUpdatedAt,
      onRetry: () => context.read<HearthCubit>().loadPool(),
      child: book == null
          ? const SizedBox.shrink()
          : Column(
              children: [
                _orderBookHeader(),
                Expanded(
                  child: ListView.builder(
                    itemCount: book.asks.length,
                    reverse: true,
                    itemExtent: TradingTokens.rowHeight,
                    itemBuilder: (_, i) =>
                        _depthRow(book.asks[i], false, globalMax),
                  ),
                ),
                _spreadBar(book),
                Expanded(
                  child: ListView.builder(
                    itemCount: book.bids.length,
                    itemExtent: TradingTokens.rowHeight,
                    itemBuilder: (_, i) =>
                        _depthRow(book.bids[i], true, globalMax),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _orderBookHeader() {
    return Container(
      height: TradingTokens.rowHeight,
      padding: const EdgeInsets.symmetric(horizontal: TradingTokens.spaceSm),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: TradingTokens.borderSubtle)),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 34,
            child: Text('SIDE', style: TradingTokens.label()),
          ),
          Expanded(
            flex: 3,
            child: Text(
              'PRICE (HΞ∆T)',
              textAlign: TextAlign.right,
              style: TradingTokens.label(),
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              'AMOUNT (XFG)',
              textAlign: TextAlign.right,
              style: TradingTokens.label(),
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              'ORDERS',
              textAlign: TextAlign.right,
              style: TradingTokens.label(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _depthRow(OrderBookLevel level, bool isBid, double globalMax) {
    final amount = double.tryParse(level.amount) ?? 0.0;
    final pct = globalMax > 0 ? (amount / globalMax).clamp(0.0, 1.0) : 0.0;
    final color = isBid ? TradingTokens.positive : TradingTokens.negative;
    final tint = isBid ? TradingTokens.positiveTint : TradingTokens.negativeTint;

    return TradingFocusable(
      onTap: () => _prefillFromBook(level, isBid),
      tooltip: 'Use ${level.price} in limit ticket',
      child: Stack(
        children: [
          Positioned.fill(
            child: Align(
              alignment: Alignment.centerRight,
              child: FractionallySizedBox(
                widthFactor: pct,
                child: Container(color: tint),
              ),
            ),
          ),
          Container(
            height: TradingTokens.rowHeight,
            padding: const EdgeInsets.symmetric(
              horizontal: TradingTokens.spaceSm,
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 34,
                  child: Text(
                    isBid ? '▲B' : '▼A',
                    style: TradingTokens.mono(
                      size: TradingTokens.sizeTertiary,
                      weight: FontWeight.w700,
                      color: color,
                    ),
                  ),
                ),
                Expanded(
                  flex: 3,
                  child: Text(
                    level.price,
                    textAlign: TextAlign.right,
                    style: TradingTokens.mono(
                      size: TradingTokens.sizeSecondary,
                      weight: FontWeight.w600,
                      color: color,
                    ),
                  ),
                ),
                Expanded(
                  flex: 3,
                  child: Text(
                    level.amount,
                    textAlign: TextAlign.right,
                    style: TradingTokens.mono(
                      size: TradingTokens.sizeSecondary,
                      color: TradingTokens.textPrimary,
                    ),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Text(
                    '${level.orderCount}',
                    textAlign: TextAlign.right,
                    style: TradingTokens.mono(
                      size: TradingTokens.sizeTertiary,
                      color: TradingTokens.textTertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _spreadBar(OrderBookState book) {
    final ask = book.bestAsk?.price ?? '—';
    final spread = book.spread.isNotEmpty ? book.spread : '—';
    return Container(
      height: TradingTokens.rowHeight + 2,
      padding: const EdgeInsets.symmetric(horizontal: TradingTokens.spaceSm),
      decoration: BoxDecoration(
        color: TradingTokens.surfaceRaised,
        border: Border(
          top: BorderSide(color: TradingTokens.borderDefault),
          bottom: BorderSide(color: TradingTokens.borderDefault),
        ),
      ),
      child: Row(
        children: [
          Text('BEST ASK', style: TradingTokens.label()),
          const SizedBox(width: TradingTokens.spaceXs),
          Text(
            ask,
            style: TradingTokens.mono(
              size: TradingTokens.sizeStandard,
              weight: FontWeight.w700,
              color: TradingTokens.textPrimary,
            ),
          ),
          const Spacer(),
          Text('SPREAD ', style: TradingTokens.label()),
          Text(
            spread,
            style: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              color: TradingTokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOrderTicketPanel(HearthState state) {
    final isLimit = state.orderType == OrderType.limit;
    final canOrder = state.isConnected && state.pool != null;
    final directional = _sellXfg
        ? TradingTokens.negative
        : TradingTokens.positive;

    return TradingPanel(
      title: 'ORDER TICKET',
      disconnected: !state.isConnected && !state.isLoading,
      lastUpdatedAt: state.lastUpdatedAt,
      onRetry: () => context.read<HearthCubit>().loadPool(),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(TradingTokens.spaceSm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TradingFocusable(
                    onTap: () => _setSide(false),
                    tooltip: 'Buy XFG (Alt+B)',
                    selected: !_sellXfg,
                    selectedColor: TradingTokens.positive,
                    backgroundColor: TradingTokens.surfaceRaised,
                    borderColor: !_sellXfg
                        ? TradingTokens.positive
                        : TradingTokens.borderDefault,
                    padding: const EdgeInsets.symmetric(
                      vertical: TradingTokens.spaceSm,
                    ),
                    child: Text(
                      '▲ BUY XFG',
                      textAlign: TextAlign.center,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                        weight: FontWeight.w700,
                        color: !_sellXfg
                            ? TradingTokens.onSolid
                            : TradingTokens.textSecondary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: TradingTokens.hairlineWidth),
                Expanded(
                  child: TradingFocusable(
                    onTap: () => _setSide(true),
                    tooltip: 'Sell XFG (Alt+S)',
                    selected: _sellXfg,
                    selectedColor: TradingTokens.negative,
                    backgroundColor: TradingTokens.surfaceRaised,
                    borderColor: _sellXfg
                        ? TradingTokens.negative
                        : TradingTokens.borderDefault,
                    padding: const EdgeInsets.symmetric(
                      vertical: TradingTokens.spaceSm,
                    ),
                    child: Text(
                      '▼ SELL XFG',
                      textAlign: TextAlign.center,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                        weight: FontWeight.w700,
                        color: _sellXfg
                            ? TradingTokens.onSolid
                            : TradingTokens.textSecondary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Row(
              children: [
                _orderTypeButton(
                  'MARKET',
                  'Market order (Alt+M)',
                  !isLimit,
                  () {
                    context.read<HearthCubit>().setOrderType(OrderType.market);
                    _priceController.clear();
                  },
                ),
                const SizedBox(width: TradingTokens.spaceXs),
                _orderTypeButton(
                  'LIMIT',
                  'Limit order (Alt+L)',
                  isLimit,
                  () => context.read<HearthCubit>().setOrderType(OrderType.limit),
                ),
              ],
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Text(
              _sellXfg ? 'AMOUNT (XFG)' : 'AMOUNT (HΞ∆T)',
              style: TradingTokens.label(),
            ),
            const SizedBox(height: TradingTokens.spaceXs),
            TextField(
              controller: _amountController,
              focusNode: _amountFocus,
              enabled: canOrder,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              style: TradingTokens.mono(
                size: TradingTokens.sizePrimary,
                weight: FontWeight.w600,
              ),
              decoration: TradingTokens.inputDecoration(
                hintText: '0.0000',
                suffix: _amountUsd.isNotEmpty
                    ? Padding(
                        padding: const EdgeInsets.only(
                          left: TradingTokens.spaceXs,
                        ),
                        child: Text(
                          _amountUsd,
                          style: TradingTokens.mono(
                            size: TradingTokens.sizeTertiary,
                            color: TradingTokens.textTertiary,
                          ),
                        ),
                      )
                    : null,
              ),
            ),
            const SizedBox(height: TradingTokens.spaceXs),
            Row(
              children: [
                for (final pct in const [25, 50, 75, 100]) ...[
                  Expanded(
                    child: TradingFocusable(
                      onTap: canOrder ? () => _applyBalancePercent(pct) : null,
                      tooltip: 'Fill $pct% of unlocked balance',
                      backgroundColor: TradingTokens.surfaceRaised,
                      borderColor: TradingTokens.borderDefault,
                      padding: const EdgeInsets.symmetric(
                        vertical: TradingTokens.spaceXs,
                      ),
                      child: Text(
                        '$pct%',
                        textAlign: TextAlign.center,
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeTertiary,
                          color: canOrder
                              ? TradingTokens.textSecondary
                              : TradingTokens.textDisabled,
                        ),
                      ),
                    ),
                  ),
                  if (pct != 100) const SizedBox(width: TradingTokens.spaceXxs),
                ],
              ],
            ),
            if (isLimit) ...[
              const SizedBox(height: TradingTokens.spaceSm),
              Text('LIMIT PRICE (HΞ∆T / XFG)', style: TradingTokens.label()),
              const SizedBox(height: TradingTokens.spaceXs),
              TextField(
                controller: _priceController,
                focusNode: _priceFocus,
                enabled: canOrder,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                textAlign: TextAlign.right,
                style: TradingTokens.mono(
                  size: TradingTokens.sizePrimary,
                  weight: FontWeight.w600,
                ),
                decoration: TradingTokens.inputDecoration(
                  hintText: state.pool?.price ?? '0.0000',
                ),
              ),
            ],
            if (_validationError != null) ...[
              const SizedBox(height: TradingTokens.spaceSm),
              TradingErrorBanner(
                message: _validationError!,
                onDismiss: () => setState(() => _validationError = null),
              ),
            ],
            const SizedBox(height: TradingTokens.spaceSm),
            ElevatedButton(
              onPressed: canOrder ? () => _submitOrder(state, isLimit) : null,
              style: TradingTokens.solidButton(background: directional),
              child: Text(
                isLimit
                    ? (_sellXfg ? '▼ PLACE SELL LIMIT' : '▲ PLACE BUY LIMIT')
                    : (_sellXfg ? '▼ QUOTE SELL XFG' : '▲ QUOTE BUY XFG'),
              ),
            ),
            if (!isLimit && state.quote != null) ...[
              const SizedBox(height: TradingTokens.spaceSm),
              _quoteBox(state.quote!),
              const SizedBox(height: TradingTokens.spaceXs),
              ElevatedButton(
                onPressed: canOrder ? () => _confirmMarketSwap(state) : null,
                style: TradingTokens.solidButton(background: directional),
                child: Text(
                  _sellXfg ? '▼ CONFIRM SELL SWAP' : '▲ CONFIRM BUY SWAP',
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _orderTypeButton(
    String label,
    String tooltip,
    bool active,
    VoidCallback onTap,
  ) {
    return TradingFocusable(
      onTap: onTap,
      tooltip: tooltip,
      selected: active,
      selectedColor: TradingTokens.surfaceActive,
      backgroundColor: TradingTokens.surfaceRaised,
      borderColor: active ? TradingTokens.accent : TradingTokens.borderDefault,
      padding: const EdgeInsets.symmetric(
        horizontal: TradingTokens.spaceSm,
        vertical: TradingTokens.spaceXs,
      ),
      child: Text(
        label,
        style: TradingTokens.mono(
          size: TradingTokens.sizeTertiary,
          weight: FontWeight.w700,
          color: active ? TradingTokens.textPrimary : TradingTokens.textTertiary,
        ),
      ),
    );
  }

  Widget _quoteBox(AmmQuote quote) {
    final heatStr = _sellXfg
        ? quote.outputAmount
        : _amountController.text.trim();
    final heatVal = double.tryParse(heatStr) ?? 0;
    final usd = heatVal * _heatPegUsd;
    final impact = (int.tryParse(quote.priceImpactBps) ?? 0) / 100.0;
    return Container(
      padding: const EdgeInsets.all(TradingTokens.spaceSm),
      decoration: BoxDecoration(
        color: TradingTokens.surfaceRaised,
        border: Border.all(color: TradingTokens.borderDefault),
      ),
      child: Column(
        children: [
          _quoteRow('RECEIVE', quote.outputAmount, primary: true),
          _quoteRow('EST. USD', '≈\$${usd.toStringAsFixed(2)}'),
          _quoteRow('FEE', quote.fee),
          _quoteRow('IMPACT', '${impact.toStringAsFixed(2)}%'),
        ],
      ),
    );
  }

  Widget _quoteRow(String label, String value, {bool primary = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: TradingTokens.spaceXxs),
      child: Row(
        children: [
          Text(label, style: TradingTokens.label()),
          const Spacer(),
          Text(
            value,
            style: TradingTokens.mono(
              size: primary
                  ? TradingTokens.sizeStandard
                  : TradingTokens.sizeSecondary,
              weight: primary ? FontWeight.w700 : FontWeight.w500,
              color: primary
                  ? TradingTokens.textPrimary
                  : TradingTokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLiquidityPanel(HearthState state) {
    final pool = state.pool;
    return TradingPanel(
      title: 'POOL & LIQUIDITY',
      disconnected: !state.isConnected && !state.isLoading,
      lastUpdatedAt: state.lastUpdatedAt,
      onRetry: () => context.read<HearthCubit>().loadPool(),
      trailing: const TradingStatusBadge(
        label: 'AUTO-COMPOUND',
        color: TradingTokens.accent,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(TradingTokens.spaceSm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _quoteRow('XFG RESERVE', pool?.xfgBalance ?? '—'),
            _quoteRow('HΞ∆T RESERVE', pool?.heatBalance ?? '—'),
            _quoteRow('LP TOTAL SUPPLY', pool?.heatTotalSupply ?? '—'),
            _quoteRow(
              'EPOCH SWAP FEES',
              _formatVol(pool?.epochSwapFees.toString()),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Text(
              'Swap spread fees auto-compound into pool reserves.',
              style: TradingTokens.prose(size: TradingTokens.sizeTertiary),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: state.isConnected
                        ? () => _showAddLiquidity(context)
                        : null,
                    style: TradingTokens.outlineButton(
                      foreground: TradingTokens.positive,
                      borderColor: TradingTokens.positiveSubtle,
                    ),
                    child: const Text('+ ADD LP'),
                  ),
                ),
                const SizedBox(width: TradingTokens.spaceSm),
                Expanded(
                  child: OutlinedButton(
                    onPressed: state.isConnected
                        ? () => _showRemoveLiquidity(context)
                        : null,
                    style: TradingTokens.outlineButton(
                      foreground: TradingTokens.negative,
                      borderColor: TradingTokens.negativeSubtle,
                    ),
                    child: const Text('- WITHDRAW LP'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusBar(HearthState state) {
    return Container(
      height: 22,
      padding: const EdgeInsets.symmetric(horizontal: TradingTokens.spaceSm),
      decoration: BoxDecoration(
        color: TradingTokens.surfacePanel,
        border: Border(top: BorderSide(color: TradingTokens.borderDefault)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'HEARTH AMM · FEE 1.0% (69% CD / 20% LP / 11% TREASURY)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                color: TradingTokens.textTertiary,
              ),
            ),
          ),
          const SizedBox(width: TradingTokens.spaceSm),
          Text(
            'UPD ${formatStaleTimestamp(state.lastUpdatedAt)}',
            style: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              color: TradingTokens.textTertiary,
            ),
          ),
        ],
      ),
    );
  }

  void _showAddLiquidity(BuildContext context) {
    showDialog<void>(
      context: context,
      barrierColor: TradingTokens.surfaceOverlay,
      builder: (_) => BlocProvider.value(
        value: context.read<HearthCubit>(),
        child: const AddLiquidityDialog(),
      ),
    );
  }

  void _showRemoveLiquidity(BuildContext context) {
    showDialog<void>(
      context: context,
      barrierColor: TradingTokens.surfaceOverlay,
      builder: (_) => BlocProvider.value(
        value: context.read<HearthCubit>(),
        child: const RemoveLiquidityDialog(),
      ),
    );
  }
}
