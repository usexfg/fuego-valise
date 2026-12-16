# Threat model — Fuego atomic swaps

Edit this file for the change under review; do not invent a new one. A threat
that is not listed here is either out of scope on purpose or missing from the
audit.

## Assets

| Asset | Whose | Loss means |
|---|---|---|
| XFG balance, HEAT/LP/CD outputs | user | theft or permanent lock |
| Counterparty-chain coins held in a swap (BTC/LTC/BCH/ETH-family/SOL) | user | theft or permanent lock |
| Spend keys, seeds, vault passphrase | user | total loss, silent |
| Swap preimage | the swap | the counterparty claims both legs |
| Swap state (trades, swaps db) | user | wrong refund, double settle |
| Registry deployment identity | protocol | a hostile contract receives user funds |

## Trust boundaries

```
 user device ── (1) ──> fuego_walletd (loopback JSON-RPC)
      │                        │
      │ (2)                    └── (3) ──> fuegod / xfg-swapd
      │                                          │
      └── (4) ──> public EVM RPC  <──────────────┘
      └── (5) ──> Electrum servers (BTC/LTC/BCH)
      └── (6) ──> Solana RPC (loopback today)
```

| # | Boundary | Trusted? | Because |
|---|---|---|---|
| 1 | Dart ↔ `fuego_walletd` | yes, if loopback-only and `Host`-checked | it holds the vault and signs; another local process can reach it, so this is a real boundary, not an internal call |
| 2 | Dart ↔ vault/FFI | yes | in-process, but a wrong typedef or a freed pointer is memory corruption |
| 3 | `xfg-swapd` ↔ `fuegod` | yes | same operator, separate DBs; a desync is a correctness bug, not theft |
| 4 | **public EVM RPC** | **no** | anyone can be the endpoint; it can lie, censor, reorder, or serve another chain |
| 5 | **Electrum servers** | **no** | quorum of ≥2 of ≥3 distinct hosts plus a checkpoint is the only reason SPV is usable |
| 6 | Solana RPC | currently loopback only | the daemon refuses a non-loopback host; treat that as a temporary gate, not a design |

## Adversaries, in order of likelihood

**A1 · Dead or rate-limited public endpoint.** Not an attacker, but the most
common failure. Effect today: balance reads fold to `0.0`, a swap reports "not
ready", a user believes an empty wallet. Mitigation: endpoint lists with
failover (`kChainRpcLists`, `EvmRpcPool`), `probeNativeBalance` reports unknown
instead of zero, cooldown so a dead provider costs one timeout. Residual: the
daemon still gets one URL per chain from `xfg-swapd`'s config and cannot fail
over on its own.

**A2 · Malicious RPC.** Serves old state, hides a lock, reports a claim as
pending. It cannot forge a signature or change a chain id, and with chain-id
verification it cannot answer for another chain. It can waste a timelock window.
Mitigation: local signing, chain-id check, two-provider agreement for
swap-critical reads, refund path that only needs the local chain. Residual: no
two-provider agreement implemented in the daemon yet — a single endpoint is a
trust assumption and must be written down as one.

**A3 · Malicious counterparty.** Locks late, locks less, never claims, reveals
the preimage early, or tries to claim both legs. Mitigation: hashlock equality,
amount equality, timelock ordering (counterparty leg expires first), preimage
released only after the counterparty lock is confirmed, one-shot claim/refund in
the contract. These are the invariants (#1–#6) and they are where a bug is worth
the most.

**A4 · Reorg / finality.** A claim seen on an L2 that reorgs out, or a refund
broadcast against a chain that reorgs. Mitigation: `confirmBlocks` per chain
before treating a leg as settled. Residual: `confirmBlocks` is advisory data in
`chains.yaml`; nothing forces the UI to wait that long on every path.

**A5 · Hostile registry.** An address that looks like HashedTimelock but pays
someone else. Mitigation: deterministic CREATE2 address plus a code-hash pin
checked on-chain; `MISMATCH` fails the probe and readiness refuses the chain.
Residual: zkStack chains (zkSync, Abstract) do not reproduce the canonical
address, so they need an explicit per-chain address and pin.

**A6 · Compromised CI or a moved pin.** A build that produces different
bytecode, or a submodule bump that changes consensus code. Mitigation: artifact
rebuild check, `--check` drift gates, submodule pin PRs, registry probe on a
schedule. Residual: a maintainer who re-pins and re-deploys in one commit is
trusted by construction.

**A7 · Local attacker.** Another process on the machine reaching `walletd`, or
reading the keystore. Mitigation: loopback binding, `Host` header check,
0600 keystore, secrets stripped from `swap_config.json`. Residual: no token auth
on `walletd` yet (see `docs/IOS_WALLETD_FFI_SCOPE.md` step 1).

## Out of scope unless the request says otherwise

- Mining-pool Stratum transport, HEAT/CD economic parameters.
- The web build (`web/`) and anything that cannot hold a key.
- Browser extension, F-Droid packaging, update signing.
- Third-party SaaS the user configured (an RPC provider's own uptime).
