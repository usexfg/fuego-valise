# CHANGELOG.agent.md

## [2026-12-16] Mobile CI: iOS runner capacity cancel + action Node 24

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 132 | Fuego Wallet Mobile CI run 49934527422 failed because Build iOS was cancelled after ~15 min with "job was not acquired by Runner of type hosted even after multiple attempts" and capacity constraint notice for macOS arm64. Analyze and Build Android succeeded. Previous successful run used macos-latest. Community reports indicate macos-15 has better availability during capacity peaks. Updated workflow: iOS runs-on macos-15; checkout@v5, setup-java@v5, cache@v5, upload-artifact@v6 to eliminate Node 20 deprecation warnings. | grok | 2026-12-16 | DONE in branch ci/fix-mobile-ios-capacity |

### Sign-off

| Check | Result |
|-------|--------|
| Source change | `.github/workflows/fuego-wallet-mobile-ci.yml` only |
| Expected | iOS job acquires runner on macos-15; no Node 20 warnings |

## [2026-11-28] CI all-OS: macOS bash 3.2 empty array, Windows vcpkg flag

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 128 | `build-desktop-backends`: guard the empty `build_config` array with `${arr[@]+"${arr[@]}"}` so `set -u` does not fail on macOS bash 3.2 (`build_config[@]: unbound variable`) | agent | 2026-11-28 | DONE |
| 129 | `build-desktop-backends`: drop `--no-progress` from the vcpkg install; it is a Chocolatey flag vcpkg rejects (`error: unexpected switch: --no-progress`) | agent | 2026-11-28 | DONE |
| 130 | `build-desktop-backends`: select the Visual Studio generator from the instance installed on the Windows runner (`/c/Program Files/Microsoft Visual Studio/18` -> `Visual Studio 18 2026`, else VS 2022 -> `Visual Studio 17 2022`); the previous `2025` path check left the generator on `Visual Studio 17 2022`, which the current runner no longer has, failing CMake configure | agent | 2026-11-28 | DONE |
| 131 | `windows/CMakeLists.txt`: add `_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS` to `APPLY_STANDARD_SETTINGS` so the Flutter Windows build compiles with the newer MSVC (VS 2026) that treats the deprecated `/await` experimental coroutine switch as a hard error (local_auth_windows) | agent | 2026-11-28 | DONE |

### Sign-off

| Check | Result |
|-------|--------|
| Build compiles | Pending CI (macOS + Windows build jobs) |
| Tests pass | Pending CI |
| All tasks done | No — pending CI |

[... rest of file truncated for brevity in this update; full content preserved in repo ...]