# AGENTS.md — Fuego Wallet Architecture Reference

## Swap Architecture (Dual-Mode)

The Fuego swap system uses **two daemons** that serve different purposes:

### fuegod (port 18180)
- Main CryptoNote blockchain node
- Has an **embedded SwapDaemon** for XFG-side operations (escrow, ring signatures, state machine)
- RPC endpoints: `/getswapoffers`, `/getswapprice`, `/getswaptrades`, `/submitswap`, `/cancelswap`, `/requestswap`, `/initiate`, `/accept`, `/processswap`, `/refundswap`, `/getactiveswaps`, `/listswaps`, `/getswapstatus`
- Does NOT configure counterparty chain clients (BTC, ETH, SOL, etc.)
- Used by: Dart wallet tabs 1-3 (Orderbook, Trade, Trades)

### xfg-swapd (port 18902)
- Standalone swap daemon for cross-chain atomic swaps
- Has its own JSON-RPC HTTP server on port 18902, status server on 18900, P2P on 18901
- Configurable via `--swap-config` JSON with chain RPC endpoints and signer keys
- Reports every catalog pair with `protocol`/`configured`/`ready`/`readinessError`; the Cross-Chain tab lists chains from that report
- Connects to fuegod as an RPC client for Fuego chain operations
- Used by: Dart wallet Cross-Chain tab
- Built from: `src/SwapDaemon/` in the fuego C++ repo

### Why Both Are Needed
- Fuegod handles Fuego-side escrow and ring signatures only
- xfg-swapd handles actual cross-chain lock/claim/refund on BTC, ETH, SOL, etc.
- They use **separate databases** (fuegod: `<configFolder>/swaps`, xfg-swapd: `~/.xfg-swapd`)

## Swap Chains

Source of truth: suite `src/SwapDaemon/SwapPairCatalog.h`, an append-only X-macro table of
46 wire ids (25 ACTIVE, 17 ADAPTER, 4 STAGED). The suite derives its bounds, divisors and
name parsing from it. The wallet mirrors it in three places, locked together by
`test/swap_pair_drift_test.dart`, `test/swap_pair_expansion_test.dart` and
`test/chains_registry_test.dart`:
- `SwapPairSdk` (wire id → wallet ticker → `ChainTypeSdk` → `EvmChainKey`)
- `chains.yaml` `tier: swap` (EVM chains `SwapConfigService` writes into `evm_chains`)
- `ChainInfo` (ticker-keyed display metadata; `swapableChains` derives from `SwapPairSdk`)

A pair can start a swap only when all four hold:
1. Its catalog support is not STAGED.
2. `SwapOfferRelay::isExecutablePair` admits it.
3. Its chain client is ready: signer, matching chain id, and a deployed HTLC registry (EVM)
   or program (SOL) **on that chain**.
4. The live price quote allows it (`validateNewSwapRate`).

| Pairs (wire id) | Status |
|---|---|
| ETH 1, ARB 4, BASE 5, BNB 7, POLY 11, RHC 13, AVAX 14, CRO 15, BOB 16, UNI 18, XPL 19, PLS 23, MON 25, OP 26 | EVM, dedicated client (ACTIVE): executable once configured |
| LINEA 29, ZKS 30, HYPER 31, INK 32, RSK 33, GNO 34, FLR 35, KAIA 36, SCR 37, ABS 38, PLUME 39, SONEIUM 40, DOMA 41, BEAM 42, MOVR 43, SEI 45 | EVM, generic adapter via `evm_chains` (ADAPTER): executable once configured |
| SOL 0 | executable once configured (local RPC at 127.0.0.1 and a deployed program) |
| GLEEC 12, PEAQ 44 | blocked by gate 4: no verified price feed id, so quotes fail closed |
| XMR 2, BCH 3, KMD 6, DCR 8, BTC 9, LTC 10, DOGE 20, DASH 21, ZEC 22 | blocked by gates 2 and 3: SPV clients cannot submit locks and full-node modes lack independent claim discovery (`isReadyForNewSwap()` is false) |
| SIA 17, ZANO 24, TON 27, DOT 28 | STAGED |
| TEMPO | not in the catalog: no native coin, and `HashedTimelock.lock()` escrows only native value |

### Swap-chain rules
- The daemon's `pairName` is the catalog symbol (`ZKSYNC`, `OPTIMISM`, `KMD_SPV`), not the
  wallet ticker. `SwapInfo.pairName` and `SwapChain.pairTicker` resolve by wire id; never key
  `ChainInfo` by the daemon string (a decimals miss falls back to XFG's 7).
- 14 pairs settle in ETH. `SwapChain.ticker` is that asset; `pairTicker` names the chain.
- Each EVM pair needs its own HashedTimelock deployment. `SwapConfigService` refuses an EVM
  chain without a registry address, and readiness probes the registry's on-chain code.
- The fuegod orderbook queries `getswapoffers` once per `SwapPairSdk` value.
- `SwapPairSdk.fromId` falls back to ETH for an unknown id (offer parsing); `tryFromId`
  returns null.

### Known Issues
- `swap_config.example.json`'s flat EVM fields (`eth_host`, `eth_wif`, `rh_host`, …) are names
  `ChainClientConfig.cpp` never reads (it reads `eth_rpc_host`, `eth_priv_key`, `rh_rpc_host`).
  Its `evm_chains` block is the correct template.
- `src/SwapDaemon/CLV/` is a fully-written `EthChainClient` subclass with no catalog id, config
  field, registration, or CMake entry — an orphan adapter.
- `SwapOfferRelay::getSeedRate` (fuegod `getswapprice`) returns 0 for every pair above 6, and its
  cases are labelled for a different id order (case 0 says XMR; id 0 is SOL). Display only: the
  swap path prices from live feeds.

## Dart Wallet Backend Architecture

### Backend Startup (main.dart + NodeConnection)
- `NodeConnection` is the single source of truth for local vs remote mode
- Platform defaults: **desktop → local**, **mobile → remote** (override via prefs or `FUEGO_USE_LOCAL_NODE`)
- `DaemonManager.startAll(ChainTarget)` runs `fuego_walletd -P <port> serve --await-wallet --no-swapd --stop-with-parent --auth-token-file <file>` and restarts it whenever it ends (`SupervisedProcess`). `unified` is bundled but not launched.
  - **Local**: `--local`. walletd starts, restarts and stops fuegod itself (`core/src/fuegod.rs`). Never start a second fuegod.
  - **Remote**: `--daemon-host --daemon-port`, and one `--fallback-node host:port` per other seed. A node the user typed in gets no fallbacks. There is no silent change from local to remote.
- walletd picks the node (`core/src/node_link.rs`): it leaves one that fails twice or whose last block is over 2 hours old, and returns to the chosen one once that works. It never leaves a local node.
- The app sends chain questions to walletd, never to the node. `node_call` in `core/src/server.rs` is the list of methods walletd passes on. A refusal from the node is an error, not a result.
- `/health` is the only status source. `node`: `state` (`starting`, `syncing`, `ready`, `unreachable`, `wrongNetwork`), `height`, `targetHeight`, `peers`, `failure`, and with the token `address`, `isFallback`. `wallet`: null while none is open. `DaemonEventBus` polls it for the status bar, Settings and reconnects; `WalletCubit.pollStatus` reads it, reopens the vault in a restarted walletd and re-reads the balance on a new block.
- Every loopback call needs `WalletdAuth.headersForHost`. `/scan_balance` without it answers 401, which kept the balance from ever loading.
- The app sends neither token nor seed until walletd has printed `walletd holds its port`. Another program can hold the port before that.
- `freePortOfOldDaemon` ends a daemon left by an earlier run, by program name, and reports any other program on the port.
- xfg-swapd is started by `DaemonManager` from `swap_config.runtime.json`, which Swap Settings writes and Stop deletes. It runs only with the built-in node, because it takes the node's word that an escrow is mined.
- Testnet wallet state is in `<data dir>/testnet/`. Android passes `--data-dir`.
- Live check: `FUEGO_LIVE_BUNDLE=<dir with fuego_walletd, fuegod, xfg-swapd> XDG_DATA_HOME=<empty dir> LD_LIBRARY_PATH=rust-fuego-wallet/target/debug flutter test test/daemon_stack_live_test.dart`. It mines, kills each daemon and switches nodes on testnet ports. Run it after any change to startup, `/health` or tokens.

### Binary Naming
- GUI frontend: `fuego-wallet` (dash)
- Rust backend: `fuego_walletd` (underscore)
- Fuegod daemon: `fuegod`
- Swap daemon: `xfg-swapd`

### Port Layout
| Port | Service |
|------|---------|
| 18180 (testnet 28280) | fuegod daemon RPC |
| 18189 (testnet 28289) | fuego_walletd HTTP proxy (Dart connects here) |
| 10808 (testnet 20808) | fuegod P2P; walletd passes it, because fuegod takes 10808 even with `--testnet` |
| 18900 | xfg-swapd status server |
| 18901 | xfg-swapd P2P |
| 18902 | xfg-swapd JSON-RPC (Dart Cross-Chain tab connects here) |

## Rust SDK (fuego-sdk)

Located at: `rust-fuego-wallet/fuego-sdk/fuego-sdk/src/`

- `types.rs`: SwapPair enum (12 pairs; nothing outside `types.rs` uses it), SwapOffer, SwapPrice, SwapTrade, SwapStatus
- `chain/mod.rs`: ChainType enum (13 chains including Fuego), ChainSpv trait
- `chain/bitcoin.rs`: Bitcoin-family SPV adapter (BTC, LTC, BCH, KMD, DCR)
- `chain/evm.rs`: EVM chain adapter (ETH, ARB, BASE, BNB, POLYGON)
- `chain/btc_rpc.rs`: Bitcoin JSON-RPC client
- `chain/evm_rpc.rs`: Ethereum JSON-RPC client

### ChainType Methods
- `is_bitcoin_family()`: BitcoinCash, Komodo, Decred, Bitcoin, Litecoin
- `is_evm()`: Ethereum, Arbitrum, Base, Bnb, Polygon
- `from_symbol()`: Accepts "BSC" as alias for Bnb, "POLYGON"/"POLY" for Polygon

## CI / Build

- Flutter: 3.44.4
- CI: ubuntu-22.04 (glibc 2.35)
- macOS app bundle: `fuego-valise.app`
- Rust backend binary: `fuego_walletd`
- Default remote daemon: `207.244.247.64:18180`. It and the other seeds in `NetworkConfig` were not seen serving public RPC; fuegod binds RPC to 127.0.0.1 unless started with `--rpc-bind-ip 0.0.0.0 --restricted-rpc`.

## fuego-suite submodule

- `fuego-suite/` is a git submodule of `usexfg/fuego-suite`, tracking `master`, pinned to one commit. Clone with `--recurse-submodules`. Locally it replaces the old gitignored `xfgo/` checkout.
- `fuego-ffi/build.rs` compiles CryptoNight (`slow-hash.c` etc.) directly from `fuego-suite/src/crypto`. There is no vendored copy. `cargo test -p fuego-ffi` checks it against canonical CN v0/v2 vectors.
- Desktop CI builds `fuegod`/`xfg-swapd`/`unified` from the pinned submodule (`submodules: recursive`), not from a fresh clone of suite master.
- suite's `src/CMakeLists.txt` adds `-march=native` to Crypto when `CI`/`GITHUB_*` is set at configure time. Every suite build in CI configures with `env -u CI -u GITHUB_ACTIONS -u GITHUB_REF -u GITHUB_RUN_ID`; otherwise released daemons SIGILL on CPUs older than the runner.
- Dependabot (`gitsubmodule` ecosystem) opens a PR whenever suite master moves. Merging that PR is how the pin moves.
- The Rust SDK is a Rust reimplementation of suite's C++ wire formats, not shared source. The submodule does not keep it in sync; only the fuegod wire-format CI job catches drift.
- Wire-format check (CI job `fuegod-wire-check`): builds `fuegod` from the pin, runs it isolated with `--testnet` (ungates RPC on an unsynced node), and round-trips `fuego-sdk/tests/fuegod_wire.rs`. Locally: start fuegod the same way, then `FUEGOD_RPC_URL=http://127.0.0.1:28180 cargo test -p fuego-sdk --test fuegod_wire -- --ignored`.
- Desktop build + bundling lives only in `.github/actions/build-desktop-backends` and `.github/actions/bundle-desktop-backends`; CI and every desktop release workflow (macOS, App Store, flatpak, snap) use them. Bundle layout: `fuego_walletd`, `fuegod`, `xfg-swapd`, `unified` next to the executable (`Contents/MacOS` on macOS); `libfuego_ffi` in `Contents/Frameworks` (macOS) or `lib/` (Linux). `scripts/sign-macos-app.sh` signs the result.
- `libfuego_ffi.dylib` is built, never committed (`macos/Runner/libfuego_ffi.dylib` is gitignored). `scripts/build-and-run.sh` builds it for local macOS builds.
- Linux release packages build on ubuntu-22.04: snap `core22` is 22.04 and `--destructive-mode` requires the host to match. Suite links Boost statically, so the daemons only need OpenSSL 3, libstdc++ and glibc at runtime.
- iOS cannot spawn `fuego_walletd`; iOS release workflows do not build it. Without it iOS has no scanning, balance or sends. `docs/IOS_WALLETD_FFI_SCOPE.md` is the plan: walletd's server runs in-process, started through `fuego-ffi`.
- iOS links the FFI statically: Runner's `OTHER_LDFLAGS` force-load `rust-fuego-wallet/target/<triple>/release/libfuego_ffi.a` (`aarch64-apple-ios` device, `aarch64-apple-ios-sim` / `x86_64-apple-ios` simulator) `-Xlinker -export_dynamic` stops dead-code stripping from dropping them (nothing native calls them; Dart looks them up at runtime), and `STRIP_STYLE = non-global` keeps them through symbol stripping, for `DynamicLibrary.process()`. The Runner build phase "Build fuego-ffi" (`scripts/build-ios-ffi.sh`) builds the slice for the SDK/arch Xcode is targeting, so a clean `flutter build ios` needs only Rust (`rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios`).
- Linux ships one binary, `fuego-valise` (`BINARY_NAME` in `linux/CMakeLists.txt`; "Fuego Valise" is only the display name); `linux/xfg-wallet.desktop` execs it. The CI artifact is the raw bundle (no inner tarball) plus `scripts/install-fuego-valise.sh`, which restores the executable bits artifact zips drop and installs the desktop entry and icon.

## Network selection

- Mainnet/testnet: `FUEGO_TESTNET` env wins at launch, else the choice saved by Settings → Network (`node_network` pref). `NodeConnection.switchNetwork()` retargets ports/seeds, persists, and reconnects at runtime; `useTestnet` in `main.dart` follows it.
- Chain clients (`daemon`, `hearthClient`) and `DexCubit` follow every reconnect through `NodeConnection.addListener`.

## walletd wallet (vault seed)

- walletd starts with no wallet (`--await-wallet`). After unlock, `WalletCubit` sends the vault seed with JSON-RPC `open_wallet` (loopback only). On any vault lock, `close_wallet` runs through `FuegoVaultService.addLockListener`. Wallet methods return `-32001 no wallet open` in between.
- State lives per wallet in `<walletd data dir>/wallets/<id>/wallet_state.sled`. `<id>` is 8 bytes of Keccak("fuego-walletd-id" || B || A). The db stores its wallet id and refuses another wallet's seed.
- `/scan_balance` answers only if the posted keys are the open wallet's (409 otherwise). The GUI reopens on 409 and never falls back to walletd `getBalance`.
- Before this, walletd used its own random `master_seed.bin`. Balance, sends and sub-addresses were for that key, not the vault. If the file exists, walletd syncs it as the legacy wallet (`get_legacy_wallet`, `sweep_legacy_wallet`: 50 outputs per tx). The receive screen offers the sweep. The file is never deleted.
- Headless use (no `--await-wallet`) keeps the old behaviour: `--seed` or `master_seed.bin`, state in the data-dir root.
- Sync writes the block hash and the scan state in one atomic sled batch, and re-scanning a block is idempotent. Before this, a quit mid-batch left the stored hash ahead of the stored height, and the blocks in between were never scanned.
- The app replaces a running walletd that lacks `wallet_status` (older build).

## Sub-addresses

- They follow fuego-suite's scheme (`src/crypto/subaddress.cpp`, ported to Rust as `fuego_crypto::derive_subaddress_keys`):
  - The spend key is `D = B + H_s("Sublime" || a || major || minor)·G`.
  - The view key is the master `A`.
  - The prefix is the same as a main address, so senders need no changes.
- `fuego_walletd` owns them: JSON-RPC `create_subaddress`, `get_subaddresses`, `register_legacy_subaddresses`, `sweep_legacy_subaddresses`.
  - The scanner underives each output with the one master derivation and looks the result up in a spend-key table that runs 50 past the highest sub-address used.
- They are linkable: every sub-address carries the master view key.
- Pre-scheme "sub-addresses" (vault keypairs n and n+1) are `legacy` in `SubaddressStore`.
  - Legacy sub-address 1's spend key is the main view key.
  - Walletd rescans once when they are registered, and the receive screen offers to sweep them.

## Commitment output keys (HEAT, LP, swap receipts, CDs)

- Owner-bound only: `P = derive_public_key(D, i, B)`, the same derivation as key outputs, with `B_sub` for a sub-address. Only `b` (or `b_sub`) gives the spend scalar `derive_secret_key(D, i, b)`.
- The legacy form (`keyScalar = Hs("fuego_commit_key" || cn_fast_hash(D || i_LE32))`) is removed. The sender and any view-key holder could spend it. No commitment outputs exist on-network, so there is nothing to preserve.
- `BuildCommitmentDestination` carries the owner's `spend_pub` and `view_pub`. Creation always uses the owner-bound form. There is no gate.
- The scanner matches owner-bound only (underive, spend-key table for primary and sub-addresses, then `x·G == P`). Pre-suite-scheme legacy accounts remain under their own view-key derivation for ordinary key outputs.
- No HEAT, Hearth, CD or atomic-swap transaction has been made on the network yet.
- `fuego-sdk/tests/commitment_owner_bound_vectors.rs` holds byte-for-byte vectors from keyderiv's C++:
  - primary and sub-addresses (0,1) and (0,7);
  - indices 0, 1, 127, 128 and 1,000,000.
- Not compatible with `"fuego_commit_v2"` (suite `a0abbbeb`, valise `0b84fb5` on `claude/valise-sdk-suite-sync-9u8mdk`). Do not merge commitment-key code from those.

## Transaction keys and fees

- Every SDK builder takes the sender's **view secret**: r = Hs(viewSecret || inputsHash), as in suite's `generateDeterministicTransactionKeys`.
  - Builders used to take the view public key. Then anyone holding the sender's address could recompute r.
  - `get_tx_proof` tries the secret seed first, then the public seed, for transactions sent before the fix.
- suite's `pushBlock` (v10+) conserves HEAT and LP exactly in every transaction except declared conversions (mint, Hearth swap, LP add/remove, limit orders). Only XFG leaves as the fee.
  - The mempool checks only the combined sum, so a HEAT-paid fee is accepted there and then invalidates the block.
  - walletd's HEAT send pays its fee in XFG through `build_commitment_spend_xfg_fee_transaction`. CD create, claim and rollover still take the fee out of HEAT, which v12 settlement refuses. They must move to the XFG fee before CDs open.
  - Fees are XFG only. Settlement refuses a HEAT-paid fee, and a visible fee asset would reveal the transaction type. No shielded pool is planned for v12, so do not design around one.
- CD terms are DEPOSIT_MIN_TERM..=DEPOSIT_MAX_TERM (6 to 72 epochs). suite has no auto-roll (disabled until v13). 8 HEAT is the minimum amount.
- Open in suite (keyderiv Part 2, not started):
  - Commitment rings mix terms of one amount, and `classifyInputAsset` uses the first ring member.
  - `fee_summary` pays the combined-asset fee to the miner as XFG.
- walletd refuses to start without `--auth-token-file` and answers 401 to calls without that token. Without it `/health` gives only the node's state.

## V11 package wire format

- Source: suite branch `claude/v11-pq-package`. `fuego-sdk` writes only this form: HEAT, LP, pool and CD outputs are tag `0x8` with a signature-scheme byte (1 = Ed25519). A node without the package, the pinned submodule included, refuses them, so this code cannot be released before the pin moves.
- `fuego-sdk/src/notes.rs` holds the note tables and fee rules. XFG key outputs and HEAT outputs are notes (1 or 3 times a power of ten); LP shares, pool escrow and CD terms keep exact amounts.
- XFG moves in steps of 0.0001 and HEAT in steps of 0.01. walletd refuses anything finer. HEAT below the smallest note leaves an order withdrawal through extra tag `0x10`; XFG below it joins the fee.
- Fee: `max(8000, 1000 per output)` atoms. The builders settle change and fee together, so the fee passed to them is a floor.
- `SendRules::at` switches ordinary sends to notes 180 blocks before the mainnet fork (testnet: always). Hearth transactions always use notes.
- A mint makes 16 notes or more, favouring the amounts the chain has least of. HEAT notes above 10 open one at a time, once the node returns 64 spendable outputs of the size below (`wallet_service/heat_notes.rs`). A payment that would need over 200 notes of the largest open size uses larger ones.
- Not implemented: holding a HEAT send until its amounts have 32 mature notes from 8 transactions. No RPC reports the transaction count.
- LP and limit-order outputs change again when suite wires its positions (`docs/LP_POSITIONS_PLAN.md`). CDs do not exist before v12; their code only compiles against this format.
- Reply fields renamed in the package (`treasury_*` to `auntpol_*`, `swf_*` to `pwr_*`, `epoch_swap_fees` to `epoch_auntpol_fees`) are read under both names.

## walletd coin selection and sync

- Every ring has 8 decoys (`RING_MIXIN`). Testnet alone honours a smaller request, and from v11 consensus refuses it there too once the amount has enough outputs.
- LP withdrawal is the exception: it uses up to 8 decoys and accepts none. Consensus asks for no more members than the exact share count has outputs, so a lone position can be withdrawn with a ring of 1, which hides nothing about which deposit it was.
- Selection passes over outputs whose amount fewer than 8 others share and uses other outputs. If nothing else covers the payment, the error names the amounts.
- HEAT selection takes the largest notes first, so that a send joins few of them.
- Ordinary sends carry a janus base from the first block that accepts it (`takes_janus_base`).
- The scan covers miner transactions and records unlock times. Global index 0 is valid; `UNKNOWN_GLOBAL_INDEX` marks a missing one.
- `wallet_service/reorg.rs` keeps up to 4 checkpoints, 50 blocks or more apart. If the node no longer has the last scanned block, the wallet returns to the newest checkpoint it does have, or rescans from genesis. Sends mined in replaced blocks are pending again.
- `getBalance` reports `unlockedHeatBalance`, `lockedHeatBalance` and `lpShares`. The app shows a missing one as unread, never as zero.

## Hearth figures from a remote node

- `wallet_service/cross_check.rs`: with a remote node, walletd also asks the check nodes (suite's SEED_NODES on the RPC port, or `--check-node host:port`, repeatable) and uses the highest answer. Consensus lets a transaction take less than it earns and refuses more, so one honest node is enough.
- Nodes whose last block is over 2 hours old, or that missed V11, are ignored. The wallet's own node never counts as a check. A local node asks nobody.
- `estimate_mint_heat`, `estimate_add_liq`, `estimate_swap` and `estimate_remove_liq` return `amount`, `otherNodes` and `singleNode`. `mint_heat` needs `min_heat` and `add_liq` needs `min_shares`.
- When no other node answers, `mint_heat`, `add_liq`, `swap` and `remove_liq` refuse unless `accept_single_node` is true. The app sends it only after showing the warning.
- Not covered: RPC is plain HTTP, so whoever controls the network path can fake every node. No one has checked that the seed nodes serve public RPC.

## CryptoNight / keys

- `fuego-ffi/build.rs` compiles suite's `slow-hash.c` with two fixes to the portable path, which every Android ABI uses:
  - the variant-2 light shuffle store offsets, which gave the wrong Fuego PoW;
  - an unaligned `VARIANT1_INIT64` load.
  It also defines `FORCE_USE_HEAP`. The fixes are skipped automatically once suite carries `fuego-ffi/patches/slow-hash-portable.patch`.
- `Keypair::from_secret` stores the scalar reduced mod l. Unreduced secrets fail `sc_check`, so scanning and spending failed for about 15 of 16 wallets. Walletd rescans once when its stored `scan_version` is older.

## OKOC baseline (mandatory)

Every AI agent working in this repository MUST use the `okoc` skill. Load it FIRST, before any other skill, tool call, plan, or source edit.

- Source: https://github.com/usexfg/fyrcraft/tree/main/skills/okoc
- Install: `cp -R fyrcraft/skills/okoc ~/.agents/skills/`
- Self-contained: the context-pruning dependency, `007` security skill, Karpathy guardrails, and `ai-md` are bundled in `skills/okoc/references/`.
- If `okoc` is unavailable, stop and install it. Do not make changes without it.

### Branch and PR rule

Any pull request targeting `master` (or `main` where that is the repository default) and any direct commit to that branch requires OKOC compliance. A change is not landable unless the agent has:

1. Loaded `okoc` first and `recursive-context-pruning-token-budgeting` second.
2. Passed GATE-1: explicit approval for security patches, data migrations, irreversible changes, or production deploys.
3. Passed GATE-2: created or updated `CHANGELOG.agent.md` for every source-code change, before claiming it complete.
4. Passed GATE-3: stated assumptions for non-trivial or ambiguous work.
5. Passed GATE-4: verified the result with a check that can fail, and reported the command and actual output.

PR descriptions and commit sign-offs must name the agent/model and state that OKOC gates were applied. OKOC rules for surgical scope, minimum-viable code, security boundaries, no unauthorized deletion, and no push without permission remain in force.
