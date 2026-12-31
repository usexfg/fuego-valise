# Node picker and status screen (T4), started 2026-12-31

| # | Task | Owner | Status |
|---|------|-------|--------|
| 1 | Node dialog (phone and desktop), opens once on a phone's first run, replaces both remote node controls in Settings | T4 agent | DONE |
| 2 | One-time desktop question about running a node | T4 agent | DONE |
| 3 | Wallet, Node and Swaps status with labels, Retry and Details; "Unified" lines removed; splash warns only on real failures | T4 agent | DONE |
| 4 | Swaps view only on Android and iOS, guarded in DexCubit and widgets | T4 agent | DONE |
| 5 | Swap Settings Stop stops the xfg-swapd that DaemonManager started | T4 agent | DONE |
| 6 | Mnemonic test no longer bans the word "actress" | T4 agent | DONE |

Shared service changes: `WalletdHealth` reads `height`, `network_height` and `next_retry_secs`; `stopSwapd` also cancels the pending crash restart.

Not covered: Hearth pool trades stay available on phones (they use the wallet service, not xfg-swapd). No device was run.

| Sign-off | Result |
|----------|--------|
| Build compiles | pending CI |
| Tests pass | pending CI |
| All tasks done | yes |
