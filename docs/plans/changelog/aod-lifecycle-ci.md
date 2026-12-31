# aod-lifecycle-ci (started 2026-12-30)

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 1 | `scripts/smoke_daemon_lifecycle.py`: S1 to S8 against the packaged `libfuego_ffi`, run by CI on Linux, macOS and Windows | T3 | 2026-12-31 | DONE, CI proof open |
| 2 | App packages ship no `fuego_walletd` or `unified` | T3 | 2026-12-31 | DONE |
| 3 | Suite binaries cached by pin; brew no longer upgrades tools; macOS limit 60 min; live test fails on missing binaries when required | T3 | 2026-12-31 | DONE, timing open |

Behaviour to know:

- The app on this branch still starts `fuego_walletd`, which the packages no longer carry. It needs `feat/aod-app-supervisor` before release.
- macOS ships for Apple silicon only: CI builds on `macos-26`, the app sets `ARCHS = arm64`, and CI checks the shipped binaries with `lipo`.
- Windows packages now carry the DLLs built beside fuegod and xfg-swapd.
- `AGENTS.md` still describes the old bundle layout.

| Sign-off | State |
|----------|-------|
| Smoke test on Linux, real fuegod at the pin | pass |
| Mutants S1, S2, S3, S5, S7 each fail | yes (Linux) |
| Flutter analyze, format, test | CI |
| Windows, macOS | CI |
