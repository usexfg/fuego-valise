import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../bloc/wallet/wallet_cubit.dart';
import '../../main.dart' as app;
import '../../services/fuego_vault_service.dart';
import '../../services/node_connection.dart';
import '../../utils/theme.dart';
import '../home/home_screen.dart';
import '../dex/dex_screen.dart';
import '../fuego/cd/cd_overview_screen.dart';
import '../fuego/hearth/hearth_screen.dart';
import '../node/node_dialog.dart';
import '../node/node_status.dart';
import '../node/status_panel.dart';
import '../settings/settings_screen.dart';

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  int _currentIndex = 0;

  final List<Widget> _screens = const [
    HomeScreen(),
    HearthScreen(),
    CdOverviewScreen(),
    DexScreen(),
    SettingsScreen(),
  ];

  final List<_NavItem> _navItems = const [
    _NavItem(icon: Icons.account_balance_wallet, label: 'Wallet'),
    _NavItem(icon: Icons.swap_horiz, label: 'Hearth'),
    _NavItem(icon: Icons.savings, label: 'CDs'),
    _NavItem(icon: Icons.swap_calls, label: 'DEX'),
    _NavItem(icon: Icons.settings, label: 'Settings'),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
      unawaited(
        askNodeQuestionIfNeeded(
          context,
          app.nodeConnection,
          useTestnet: app.useTestnet,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: _withStatusPanel(
        IndexedStack(index: _currentIndex, children: _screens),
      ),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          color: AppTheme.surfaceColor,
          border: Border(
            top: BorderSide(
              color: AppTheme.textMuted.withOpacity(0.3),
              width: 0.5,
            ),
          ),
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: List.generate(_navItems.length, (i) {
                final isSelected = _currentIndex == i;
                return GestureDetector(
                  onTap: () => setState(() => _currentIndex = i),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: isSelected
                          ? AppTheme.primaryColor.withOpacity(0.1)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _navItems[i].icon,
                          color: isSelected
                              ? AppTheme.primaryColor
                              : AppTheme.textMuted,
                          size: 22,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _navItems[i].label,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: isSelected
                                ? FontWeight.w600
                                : FontWeight.normal,
                            color: isSelected
                                ? AppTheme.primaryColor
                                : AppTheme.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
      ),
    );
  }

  Widget _withStatusPanel(Widget page) {
    return StatusPanel(
      child: page,
      alwaysShow: _currentIndex == 0,
      read: _readStatus,
      onRetry: () => _applyChoice(app.nodeConnection.choice),
      onChooseAutomatic: () => _applyChoice(const NodeChoice.automatic()),
      onReopenWallet: () =>
          unawaited(context.read<WalletCubit>().reopenWallet()),
      details: _statusDetails,
    );
  }

  void _applyChoice(NodeChoice choice) {
    unawaited(
      app.nodeConnection.setNodeChoice(choice, useTestnet: app.useTestnet),
    );
  }

  StatusInput _readStatus() {
    final nodes = app.nodeConnection;
    final daemons = app.daemonManager;
    final endpoints = nodes.lastEndpoints;
    final swapRunning =
        daemons.swapdRunning && daemons.eventBus.health.value.swapdRunning;
    return StatusInput(
      health: daemons.walletdHealth,
      serviceRunning: daemons.walletdRunning,
      isPhone: nodes.isPhone,
      localNode: nodes.useLocalNode && !nodes.fallbackActive,
      fallbackActive: nodes.fallbackActive,
      namedNodeDown: endpoints?.namedNodeDown ?? false,
      nodeUnconfirmed: endpoints?.nodeUnconfirmed ?? false,
      swapRunning: swapRunning,
      swapFailed: daemons.daemonErrors['swapd'] != null,
      walletLocked: !context.read<FuegoVaultService>().isUnlocked,
      walletOpen: context.read<WalletCubit>().state.walletOpen,
    );
  }

  List<String> _statusDetails() {
    final daemons = app.daemonManager;
    final endpoints = app.nodeConnection.lastEndpoints;
    final health = daemons.walletdHealth;
    return [
      'Wallet service (walletd): '
          '${daemons.walletdRunning ? 'port ${daemons.walletdPort}' : 'not running'}',
      'Node: ${endpoints?.chainHost ?? 'unknown'}:${daemons.chainPort}',
      'Phase: ${health?.phase ?? 'no report'}',
      'Height: ${health?.height ?? '-'} of ${health?.networkHeight ?? '-'}',
      if (!app.nodeConnection.isPhone)
        'Swap daemon (xfg-swapd): port ${daemons.swapdPort}, '
            '${daemons.swapdRunning ? 'started' : 'not started'}',
      if (health?.lastError != null) 'Node error: ${health!.lastError}',
      for (final error in daemons.daemonErrors.entries)
        '${error.key} error: ${error.value}',
      if (app.daemonError != null) 'Connection: ${app.daemonError}',
    ];
  }
}

class _NavItem {
  final IconData icon;
  final String label;
  const _NavItem({required this.icon, required this.label});
}
