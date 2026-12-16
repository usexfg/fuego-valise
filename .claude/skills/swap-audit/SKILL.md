---
name: swap-audit
description: Evidence-first security audit for the Fuego atomic-swap surface — fuego-suite (xfg-swapd, fuegod, HashedTimelock/PointTimelock, Solana program), the Valise wallet and its Rust SDK. Use when asked for an audit or security review, "is this safe to ship", a pre-mainnet or release gate, a threat model, a severity call on a finding, or a reproducible evidence bundle that a third party can re-check, even if the user never says "audit".
---

# swap-audit

A paid audit is mostly three things: a **scope memo**, a **reproducible evidence
bundle**, and a **named risk owner**. The first two are work, not judgement, and
this skill produces them at the same standard. The third is a signature, and
this skill leaves a place to put it.

The audit *is* the invariant list in `references/invariants.md`. A review that
lists findings without stating what must stay true cannot say whether the
protocol is safe; it can only say which lines looked odd.

## Deliverables

Every run produces a directory `audit-evidence/<utc-date>-<sha7>/` with, in this
order:

| # | File | Contents |
|---|---|---|
| 1 | `scope.md` | Commit SHAs of both repos, binaries built, what is in and out |
| 2 | `threat-model.md` | From `references/threat-model.md`, edited for this change |
| 3 | `invariants.md` | From `references/invariants.md`, each marked PASS/FAIL/NOT-RUN with evidence |
| 4 | `gates.log` | Every gate command, its exit status, its output |
| 5 | `findings/` | One file per finding, `F-<n>-<slug>.md` (format below) |
| 6 | `sign-off.md` | Release recommendation, residual risk, open questions |

A gate that was not run is `NOT-RUN` **with the reason**. Never `PASS`. A finding
whose exploit path cannot be written down is `INFO`, not `HIGH`.

## Phases and gates

### P0 · Scope

Write down what changed and what an attacker gains. Diff both repos against the
last audited commit, not against `master`.

```bash
git -C fuego-suite log --oneline <last-audited>..HEAD
git log --oneline <last-audited>..HEAD
git -C fuego-suite diff --stat <last-audited>..HEAD -- src/SwapDaemon contracts
git diff --stat <last-audited>..HEAD -- lib rust-fuego-wallet
```

Gate P0: an explicit list of invariants (by number) this change can break. If
the list is empty, the review is not needed; say so and stop.

### P1 · Determinism

The pinned contract code must be rebuildable byte-for-byte, or the audit is of
code that is not deployed.

```bash
# suite: committed runtime artifact == fresh pinned build, hashes == EthRpcClient.h pins
cd fuego-suite/contracts/artifacts-build && npm ci --no-audit --no-fund && node build.js --check
cast keccak 0x$(cat ../../src/SwapDaemon/Ethereum/HashedTimelock_sol_HashedTimelock.bin-runtime | sed 's/^0x//')
```

Gate P1: the hash equals `CANONICAL_HTLC_REGISTRY_CODE_HASH` /
`CANONICAL_PTLC_REGISTRY_CODE_HASH`, and `scripts/check_registry_deployments.py`
reports what is actually on-chain per chain. A `MISMATCH` verdict is a stop.

### P2 · Invariants

Walk `references/invariants.md` and, for each invariant this change touches,
write the check that proves it and run it. Prefer an executable check over a
paragraph: a `forge test`, a Rust test, a Dart test, a `cast` one-liner against
anvil, or a fuzz/invariant run.

```bash
cd fuego-suite/contracts/point-timelock && forge test -vv
forge test --match-test invariant_ --fuzz-runs 5000
cd fuego-suite && cargo test -p fuego-sdk --test fuegod_wire -- --ignored   # needs fuegod --testnet
```

Gate P2: every invariant the change touches is PASS with a command a reader can
re-run, or FAIL with a finding.

### P3 · Adversarial pass

Read the change as the attacker in `references/threat-model.md`, in this order:
keys, then money, then liveness, then metadata.

- **Keys:** can any path sign without user intent, reuse a nonce, sign for the
  wrong chain id, or move a secret off the owner-only file?
- **Money:** can two paths settle one lock? Can an amount, fee or timelock be
  negative, zero, truncated or overflowed? Is the preimage ever revealed before
  the counterparty lock is confirmed?
- **Liveness:** can a hostile or merely dead public RPC strand funds past a
  timelock? What does the user see when it does?
- **Metadata:** does a failure path log a key, a preimage or a seed?

Gate P3: at least one "what if this peer lies" question answered per new network
call, and every answer either cites a check or becomes a finding.

### P4 · Evidence

Assemble the bundle per `references/evidence.md`: hashes, shas, toolchain
versions, logs. A reader with a clean checkout must be able to reach the same
verdict without talking to you.

### P5 · Sign-off

`sign-off.md` states: ship / ship-with-conditions / do-not-ship, the residual
risks accepted, who accepted them, and the invariants left `NOT-RUN` with the
reason. "No known issues" is not a conclusion; it is an absence of evidence and
must be labelled as one.

## Severity

Severity is set by the invariant broken, not by how clever the bug is.

| Severity | Test |
|---|---|
| **Critical** | Loss of user funds, or a key/preimage disclosure, reachable by a remote peer or an untrusted RPC with no user mistake. |
| **High** | Funds locked or lost only through a realistic user action or a specific network condition; or a break of an invariant that the README promises. |
| **Medium** | Funds at risk only with a compromised dependency/provider, or a gate that silently reports success when it did not run. |
| **Low** | Wrong display, misleading copy, or a failure that is loud and recoverable. |
| **Info** | Hardening, dead code, or a test that does not test what its name says. |

A silent-success path — "unreachable" rendered as `0.0`, a probe that exits `0`
on a dead RPC — is never below **Medium**: it removes the operator's ability to
detect a real incident.

## Finding format

```markdown
# F-<n> · <one-line claim>

- Severity: High
- Invariant: #7 (registry code hash must equal the pin)
- Where: fuego-suite/src/SwapDaemon/Ethereum/EthRpcClient.cpp:412
- Reachable by: any peer offering this pair

## Claim
What is false, stated so it can be disproved.

## Exploit
Numbered steps from a clean install. Include the exact call or UI action.

## Evidence
Command + output, or a test that fails on the vulnerable commit and passes on
the fix. Paste the output; do not describe it.

## Fix
The smallest change that restores the invariant, and the test that keeps it.

## Residual risk
What the fix does not cover.
```

## Running it here

| Surface | Gate |
|---|---|
| Contracts | `forge test` in `contracts/point-timelock`; artifact pin check above |
| EVM transport | `test_evm_anvil_gate` against anvil (CI job `evm-anvil-gate`) |
| Registry deployments | `python3 scripts/check_registry_deployments.py --require-all` (suite; daily + dispatch) |
| Daemon wire format | `fuego-sdk/tests/fuegod_wire.rs` against `fuegod --testnet` |
| Rust SDK / FFI | `cargo test -p fuego-ffi` and again with `CFLAGS=-DNO_AES` |
| Wallet | `flutter analyze`, `flutter test`, `dart run tool/gen_chains.dart --check` |
| CryptoNight | CN v0/v2 vectors, `fuego_pow_meets_mainnet_difficulty`, portable path |

## What this cannot do

Say this in the sign-off, not in a footnote:

- It is not independent. The same authors wrote the code and the review.
- It is not a warranty, and it is not insurance. If a third party's funds are in
  scope, or a regulator or exchange wants a named firm's letter, buy that letter
  — the evidence bundle here is what you hand the firm so it costs days, not
  weeks.
- It has no fuzzing budget of its own beyond what the gates run. Time-boxed
  fuzzing (`--fuzz-runs 5000`, a night of `forge` invariants) is worth more than
  another read-through; schedule it as a gate, not as polish.
- It cannot see novel cryptographic breaks. The CryptoNote/HEAT/commitment code
  needs a cryptographer, not a checklist.
