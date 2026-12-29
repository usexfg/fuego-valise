# Always-on daemons: thread specs

Base: `feat/always-on-daemons`, cut from master `6c2ea08`. Suite pin `3afe5ebf`.
Goal: every time the app opens, walletd answers and fuegod is running, or the screen names the fault and the app is already retrying.

## Findings

"Executed" means the master build of `fuego_walletd` was run on Linux against a stand-in `fuegod` script. "Read" means source only.

| ID | Finding | Where | Basis |
|----|---------|-------|-------|
| D1 | Windows never finds its backends. The bundle ships `fuego_walletd.exe`; every Dart lookup omits `.exe`. Rust's `xfg-swapd` lookup has the same fault | `daemon_manager.dart` `_find*Binary`, `core/src/swapd.rs` `find_swapd_binary` | Read |
| D2 | One failed local start switches the app to a remote node for good: the fallback saves `remote` as the user's choice | `node_connection.dart` `_connectRemoteProxy` | Read |
| D3 | walletd opens its port only after fuegod answers. The app gives up at 180 s, walletd waits 240 s (480 s after an index repair). A slow chain load therefore looks like a failure | `core/src/main.rs`, `daemon_manager.dart` `_startWalletd` | Executed: no reply while the node was loading |
| D4 | After that timeout the app starts a second walletd without stopping the first, and loses the first one's handle | `_startWalletd` | Read |
| D5 | Stopping walletd leaves fuegod running with no parent. walletd has no signal handling. The next launch force-kills that fuegod, which risks chain index damage | `core/src/main.rs`, `_freePort` | Orphan executed; index damage is a hypothesis |
| D6 | Nothing restarts fuegod or walletd after a crash. Only xfg-swapd is restarted, once | `core/src/fuegod.rs`, `daemon_manager.dart` | fuegod executed; walletd read |
| D7 | walletd returns HTTP 200 with `status: degraded` when fuegod is dead, and the app accepts any 200 as success | `server.rs` `health_check`, `_startWalletd` | walletd side executed; app side read |
| D8 | walletd's "falling back to remote" in local mode targets 127.0.0.1, the node that just failed | `main.rs` `Serve` | Executed |
| D9 | The app tries `unified` first. `unified` has no `--auth-token-file` or `--daemon-host` option, so it exits on every launch. It has no `open_wallet` either, so it could not serve the vault. The first launch also creates a container wallet nobody uses | `_startUnifyd`, suite `PaymentServiceConfiguration.cpp` | Read; unified was not run |
| D10 | When fuegod is missing, walletd downloads the latest suite release and runs it with no checksum or signature check | `core/src/release.rs` | Read |
| D11 | A port held by another program stops startup. There is no alternative port | `_freePort` | Read |
| D12 | Linux needs `lsof` to find a stale daemon. Without it the check silently reports the port as free | `_findPidOnPort` | Read |
| D13 | Two app instances can run and fight over ports and data | runners, Linux uses `G_APPLICATION_NON_UNIQUE` | Read |
| D14 | Starting swaps from Swap Settings calls `startAll(useLocalNode: true)` whatever mode the user chose | `swap_settings_screen.dart` `_startSwapd` | Read |
| D15 | CI never launches the packaged daemons. The one live test skips itself when binaries are absent, and looks for a directory that no longer exists | `test/daemon_stack_live_test.dart`, `fuego-wallet-ci.yml` | Read |
| D16 | The macOS job is cancelled at its 60 minute limit on master, so there is no current macOS artifact | `fuego-wallet-ci.yml` | Job times: 07:04:53 to 08:05:18 |

## Health contract (T1 serves it, T2 reads it)

`GET /health` answers as soon as walletd binds, within 2 s of launch. Existing keys keep their meaning. New keys:

```json
{
  "contract": 1,
  "phase": "starting | loading | syncing | ready | degraded | stopping",
  "node": {
    "mode": "local | remote",
    "rpc_port": 18180,
    "running": true,
    "height": 0,
    "network_height": 0,
    "restarts": 0,
    "last_error": null,
    "next_retry_secs": null
  }
}
```

- `starting`: fuegod not spawned yet. `loading`: process alive, RPC not answering. `syncing`: RPC answers, below network height. `ready`: RPC answers and synced. `degraded`: process down, retry scheduled. `stopping`: shutdown in progress.
- `last_error` holds one line without paths under the home directory, addresses or tokens. It is served only to callers that present the bearer token; others get null.
- The app counts walletd as up on any phase except `stopping`. It counts the node as up on `syncing` or `ready`.

## Rules for every thread

- Load `okoc` first, then read this file. Run the `fuego-guardian` checks yourself. Do not start other agents.
- Work only in your own clone and push only your own branch. Never push master or `feat/always-on-daemons`.
- Each task has a success check and a mutation check: break the fix, show the test fails, restore it.
- No code comments unless essential. No Claude co-author line. Commit author: the identity configured in your clone.
- Do not delete user data: chain files, wallets, containers, `master_seed.bin`.
- Do not write to `CHANGELOG.agent.md`. Put your entry in `docs/plans/changelog/<branch-tail>.md`; the coordinator merges them. This avoids conflicts.
- No Flutter in the container. Dart is gated by CI: `gh workflow run fuego-wallet-ci.yml --ref <branch>`.
- Report what was executed and what was only read.

## T1: walletd owns fuegod (branch `feat/aod-walletd-supervisor`)

Files: `rust-fuego-wallet/core/src/{main,fuegod,server,release,swapd}.rs`, a new `supervisor.rs`, tests. No other files.

1. Bind the HTTP port before starting fuegod and serve the health contract (D3, D7).
   Check: with a stand-in node that takes 20 s to answer, `/health` returns `loading` within 2 s.
2. Supervise fuegod for the life of walletd. Restart on exit with waits of 1, 2, 5, 15, 30, then 60 s; reset after 10 stable minutes. Never kill a live node for loading slowly; the 240 s kill goes (D3, D6).
   Check: kill the node five times; it returns each time and `restarts` counts them.
3. Stop cleanly on SIGTERM, SIGINT, Windows console close, and end of file on stdin when `--exit-with-parent` is given. Send fuegod SIGTERM on Unix or `POST /stop_daemon` on Windows, wait up to 120 s, and only then force it. Report `stopping` meanwhile (D5).
   Without the flag, a closed stdin changes nothing (headless use).
   Check: SIGTERM walletd, and separately close its stdin; the node receives the polite stop and no process remains.
4. Recover from a killed walletd. Write a pid file beside the node data. On start, if that pid is alive, is the fuegod binary, and answers on our port for the same network, adopt it and supervise it; otherwise stop it politely and start a new one. Never signal a pid whose binary does not match (D5).
   Check: `kill -9` walletd, start again; one node runs and it was never force-killed.
5. If the RPC or P2P port is held by a program that is not ours, use the next free port in +1..+20 and report it in `node.rpc_port`. The local node still binds 127.0.0.1 for RPC (D11).
   Check: occupy both ports with an unrelated listener.
6. Local mode never claims a remote fallback. It stays `degraded` and keeps retrying; the app decides on a remote node (D8).
7. Remove the runtime download. A missing fuegod is `degraded` with `last_error: "fuegod is missing from this install"` (D10).
   Check: no code path in `core` fetches an executable.
8. Add `.exe` and the platform path separator to the xfg-swapd lookup (D1).

Keep: the blockindexes quarantine and single retry, pipe draining, bearer token and Host checks, the headless `--seed` flow.
Gate: `cargo test -p rust_fuego_wallet`, plus the checks above as integration tests with a stand-in node binary in `core/tests/`.

## T2: the app supervises walletd (branch `feat/aod-app-supervisor`)

Files: `lib/services/{daemon_manager,node_connection,daemon_event_bus,fuego_rpc_service}.dart`, `lib/main.dart`, `lib/screens/settings/swap_settings_screen.dart` (`_startSwapd` only), `linux/my_application.cc`, `windows/runner/main.cpp`, tests. No visual changes; T4 owns those.

1. Add `.exe` on Windows to every binary lookup (D1). Check: a path test for all four binaries on each platform.
2. Stop starting `unified`. Remove `_startUnifyd` and its call. Leave the bundle and any existing container file untouched (D9). Check: no launch path creates a container.
3. Start walletd with `--exit-with-parent` and keep its stdin open. `stopAll` closes stdin and waits for exit up to 130 s when switching mode; on app exit it closes stdin and returns at once (D5).
4. Treat walletd as up by the health contract, within 15 s. A slow node is a state to show, not a failure (D3, D7). If walletd reports `stopping` from the last session, wait for it to finish; do not kill it.
5. Restart walletd on any exit the app did not ask for, with waits of 1, 2, 5, 15, 30 s, then every 60 s while the app is open. After a restart, reopen the wallet through the existing `WalletCubit` path if the vault is unlocked (D6). One start at a time: a second `connect()` joins or replaces the first, and never leaves two walletd processes (D4).
6. A remote fallback lasts for this session only. Never write it to preferences. While on it, keep `mode` as the user's choice and expose `fallbackActive`. Fall back only when walletd reports the node `degraded` with three failed restarts; never for `loading` or `syncing` (D2).
   Migration: users already switched by the old fault cannot be told apart from users who chose remote. Do not guess. Report this as an owner decision.
7. If port 18189 is held by a program that is not ours, use the next free port in +1..+20 and pass it to every consumer through `ConnectionEndpoints`. Read the node port from the health contract. Remove hard-coded ports on live paths (D11).
8. On Linux, read `/proc/net/tcp` and `/proc/<pid>` in place of `lsof` (D12).
9. One instance per user: a second launch focuses the first window and exits, on Linux and Windows. macOS already does this (D13).
10. Swap Settings starts only xfg-swapd and never changes the node mode (D14).

Gate: analyzer clean, format clean, `flutter test` green in CI. Tests use stand-in processes for: walletd crash loop, stop during start, second connect during start, fallback not persisted, port taken.

## T3: prove it on the packaged app (branch `feat/aod-lifecycle-ci`)

Files: `scripts/smoke_daemon_lifecycle.py` (standard library only), `.github/workflows/fuego-wallet-ci.yml`, `.github/actions/build-desktop-backends/action.yml` (caching only), `test/daemon_stack_live_test.dart`.

1. The script takes a bundle directory and runs the bundled `fuego_walletd` and `fuegod` on testnet, isolated from peers, in a temporary data directory. Scenarios:
   - S1: 20 open and close cycles. walletd answers within 15 s each time; no process is left behind.
   - S2: force-kill fuegod; it returns.
   - S3: force-kill walletd, reopen; exactly one node runs.
   - S4: ports taken by another program.
   - S5: parent dies without warning; both daemons exit cleanly.
   - S6: fuegod removed from the bundle; the health reply names the fault and nothing is downloaded.
2. Run it after bundling on Linux, macOS and Windows. A failure fails the job. Upload the logs.
3. Get macOS under its limit: find the slow step from job logs, cache the suite build by pin as `fuegod-wire-check` does. Raise the limit only if caching is not enough, and state the measured times.
4. Make the live test fail, not skip, when `FUEGO_REQUIRE_BINARIES=1`, and fix its paths.

Mutation check: run the script against master's walletd. S2, S3, S5 and S6 must fail there.

## Later waves

- T4, after T2: startup and status screen. Three lines: Wallet, Node, Swaps. First line says what works now. Blocks left while syncing. Retry and Details. Label a remote fallback.
- T5, after T1: Android. Same supervisor in remote mode, resume after the system kills the process.
- T6, owner decision: iOS. iOS cannot start `fuego_walletd` as a process. See `docs/IOS_WALLETD_FFI_SCOPE.md`.
