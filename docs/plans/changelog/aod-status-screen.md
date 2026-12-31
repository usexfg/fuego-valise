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
| Build compiles | Analyze job green on 0f1f85d (run 52894415793); platform builds cancelled, not run |
| Tests pass | 254 passed; 3 mutations failed 13 tests and were reverted |
| All tasks done | yes |

## Review fixes, 2026-12-31

| # | Task | Status |
|---|------|--------|
| 1 | Phones may claim, refund and approve zero; no screen reaches these yet | DONE |
| 2 | "Sending works" needs walletd `wallet_status` to report an open wallet | DONE |
| 3 | Swap Settings Stop holds for the session | DONE |
| 4 | A tap outside no longer answers the desktop node question | DONE |
| 5 | Phones poll neither `list_swaps` nor xfg-swapd health | DONE |
| 6 | View-only line on the phone history and empty lists | DONE |

| Sign-off | Result |
|----------|--------|
| Build compiles | Analyze job green on 69f857d (run 52901037193); platform builds cancelled, not run |
| Tests pass | 264 passed, 0 format changes |
| Mutation check | Review fixes 1 and 2 broken on purpose (run 52900326331): one test failed for each, then reverted. The summary counts 3 failures; the log names only those 2 |
| All tasks done | yes |
