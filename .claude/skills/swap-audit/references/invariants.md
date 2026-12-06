# Invariants — what must stay true

Each invariant is a claim about the system, not a code location. Mark every one
`PASS` (with the command that shows it), `FAIL` (with a finding) or `NOT-RUN`
(with the reason). The audit's conclusion is the count of FAILs, not a feeling.

## Swap settlement (highest value)

**#1 One settlement per lock.** For every HashedTimelock/PointTimelock lock,
exactly one of `claim` and `refund` can succeed; a second call of either reverts.
*Prove:* `forge test` in `contracts/point-timelock` (claim-then-refund,
refund-then-claim, claim-twice), plus the same on anvil through
`test_evm_anvil_gate`.

**#2 Amount equality.** The amount locked on each leg equals the quoted amount;
no path truncates, floors to zero, or rounds in the user's disfavour without
saying so. Decimal handling uses the catalog's per-pair `decimals`, never XFG's 7.
*Prove:* `test/swap_pair_expansion_test.dart` + the daemon-side amount check;
diff `decimals` in `SwapPairCatalog.h` against `lib/models/chain_info.dart`.

**#3 Timelock ordering.** The counterparty leg expires strictly before the local
leg, with a margin larger than the chain's worst-case confirmation time; each
timelock is within the pair's `minMs..maxMs`.
*Prove:* read the timelock computation in the daemon, then construct the worst
case (counterparty leg claimed in the last block before expiry) and show the
local leg still has time to claim or refund.

**#4 Preimage confidentiality until the counterparty lock is confirmed.** The
preimage is generated locally, never sent, and only revealed by the claim
transaction after the peer's lock is confirmed on-chain.
*Prove:* trace every place the preimage enters a request body, log, or state
export. Grep the daemon's HTTP/RPC payloads and the wallet's debug log.

**#5 Refund is unilateral.** A refund needs only the local chain and the local
key: no counterparty, no RPC for the other leg, no price feed.
*Prove:* stop every other chain client, restart `xfg-swapd`, and refund.

**#6 No swap without a verified registry.** An EVM pair is executable only when
the registry address on that chain has code whose keccak-256 equals the pin in
`EthRpcClient.h`; a chain with a different address is fine only if its own pin is
recorded.
*Prove:* `python3 scripts/check_registry_deployments.py --chain <key>` (suite);
`MISMATCH` must be a `FAIL`, `UNREACHABLE` must never be reported as deployed.

## Keys and signatures

**#7 Local signing only.** No private key, seed, WIF or keypair is ever placed in
a request to any RPC, price feed or daemon HTTP endpoint.
*Prove:* grep `swap_config.json` (must contain no `private_key`, `*_wif`,
`sol_keypair`, `xfg_secret_key`), then capture the process's outbound requests
and read them.

**#8 Chain identity on every signature.** Every signed EVM transaction carries
the catalog chain id; an endpoint answering a different chain id is refused
before its data is used.
*Prove:* `lib/services/evm_rpc_pool.dart` (`_acceptChainId`), plus a test that
points a pool at an anvil with a different chain id and expects
`EvmRpcUnavailable`.

**#9 No fabricated balance.** A failed read is reported as unknown, never as
`0.0`, in any surface that claims to show a balance.
*Prove:* `probeNativeBalance` returns `ok: false` with a note;
`Erc20Service._ethCall` retries the whole endpoint list before failing. Find
every `catch` that returns `0.0` and justify it.

**#10 Secret hygiene at rest.** The swap keystore is owner-only (0600), written
atomically, and the runtime config is deleted after the daemon reads it.
*Prove:* `SwapConfigService._writeOwnerOnlyFile` + `_requireOwnerOnly`; inspect
the file mode after a save.

## Wallet state

**#11 One catalog, three mirrors.** `SwapPairCatalog.h` (suite) ↔ `SwapPairSdk`,
`chains.yaml` (`tier: swap`), `ChainInfo` (wallet) agree on every wire id,
ticker, asset, chain id and decimals.
*Prove:* `dart run tool/gen_chains.dart --check` plus
`flutter test test/swap_pair_drift_test.dart test/swap_pair_expansion_test.dart
test/chains_registry_test.dart`.

**#12 Ticker ≠ pair.** `ChainInfo` is never keyed by the daemon's `pairName`
(`ZKSYNC`, `OPTIMISM`, `KMD_SPV`); a lookup by pair string resolves through
`SwapChain.pairTicker`.
*Prove:* grep for `ChainInfo` lookups that take a daemon-provided string.

**#13 Sub-address scheme.** Spend key `D = B + Hs("Sublime" || a || major ||
minor)·G`, view key = master `A`; legacy sub-addresses are never reissued and
are swept, not spent as new.
*Prove:* `fuego_crypto::derive_subaddress_keys` vectors,
`tests/commitment_owner_bound_vectors.rs`, and the receive screen's legacy path.

**#14 Owner-bound commitment outputs.** `P = derive_public_key(D, i, B)`;
nothing derives a commitment output key from a hash that a view-key holder can
compute.
*Prove:* `commitment_owner_bound_vectors.rs`; confirm no
`fuego_commit_key` remains.

## Daemon and network

**#15 Executability is conjunctive.** A pair can start only when catalog support
is ACTIVE/ADAPTER **and** `SwapOfferRelay::isExecutablePair` admits it **and** the
chain client is ready **and** a live quote validates.
*Prove:* attempt a swap on each of the four failure modes and confirm a distinct
refusal, not a silent success.

**#16 Unpriced means refused.** A pair with no verified price feed (GLEEC today)
cannot create a swap; it reports `UNPRICED`.
*Prove:* `getswapprice` for the pair + a `submitswap` attempt.

**#17 Monotonic swap state.** No transition frees the same funds twice; a state
machine step is written once and replays idempotently after a crash.
*Prove:* kill `xfg-swapd` between each state transition and restart; the trade
must resume or fail closed, never double-settle.

**#18 Atomic scan state.** The scanned block hash and height are written in one
batch, so a crash between blocks cannot leave the height ahead of the hash.
*Prove:* README's claim in AGENTS.md; check the sled batch in walletd, then
truncate and rescan.

**#19 SPV quorum.** BTC/LTC/BCH SPV uses ≥3 distinct servers from different
operators with a checkpoint, and requires ≥2 agreeing answers for a header or
transaction.
*Prove:* `SwapConfigService.utxoSpvDefaults` + `_addUtxoSpv` validation; stop one
server and confirm the swap still works, stop two and confirm it refuses.

**#20 Point-lock transport.** SOL (and BTC/LTC/BCH) point-lock swaps pass the
transport gate before being offered as executable; a pair that has not passed it
is GATED, not merely untested.
*Prove:* CI jobs `sol-validator-gate`, `utxo-regtest-gate`; and the catalog's
support column.

## Build and supply chain

**#21 Reproducible contract identity.** The committed runtime artifact rebuilds
byte-for-byte from the pinned source, and its keccak-256 is the pin used by the
daemon and by the deployment probe.
*Prove:* `node build.js --check` in `contracts/artifacts-build`; `cast keccak`
of both `.bin-runtime` files.

**#22 Deterministic deployment.** The canonical address is
`CREATE2(0x4e59b44847b379578588920ca78fbf26c0b4956c, salt, keccak(initcode))`;
`eth_getCode` at that address equals the runtime artifact on every catalog chain.
*Prove:* `scripts/check_registry_deployments.py` (daily); zkStack chains
excluded unless they carry an explicit address + pin.

**#23 No downgrade on the wire.** Daemon ↔ SDK wire formats round-trip against a
real `fuegod` built from the pinned submodule.
*Prove:* `fuego-sdk/tests/fuegod_wire.rs` with `FUEGOD_RPC_URL`.

**#24 Portable crypto paths agree.** CryptoNight (and any other consensus hash)
produces identical output on AES-NI, ARM crypto and the portable path.
*Prove:* `CFLAGS=-DNO_AES cargo test -p fuego-ffi`, plus
`fuego_pow_meets_mainnet_difficulty`.
