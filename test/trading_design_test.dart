import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/dex/dex_cubit.dart';
import 'package:fuego/bloc/hearth/hearth_cubit.dart';
import 'package:fuego/models/heat_amm.dart';
import 'package:fuego/screens/dex/dex_screen.dart';
import 'package:fuego/screens/fuego/hearth/hearth_screen.dart';
import 'package:fuego/services/fuego_daemon_client.dart';
import 'package:fuego/utils/trading_tokens.dart';
import 'package:fuego/widgets/trading/trading_primitives.dart';

double _channelLum(double c) =>
    c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _luminance(Color c) =>
    0.2126 * _channelLum(c.r) +
    0.7152 * _channelLum(c.g) +
    0.0722 * _channelLum(c.b);

Color _compositeOver(Color fg, Color bg) {
  final a = fg.a;
  return Color.from(
    alpha: 1.0,
    red: fg.r * a + bg.r * (1.0 - a),
    green: fg.g * a + bg.g * (1.0 - a),
    blue: fg.b * a + bg.b * (1.0 - a),
  );
}

double _contrastRatio(Color fg, Color bg) {
  final c1 = _compositeOver(fg, bg);
  final l1 = _luminance(c1);
  final l2 = _luminance(bg);
  final hi = math.max(l1, l2);
  final lo = math.min(l1, l2);
  return (hi + 0.05) / (lo + 0.05);
}

class _StubDaemonClient extends FuegoDaemonClient {
  _StubDaemonClient({this.throwError}) : super(host: '127.0.0.1');

  final Object? throwError;

  @override
  Future<PoolInfo> getPoolInfo() async {
    if (throwError != null) throw throwError!;
    return const PoolInfo(
      reserveXfg: 10000000000,
      reserveHeat: 1000000000,
      totalLpShares: 5000000000,
      spotPrice: 10,
      epochSwapFees: 42,
      hearthTwap: 10,
      status: 'OK',
    );
  }

  @override
  Future<OrderBookState> getOrderbookState({int depth = 20}) async {
    if (throwError != null) throw throwError!;
    return const OrderBookState(
      asks: [OrderBookLevel(price: '0.1050', amount: '25.00', orderCount: 2)],
      bids: [OrderBookLevel(price: '0.0950', amount: '40.00', orderCount: 3)],
      spread: '0.0100',
      height: 12345,
      status: 'OK',
    );
  }
}

void main() {
  group('TradingTokens invariants', () {
    test('uses near-black canvas, zero radius, and tabular lining mono', () {
      expect(TradingTokens.surfaceBase, isNot(equals(const Color(0xFF000000))));
      expect(TradingTokens.radiusZero, equals(BorderRadius.zero));
      final style = TradingTokens.mono();
      expect(style.fontFamily, equals('IBMPlexMono'));
      expect(
        style.fontFeatures,
        containsAll([
          const FontFeature.tabularFigures(),
          const FontFeature.liningFigures(),
        ]),
      );
    });

    test('all foreground tokens pass WCAG AA >= 4.5:1 on all 5 surfaces', () {
      const surfaces = [
        TradingTokens.surfaceBase,
        TradingTokens.surfacePanel,
        TradingTokens.surfaceRaised,
        TradingTokens.surfaceHover,
        TradingTokens.surfaceActive,
      ];
      final foregrounds = <String, Color>{
        'textPrimary': TradingTokens.textPrimary,
        'textSecondary': TradingTokens.textSecondary,
        'textTertiary': TradingTokens.textTertiary,
        'textDisabled': TradingTokens.textDisabled,
        'positive': TradingTokens.positive,
        'negative': TradingTokens.negative,
        'accent': TradingTokens.accent,
      };
      for (final entry in foregrounds.entries) {
        for (final bg in surfaces) {
          final ratio = _contrastRatio(entry.value, bg);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '${entry.key} failed WCAG AA on $bg ($ratio)',
          );
        }
      }
      expect(
        _contrastRatio(TradingTokens.onSolid, TradingTokens.positive),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(TradingTokens.onSolid, TradingTokens.negative),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(TradingTokens.onSolid, TradingTokens.accent),
        greaterThanOrEqualTo(4.5),
      );
    });
  });

  group('TradingPanel states', () {
    testWidgets('renders loading, empty, error, and disconnected states', (
      tester,
    ) async {
      bool dismissed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const Expanded(
                  child: TradingPanel(
                    title: 'LOAD',
                    isLoading: true,
                    isEmpty: true,
                    child: Text('DATA'),
                  ),
                ),
                const Expanded(
                  child: TradingPanel(
                    title: 'EMPTY',
                    isEmpty: true,
                    emptyMessage: 'Nothing here',
                    child: Text('DATA'),
                  ),
                ),
                Expanded(
                  child: TradingPanel(
                    title: 'ERR',
                    error: 'Feed failure',
                    onDismissError: () => dismissed = true,
                    disconnected: true,
                    lastUpdatedAt: DateTime(2026, 12, 30, 11, 22, 33),
                    child: const Text('STALE ROW'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byType(TradingSkeleton), findsOneWidget);
      expect(find.text('Nothing here'), findsOneWidget);
      expect(find.text('Feed failure'), findsOneWidget);
      expect(find.textContaining('Last update: 11:22:33'), findsOneWidget);

      final opacityWidget = tester.widget<Opacity>(
        find.ancestor(of: find.text('STALE ROW'), matching: find.byType(Opacity)),
      );
      expect(opacityWidget.opacity, lessThan(0.6));

      await tester.tap(find.byIcon(Icons.close));
      expect(dismissed, isTrue);
    });
  });

  group('HearthScreen trading-design behavior', () {
    testWidgets('surfaces errors and disables order entry when disconnected', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final cubit = HearthCubit(
        _StubDaemonClient(throwError: Exception('rpc offline')),
      );
      addTearDown(cubit.close);

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<HearthCubit>.value(
            value: cubit,
            child: const HearthScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('rpc offline'), findsOneWidget);
      expect(find.text('OFFLINE'), findsOneWidget);

      final quoteBtn = tester.widget<ElevatedButton>(
        find.widgetWithText(ElevatedButton, '▼ QUOTE SELL XFG'),
      );
      expect(quoteBtn.onPressed, isNull);
    });

    testWidgets('tiles chart, order book, and order ticket on wide viewport', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final cubit = HearthCubit(_StubDaemonClient());
      addTearDown(cubit.close);

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<HearthCubit>.value(
            value: cubit,
            child: const HearthScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('LIVE'), findsOneWidget);
      expect(find.text('ORDER BOOK (2)'), findsOneWidget);
      expect(find.text('ORDER TICKET'), findsOneWidget);
      expect(find.text('POOL & LIQUIDITY'), findsOneWidget);
      expect(find.text('0.1050'), findsNWidgets(2));
      expect(find.text('0.0950'), findsOneWidget);
    });

    testWidgets('collapses cleanly into tabbed view on narrow viewport', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final cubit = HearthCubit(_StubDaemonClient());
      addTearDown(cubit.close);

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<HearthCubit>.value(
            value: cubit,
            child: const HearthScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('BOOK (2)'), findsOneWidget);
      expect(find.text('TICKET'), findsOneWidget);
      expect(find.text('LIQUIDITY'), findsOneWidget);
    });
  });

  group('DexScreen trading-design behavior', () {
    testWidgets('disables order buttons when disconnected and opens Alt+P', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final cubit = DexCubit();
      addTearDown(cubit.close);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BlocProvider<DexCubit>.value(
              value: cubit,
              child: const DexScreen(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('OFFLINE'), findsOneWidget);
      final postBtn = tester.widget<ElevatedButton>(
        find.widgetWithText(ElevatedButton, '▼ POST OFFER'),
      );
      final reqBtn = tester.widget<ElevatedButton>(
        find.widgetWithText(ElevatedButton, '▲ REQUEST SWAP'),
      );
      expect(postBtn.onPressed, isNull);
      expect(reqBtn.onPressed, isNull);

      await tester.tap(find.text('XFG/ETH'));
      await tester.pumpAndSettle();
      expect(find.text('SELECT PAIR'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('SELECT PAIR'), findsNothing);
    });

    testWidgets('collapses cleanly into tabbed view on narrow viewport', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final cubit = DexCubit();
      addTearDown(cubit.close);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BlocProvider<DexCubit>.value(
              value: cubit,
              child: const DexScreen(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(TabBar),
          matching: find.text('OFFERS (0)'),
        ),
        findsOneWidget,
      );
      expect(find.text('TRADE'), findsOneWidget);
      expect(find.text('DIRECT (0)'), findsOneWidget);
      expect(find.text('HISTORY (0)'), findsOneWidget);
    });
  });

  group('Static trading-surface guardrails', () {
    test('refactored trading files have zero BorderRadius.circular or raw hex', () {
      const files = [
        'lib/screens/fuego/hearth/hearth_screen.dart',
        'lib/screens/fuego/hearth/liquidity_dialogs.dart',
        'lib/screens/dex/dex_screen.dart',
        'lib/screens/dex/peer_swap_screen.dart',
        'lib/widgets/fuego_chart.dart',
        'lib/widgets/maison_candle_chart.dart',
        'lib/widgets/swap/swap_card.dart',
        'lib/widgets/swap/swap_amount_row.dart',
        'lib/widgets/swap/confirmation_cluster.dart',
        'lib/widgets/swap/failure_card.dart',
        'lib/widgets/swap/timelock_countdown.dart',
        'lib/widgets/swap/swap_timeline_stepper.dart',
        'lib/widgets/swap/contract_inspector_sheet.dart',
        'lib/widgets/swap/swap_receipt.dart',
      ];
      final rawColor = RegExp(r'Color\(0x[0-9A-Fa-f]{8}\)');
      for (final path in files) {
        final src = File(path).readAsStringSync();
        expect(
          src.contains('BorderRadius.circular'),
          isFalse,
          reason: '$path contains rounded corners',
        );
        expect(
          src.contains('CormorantGaramond'),
          isFalse,
          reason: '$path contains editorial serif font',
        );
        expect(
          src.contains('showSuccessConfetti'),
          isFalse,
          reason: '$path invokes confetti animation',
        );
        expect(
          rawColor.hasMatch(src),
          isFalse,
          reason: '$path contains raw Color(0x...) literal instead of token',
        );
      }
    });
  });
}
