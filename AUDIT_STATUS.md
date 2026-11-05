# Audit Status — 12 Items + Cross-Cutting

Branch: `master` @ `0003d50`, submodule pin `f6e3482ba`. First pass ran against
`4e261b2`/pin `55e5b13d8`; every item below was **re-verified against `f6e3482ba`**
after the pin moved. Evidence gathered by direct code reads; see per-item refs.

| # | Item | Status | Evidence |
|---|---|---|---|
| 1 | Audit escrow code for theft/inflation paths | **FIXED (2026-11-03)** | Written threat/inflation analysis produced at `ESCROW_THREAT_ANALYSIS.md`. Key residual finding: `Currency.cpp:469-516` (`getTransactionAllInputsAmount` etc.) omitted `SwapEscrow` valuation — consensus-critical, needs a network upgrade to fix. **UPDATE 2026-11-03:** the omission is closed in-tree — `Currency::getTransactionInputAmount` now values `TransactionInputSwapEscrow` (`Currency.cpp:487-548`), covered by `SwapEscrowInputIsValuedByItsAmount` / `SwapEscrowAndKeyInputsSum` in `InputAmountOverflowTest`. M-2 Ed25519 domain check verified at `Blockchain.cpp:7164-7172`. Alias tx-extra parsing covered by `alias_extra_tag_offset_tests`. |
| 2 | CD screen `cd::apy`/`cd::market_list` | **PARTIAL (see note)** | **Corrected 2026-10-10 — original diagnosis was wrong.** `cd::*` is a Dart-side abstraction (`lib/services/fuego_rpc_service.dart:318-325` documents `cd::market_list`→`getcdoffers`, `cd::apy`→`estimate_cd_yield`), not literal RPC — so this was never "dead code," it was a missing remap. Root cause: `cd::market_list`/`sell`/`buy`/`cancel_listing`/`apy` appeared **only** in walletd's forward lists (`core/src/server.rs:65,205`), never in a handler, so they were posted verbatim (`client.post("{url}/cd::market_list")`) to a daemon with no such route. **Fixed (remap-only):** `cd::apy` now maps to the real `/estimate_cd_yield`; the four market methods were removed from both the allowlist and the forward arm so they now fail loudly instead of rendering an empty CD screen. **But there is no backend to map them to** — fuegod's 64 routes contain no `getcdoffers`/`submitcd`/`cancelcd` (only `/estimate_cd_yield`, `/getdeposits`, `/get_maturing_deposits`, `/rollover_deposit`). A CD secondary market does not exist in the daemon. **→ RE-DO ITEM 2 FOR KILN** (DIGM credit phase): the real work is designing/implementing the CD market in fuegod, not the wiring. Do NOT treat the remap as closing this item. |
| 3 | HEAT mint fee overflow | **FIXED (2026-11-01)** | `scanMintTx` now checks every sum — XFG inputs, XFG outputs, HEAT outputs and `xfgOutputs + fee` — via a local `addChecked` (`HeatMintEngine.cpp:19-25,41-76`). New `heat_mint_engine_tests` target (`tests/CMakeLists.txt`) runs 11 cases including `OutputPlusFeeOverflowRejected` and `InputSumOverflowRejected`; both are mutation-checked (reverting the checked fee add fails the first, reverting the checked input adds fails the second). |
| 4 | `m_heatSupply` overstates supply | **FIXED** | Pre-v11 CD yield mint site no longer credits supply; v11+ site credits only burn-backed portion (`heatBurnMinted`). Tx path was already correct. |
| 5 | CLI wallet HEAT send/CD create | **FIXED** | Epoch duration uses mainnet constant on mainnet; banking fee routes to Treasury; XFG fee included in HEAT send and CD create. **UPDATE 2026-11-03:** the HEAT CD deposit dispatch branch was unreachable — it sat behind the generic AMM branch that also keyed on `isV10AmmSwap`. Routed via an explicit `isV10HeatDeposit` context flag (`WalletSendTransactionContext.h`, commit `172f0866e`); HEAT deposits now reach `doSendHeatDepositV10Transaction`. |
| 6 | AMM HEAT→XFG invalid + LP unwithdrawable | **FALSE / DONE** | `Blockchain.cpp:7684` (direction 1), LP redeem via `TransactionExtraLpRemoveAuth` (`:7723`, `WalletLegacy.cpp:1046`). |
| 7a | Alias fee destination check | **FIXED** | `Blockchain.cpp:4798-4840`, stealth-key equality `4823-4824`. |
| 7b | Alias `networkId` never validates | **FIXED (2026-11-03)** | `Currency::validateNetworkId` compares the full uint64 Fuego id (`Currency.cpp:1849`); the tx-extra field and the wallet writers were `uint32_t`, truncating the genuine id. Widened to `uint64_t` and updated writers; values < 2^32 encode identically. |
| 8 | CD withdrawal decoys (7 same-amount matured) | **PARTIAL** | Maturity consensus-enforced (`Blockchain.cpp:2864`), not mainnet-only; "7" is a non-binding dynamax target, both wallets fall below 8 rings. Needs design decision. |
| 9 | Dead code | **PARTIAL** | Legacy-bond removed; COLD residue still live as zero `cold_commitments` RPC (`RpcServer.cpp:2532`); pre-v11 branches reachable by design; "legacy CD decoy class" not found. |
| 10a | `/verify_payment` served | **FIXED** | Wired through walletd handler calling SDK directly. 5 new tests. Rust 36/36. |
| 10b | Dead Dart `createDeposit` | **DONE** | Removed. |
| 10c | CD dialog hardcodes mainnet epoch | **FIXED (2026-11-01)** | Reads epochBlocks/blockTimeSec from NetworkConfig. **2026-11-01:** testnet carried the mainnet values (900 blocks / 480 s) — corrected to suite's `TESTNET_EPOCH_DURATION_BLOCKS = 10` and `DIFFICULTY_TARGET_TESTNET = 10 s` (`lib/models/network_config.dart`). The dialog and `cd_overview_screen` market rows/CD cards now share `lib/utils/duration_format.dart`, so short terms render as minutes/hours instead of flooring to "0 days"; `test/duration_format_test.dart` covers mainnet and testnet terms (10/10). |
| 10d | old `src/keystore.rs`,`src/wallet.rs` | **DONE (2026-11-01)** | Both files deleted and `mod keystore;` removed from `core/src/main.rs`; `cargo check -p rust_fuego_wallet` clean. `rust-fuego-wallet/wallet/main.rs` still declares `mod keystore;` but that directory is outside the workspace and has no source. |

Note: The audit claim is accurate — the files have been removed from the core workspace and `mod keystore;` is not present in `core/src/main.rs`.
| 10e | Seed setup documented | **PARTIAL** | Only in `AGENTS.md`; nothing user-facing. |
| 10f | Rescan from genesis on upgrade | **BY DESIGN** | `scan_version` gate forces one rescan (`wallet_service.rs:186-192`). |
| 11 | Tests / consensus tests / guardian | **PARTIAL** | gtest suite buildable (`55e5b13d8`); H-1/AMLM/treasury tests exist; no tests for networkId/alias-fee/decoy/mint-overflow; guardian not run. **UPDATE 2026-10-11 — most of the consensus suite does not build.** `core_tests` is declared with exactly one source, `TreasuryCoreTests.cpp` (202/202 passing). Sixteen other consensus files are present but **registered in no `add_executable` at all**: `IntegerOverflow`, `BlockValidation`, `TransactionValidation`, `HeatMintTest`, `FeePoolInterestCapTest`, `AmmPoolTest`, `FixedPointTest`, `TransactionTests`, `RandomOuts`, `Deposit`, `ChainSplit1`, `ChainSwitch1`, `Upgrade`, `DoubleSpend`, `RingSignature`, `Chaingen001`. None of them has its own `main` — they are header-style generators driven by `ChaingenMain.cpp`, and `ChaingenMain.cpp` is in no target either. `Phase5_AdversarialTests.cpp` is worse: its body is wrapped in three `#if 0` blocks, leaving only a trailing `int main() { return 0; }`, so it would pass while testing nothing. All arrived dead in `a36eccb5b` (a vendor-import commit) and have never compiled. **Provenance:** `ChaingenMain.cpp` and those sixteen files are the inherited upstream CryptoNote/Monero/Firo `Chaingen` harness, not Fuego-specific tests — the Fuego invariants live as gtests in `tests/UnitTests/`, which `tests/CMakeLists.txt` *does* build (that file is included from the top-level `CMakeLists.txt:463` under `DO_TESTS ON`). So the dead suite is legacy lineage rather than lost coverage, and was left in place as documented debt. **UPDATE 2026-10-11 — the branch's own consensus changes are now covered:** `asset_arithmetic_tests` (9 cases) covers `subAssetChecked`, `xfgShortOf`, the `AssetBalance.overflow` flag and `Currency::validateNetworkId32`; `alias_extra_tag_offset_tests` (4 cases) covers the alias tx-extra tag-offset parsing. Both mutation-checked against the pre-fix forms. ctest is now 50/50. Still untested: alias-fee destination, CD decoys. **2026-11-01:** `HeatMintTest.cpp` is now built by its own `heat_mint_engine_tests` target (11 cases, overflow cases mutation-checked); the other fifteen files remain unregistered. ~~`core_tests` currently reports 241/244 — the 3 failures are pre-existing LP_RESERVE persistence assertions (`TreasuryCoreTests.cpp:1286,1288,1293`), unrelated to this pass.~~ **2026-11-02 — withdrawn: that was a stale build artifact, not a failure.** `src/Treasury/VaultUtxoSet.cpp.o` had not been recompiled since the LP bound fix; `touch` + rebuild gives 246/246. The LP round-trip and the spent-state/key-image round-trip are now asserted directly (see next row). |
| 12 | README/docs stale XFG CDs + dev-fund | **DONE (2026-11-01)** | `README.md:203-210` and `docs/fuego-research.md:170` now state the 0.1% CD fee is paid in ΗΞΔŦ and credited to the Treasury ΗΞΔŦ reserve from v11 (pre-v11 to @fuegoxfg) — the old text had it donated to the dev fund in XFG. CD dialog fee caption corrected too. |
| 13 | Vault serialization + reorg path (adversarial review, 2026-11-02) | **FIXED** | Serialization itself holds: spent flags, `spentCount`, `partitionBalance` and the rebuilt key-image index all round-trip (new `testVaultSpentSurvivesSerialize`); the LP asset bound is correct. One real defect found and fixed in `847588511` — `removeAboveIndex()` erased the single shared vault key image on every reorg pop, disarming the R2-1 reject for the rest of the process. Remaining hardening, not live bugs: (g) `VaultPolicy` is dead code still containing the old bypassable `isPermitted` gate — delete it (needs owner call). **2026-11-03 — hardening round 3 (commits `4286bcf99`, `c5a37f6e9`, `94bd47537`):** (a) `vault_utxo_count` now bounded on load; (b) `vault_spent_count` recomputed from loaded records (not trusted), duplicate `globalOutputIndex` rejected; (c) block-cache version gate now fail-closed (`!= CURRENT`). Previously open this round: (d) `setSpendKey()` now rebuilds the key-image index after retargeting (`VaultUtxoSet.cpp`), with `testVaultSetSpendKeyRebuildsKeyImageIndex`; (f) `allBalances()` now saturates adds at `UINT64_MAX` like `partitionBalance`, with `testVaultAllBalancesSaturate`; (e) `selectUtxos` now tie-breaks equal amounts on `globalOutputIndex` (`src/Treasury/VaultUtxoSet.cpp`), with `testVaultSelectUtxosDeterministicTies` (mutation-checked). |

## Cross-cutting

- **Sub-address "Gain" not achieved** — current scheme uses the *master* view key (`fuego_crypto::derive_subaddress_keys`), so sub-addresses remain linkable; Monero-style design (own prefix, per-output tx pubkey, payment-proof changes) unimplemented. **DECISION: accepted limitation.** Sub-addresses are linkable if someone links them. We don't compare to Monero. Documented as limitation.
- **Walletd token check — absent.** Only localhost Host-header gate (`core/src/server.rs:701`) + loopback bind = DNS-rebinding protection, not auth. Any local process can send; on Android any network app can. Priority blocker.
  - **UPDATE 2026-10-10: RESOLVED.** Bearer-token auth now ships in walletd (`0462637`): token read from an `--auth-token-file` (never argv), presented as `Authorization: Bearer`, loopback-only on the Dart side so it can't leak to a remote seed node. Adversarial review of that change found and fixed one further leak — `status_handler` returned address+balance unauthenticated while every sibling route 401'd — now covered by `wallet_data_handlers_are_all_token_gated` (negative-control verified).
- **iOS** — plan exists (`docs/IOS_WALLETD_FFI_SCOPE.md`); none built.
- **Unlisted CRITICAL — treasury vault key publicly derivable (`483b8b97f`).** The old "DECISION: skip, synthetic on purpose" note here was wrong: suite's own audit withdrew that reclassification (`docs/SECURITY_AUDIT_FINDINGS.md` R2-1 — "the earlier false-positive reclassification was incorrect; `isPermitted` was never defensive; it was the only gate, and it was bypassable"). Fixed at the pin by rejecting **any** transaction naming a vault key image (`Blockchain.cpp:6281-6305`); vault spends are internal-only through `spendUtxos`. **2026-11-02:** that reject was not total — `VaultUtxoSet::removeAboveIndex` deleted the shared synthetic key image on every reorg pop, so `isVaultKeyImage()` returned false for the rest of the process and the gate silently stopped firing. Fixed in `847588511` (rebuild instead of erase) plus `testVaultReorgKeepsKeyImageGate`, which fails on the old path.
- **Full-suite state (2026-11-04):** 57 ctest tests, 2 failures — `test_sol_e2e` and `test_xmr_live_e2e` (pre-existing, require external args). **`test_orderbook_auction` failing (2026-11-03)** at `testFeeSplitFlipsAtV12` (`OrderbookAuctionTest.cpp:327/330`) — strict split assertions unsatisfiable on the tiny 2 HEAT fixture fee (v11 CD share floored to 0; v12 landed at a 1/1 tie). **Fixed (2026-11-04)** via `fix(tests): size orderbook fee-split fixture past integer flooring` (suite commit `6a39fe24e`): crossing scaled to a single 250 XFG taker fill → 5 HEAT fee, splits floor strictly positive on both versions. Pure test-fixture fix; auction sources and fee constants untouched. All other targeted suites remain green after the vault hardening round 3.

## Audit-integrity caveat (2026-10-10)

This document had **no adversarial review** before this pass; it was self-produced and single-perspective. Two problems found:

1. **Some rows are stale.** Row 7b claims `networkId` "never validates," but the current pin has `validateNetworkId32` (`Blockchain.cpp:4837`) comparing against the low 32 bits, with a comment rejecting the absent-field grandfather case. Rows 3, 4, 8, 9 still cite line numbers from the older `55e5b13d8` pin while the header claims verification against `f6e3482ba` — re-verify those before acting.
2. **Row 2's diagnosis was wrong** (see corrected row above). The failure mode was a missing remap plus a non-existent backend, not dead code.

Bottom line: 6 and 7a done; 4, 5, 8, 9, 11 partial; 7b now fixed at the pin (row stale); 2 needs re-do for Kiln; rest not done. R2-1's CRITICAL status is stale in this doc — it was fixed at the pin, and the reorg bypass of that fix is now closed (`847588511`). What actually matters here: **item 2's missing CD market (needs Kiln/DIGM credit phase)**.

Bottom line: 6 and 7a done; 4, 5, 7b, 8, 9, 11 partial; rest not done. 7b is the sharpest small bug.

---

# Codex overlap map (checked 2026-10-09)

`/Users/aejt/xfgo` and this repo's `fuego-suite/` are **the same repo**, both at `f6e3482ba`.
Codex runs in `xfgo`, so all its work lands on this pin.

## Codex in-flight (do not duplicate)

| Worktree | Branch / state | Scope |
|---|---|---|
| `v11-swap-fees` | detached @ `f6e3482ba`, **clean — port not started** | V11 atomic-swap fee accounting. Plan: `/private/tmp/xfgo-v11-fee-hardening-20261009.md` |
| `atomic-swap-fees` | `codex/atomic-swap-fee-accounting` @ `000a69dc6`, 5 unmerged + 40 dirty | Prior fee source, based on old `524454dd43cc`. **Must not be merged wholesale** — see guardian provenance finding. Doc: `docs/ATOMIC_SWAP_FEE_ACCOUNTING.md` |
| `treasury-vault-auth` | `codex/treasury-vault-auth`, 1 unmerged, clean | The R2-1 CRITICAL vault-custody fix |
| `hearth-lp-redemption`, `v11-hearth-spend`, `v11-hearth-wallet` | 36–49 commits **behind** master, 0 ahead | Already-merged leftovers; nothing to recover |
| `pr65-*` | merged | PR 65 |

Guardian checkpoints, all **"_In progress._" — no findings concluded, nothing landed**:
`/private/tmp/v11-guardian-vault.md`, `v11-guardian-encoding.md`, `atomic-fee-rollback-security.md`.

## Overlap with this list

- **Item 1 (escrow theft/inflation audit) — OVERLAPS.** Codex is restructuring the
  swap-escrow output type (`ITransaction.h` `OutputType`, `TransactionUtils.cpp`,
  `SwapFeeAccounting.*`, `SwapTxBuilder.cpp`) and has three guardian passes open on it.
  Do not start a parallel escrow audit; add to that workstream instead.
- **Unlisted CRITICAL (treasury vault key) — ALREADY OWNED** by
  `codex/treasury-vault-auth` + the vault guardian pass.
- **Items 2, 3, 4, 5, 7b, 8, 9, 10, 12 — NO OVERLAP. Safe to take.**

## Verified: no branch already fixed my items

Checked `master`, `codex/treasury-vault-auth`, `security/audit-fixes-2026-10`,
`resolve/pr68`, `codex/atomic-swap-fee-accounting` for each signature:

| Symbol | All 5 branches |
|---|---|
| `cd::` endpoints in `src/Rpc/RpcServer.cpp` | 0 — item 2 still open everywhere |
| `cold_commitments` in `RpcServer.cpp` | 1 — item 9 residue still present everywhere |
| `validateNetworkId` call in `Blockchain.cpp` | 1 — item 7b unfixed everywhere |
| `TESTNET_EPOCH_DURATION_BLOCKS` in `WalletTransactionSender.cpp` | 1 — item 5 unfixed everywhere |

## Landed since the first pass (do not re-audit)

- Suite: `5f356369b` authenticated fail-closed swap execution · `74dd62de1` swap test
  suite registered with ctest · CoinGecko price source + bounded poll worker.
- Wallet: `d71dfaf` retargeted the two stale commitment tx hashes to owner-bound and gated
  the vectors against C++ in CI · `98c0110` desktop CI green · `e3813a7` authenticated
  swap execution gates · `44c7b30`/`6417b5b` canonical string swap amounts.

