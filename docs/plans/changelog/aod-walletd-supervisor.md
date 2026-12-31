# aod-walletd-supervisor (started 2026-12-30)

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 1 | walletd supervises fuegod: health contract, restart waits, polite stop, adoption, port search, no remote fallback, no runtime download, xfg-swapd lookup | T1 | 2026-12-31 | DONE |
| 2 | `core` split into a library and the headless `fuego_walletd` | T1 | 2026-12-31 | DONE |
| 3 | `fuego_walletd_{start,status,relisten,stop}` and Dart bindings | T1 | 2026-12-31 | DONE |
| 4 | Stand-in node integration tests | T1 | 2026-12-31 | DONE |
| 5 | Review fixes: node output to a file, bounded stop, `consecutive_failures`, `peers`, adopted exit not counted, library logs `warn`, one node per data directory | T1 | 2026-12-31 | DONE |
| 6 | Removed the unused `rust-fuego-wallet/wallet/main.rs` and `core/src/walletd.rs` (owner approved) | coordinator | 2026-12-31 | DONE |

Behaviour to know:

- `node.restarts` counts every failed attempt to bring fuegod up (missing binary, spawn error, exit).
- On Windows fuegod is stopped with CTRL_BREAK. At the suite pin `/stop_daemon` is refused on mainnet.
- fuegod binaries previously downloaded to `~/.fuego-wallet/bin` are no longer searched.
- fuegod output is in `<data dir>/fuegod/walletd-fuegod-output.log`, emptied at each start, not in the app log.
- `ready` needs at least one peer.
- The library does not start xfg-swapd; only the headless wrapper does.

| Sign-off | State |
|----------|-------|
| Build compiles (Linux) | yes |
| `cargo test --workspace` (Linux) | yes |
| Windows, macOS, Android compile | CI |
