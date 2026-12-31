# In-app walletd: revision 2 of the always-on specs

Replaces the T1, T2 and T3 task lists in `2026-12-28-always-on-daemons-threads.md`. The findings table (D1 to D16), the health contract and "Rules for every thread" there still apply.

## Owner decisions, 2026-12-30

1. A desktop user whose saved mode is remote is asked once whether to run their own node.
2. A remote fallback lasts one session and is labelled on screen.
3. iOS ships only once walletd runs inside the app.
4. `unified` leaves the app package.
5. walletd becomes part of the app on every OS.
6. Phones always use a remote node. They get a node picker with an automatic option.

## Design

| Part | Desktop | Android, iOS |
|------|---------|--------------|
| Wallet service (Rust) | inside the app, in `libfuego_ffi` | same code, same calls |
| fuegod (C++) | one child process, supervised by the wallet service | none, remote node |
| xfg-swapd | child process, only when swaps are set up | none |

- One wallet engine: the Rust one. It opens the vault seed and has the HEAT, Hearth, CD and AFK swap calls the app uses.
- `unified --local` does run a node and a wallet in one process, but it is not used. Its wallet is a separate container file, not the vault seed. It has no bearer token support and no add or remove liquidity call. It opens its wallet port only after the chain has loaded, and a node crash takes the wallet with it.
- fuegod stays a separate process so that a node crash or a slow chain load cannot freeze or kill the app, and so that it can finish saving the chain after the window closes.
- The in-app service keeps its loopback HTTP interface. The Dart data layer keeps its calls; only the address and token source change.
- `fuego_walletd` remains as a thin headless wrapper around the same library for servers and CI. It is not shipped in the app.

## FFI contract (T1 provides, T2 calls)

All functions are synchronous, return within 2 s unless stated, catch panics, and return JSON through the existing string convention.

- `fuego_walletd_start(config_json)`. Config: `data_dir`, `mode` (`local` or `remote`), `remote_host`, `remote_port`, `testnet`, `fuegod_path` (local only). Returns `{"ok":true,"port":N,"token":"..."}` or `{"ok":false,"error":"..."}`. The port is chosen by the OS on 127.0.0.1. The token is 32 random bytes made for each start and is never written to disk or logged. Starting while running returns an error.
- `fuego_walletd_status()`. The health contract body plus `"listening": bool`. Works when HTTP does not.
- `fuego_walletd_relisten()`. Rebinds the listener after iOS closes it during suspension. Same port if free, otherwise a new one. Same token. Returns as `start`.
- `fuego_walletd_stop(wait_ms)`. Closes the wallet and the listener, asks fuegod to stop politely, waits at most `wait_ms`, then returns `{"ok":true,"node_stopped":bool}`. It never force-kills fuegod when the wait runs out: the pid file lets the next start wait for it or adopt it. A later `start` works.

## T1 (branch `feat/aod-walletd-supervisor`, continue)

Files: `rust-fuego-wallet/core/**`, `rust-fuego-wallet/fuego-sdk/fuego-ffi/**`, `rust-fuego-wallet/Cargo.*`, `lib/ffi/**`, `.claude/skills/fuego-ffi/scripts/` only if the checker needs the new functions.

1. Finish the supervisor work already in the clone: tasks 1, 2, 3, 4, 6, 7 and 8 of the first spec. Task 5 now covers fuegod's RPC and P2P ports only. `--exit-with-parent` stays for the headless wrapper.
2. Split `core` into a library and the thin `fuego_walletd` binary. The headless flags and behaviour do not change.
3. Add the four FFI functions and their Dart bindings. One process-wide runtime. The data directory comes from the caller. The default used today must remain readable, so existing `wallets/<id>/` state opens unchanged.
4. Tests: start and stop 50 times in one process with no leaked task, socket or sled lock; a panic in a handler does not end the process; `stop` returns on time with a node that ignores the polite stop; the token never appears in logs.

Gate: `cargo test --workspace` as CI runs it, and `check_ffi_bindings.py --strict`.

## T2 (branch `feat/aod-app-supervisor`, continue)

1. Remove the walletd process, its binary lookup, its restart loop, the `unified` path and `WalletdAuth`'s file and keyring storage. Start the wallet service through the FFI. The token lives in memory and goes only to loopback.
2. Keep from the earlier work: session-only fallback, port changes reaching every consumer, single instance, Swap Settings fix, `.exe` names for fuegod and xfg-swapd. The `/proc` lookup stays only if xfg-swapd still needs it.
3. If `status()` reports the service not listening, restart it with waits of 1, 2, 5, 15, 30 s, then each minute. Reopen the wallet through the existing `WalletCubit` path.
4. App exit: call `stop` with a short wait and let the window close. fuegod finishes saving by itself.
5. Mobile: on resume, call `relisten` when not listening. No child process on Android or iOS.
6. Node choice, for T4 to display:
   - `NodeChoice`: own node, automatic remote, or a named remote. Desktop defaults to own node, phones to automatic. Phones never offer own node.
   - `needsNodeQuestion`: true once for a desktop user whose saved mode is remote, and once on a phone's first run.
   - `candidates()`: each known node with reachable or not, height and response time.
   - Automatic: drop nodes on the wrong network or more than 5 blocks behind the best height, take the fastest, and move to the next when it stops answering. A named node is never replaced silently; the app reports it is down and offers automatic.
   - The host check in `switchToRemote` applies to every typed address.

Gate: CI "Analyze" job green. Tests for each `NodeChoice` rule, the one-time question, and fallback not persisted. T2 compiles against T1's bindings: merge T1's pushed branch into yours when they land.

## T3 (branch `feat/aod-lifecycle-ci`, continue)

1. Drive the packaged `libfuego_ffi` through `ctypes`, in a host process the script starts, so scenarios S1 to S6 test what ships. S3 becomes: force-kill the host app, reopen; one node runs and it was not force-killed. Add S7: stop during a slow chain load.
2. Remove `unified` and `fuego_walletd` from the app packages: build and bundle actions, signing, snap, flatpak, Android natives. Keep building `fuego_walletd` for tests. Do not delete suite source.
3. The macOS time limit and the live test, as before. Measure again after `unified` is no longer built.

## T4, after T2

- Node dialog. Phones: list of nodes with status and response time, an address field, and a ticked "Choose automatically" box that disables the list. Also reachable from Settings, and on desktop when remote is chosen. It says that the node operator sees the user's IP address and requests.
- One-time desktop question: "Run your own node on this computer?" with "Run my own node" and "Keep using a remote node".
- Status lines as in the first spec, with a visible label during a fallback.

## Not covered

- iOS suspends the app in the background, so sync runs only while it is open.
- Cross-chain swaps through xfg-swapd stay desktop only.
- Remote node traffic is plain HTTP. An operator or a network in between can read requests and can give false chain data.
