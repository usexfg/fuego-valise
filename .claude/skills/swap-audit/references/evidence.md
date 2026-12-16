# Evidence bundle

The bundle is the audit. If a reader with a clean checkout, the same toolchains
and the same public endpoints cannot reach the same verdict from these files,
the audit did not happen — no matter how good the findings read.

## Layout

```
audit-evidence/<utc-date>-<sha7>/
├── scope.md            # SHAs, versions, what is in/out
├── threat-model.md     # copy of references/threat-model.md, edited
├── invariants.md       # copy of references/invariants.md, marked PASS/FAIL/NOT-RUN
├── gates.log           # every command, exit status, output
├── pins.txt            # artifact hashes, addresses, chain ids
├── findings/
│   └── F-01-<slug>.md
└── sign-off.md
```

Nothing in the bundle may contain a secret. Overrides for RPC endpoints usually
carry an API key: record the endpoint as `https://host/***` and keep the key in
the environment only. The probe already redacts long path segments and queries.

## scope.md

```markdown
# Scope
- fuego-suite: <sha> (last audited: <sha>)
- fuego-valise: <sha>
- Binary builds: fuegod <sha>, xfg-swapd <sha>, fuego_walletd <sha>
- Toolchains: rustc <v>, flutter <v>, foundry <v> (`cast --version`), node <v>
- In scope: <files/dirs>
- Out of scope: <list, from threat-model.md or the request>
- Auditor: <name/handle>, <date>
```

Toolchain versions matter: a contract artifact is only "reproducible" against the
solidity version in `foundry.toml`, and a Flutter analysis result only against
the pinned SDK.

## pins.txt

```bash
cast --version | head -1
cast keccak 0x$(sed 's/^0x//' fuego-suite/src/SwapDaemon/Ethereum/HashedTimelock_sol_HashedTimelock.bin-runtime)
cast keccak 0x$(sed 's/^0x//' fuego-suite/src/SwapDaemon/Ethereum/PointTimelock_sol_PointTimelock.bin-runtime)
grep -A2 CANONICAL_ fuego-suite/src/SwapDaemon/Ethereum/EthRpcClient.h
python3 fuego-suite/scripts/check_registry_deployments.py --json > registry-probe.json
```

The two `cast keccak` lines must equal the two constants in `EthRpcClient.h`. If
they do not, stop: everything after this point audits code that is not deployed.

## gates.log

Record the command, the exit status and the full output. Do not pipe into
`tail`; a pipeline hides the tested command's status.

```bash
run() { echo "=== $*"; "$@"; echo "exit=$?"; }
run bash -lc 'cd fuego-suite/contracts/point-timelock && forge test -vv'
run bash -lc 'cd fuego-suite/contracts/artifacts-build && node build.js --check'
run bash -lc 'cd fuego-suite && cargo test -p fuego-sdk'
run bash -lc 'cargo test -p fuego-ffi'
run bash -lc 'CFLAGS=-DNO_AES cargo test -p fuego-ffi'
run dart run tool/gen_chains.dart --check
run flutter analyze
run flutter test test/swap_pair_drift_test.dart test/swap_pair_expansion_test.dart test/chains_registry_test.dart
```

`gates.log` is not a summary. Paste it whole; the timestamps and the warnings are
part of the evidence.

## NOT-RUN

A gate that needs something the audit cannot get (a mainnet RPC, an anvil
binary, a macOS runner, a funded account) is `NOT-RUN` with the reason and the
exact command, so the next reader can run it. Examples that are legitimate:

- `sol-validator-gate` — needs a validator and a funded keypair.
- `fuegod_wire` — needs `fuegod --testnet` running; record whether it was.
- iOS FFI symbols — needs a macOS runner.

`NOT-RUN` is honest. `PASS` without output is not.

## Reproducibility checklist

- [ ] Both repo SHAs recorded, and the diff against the last audited SHA attached.
- [ ] Toolchain versions recorded.
- [ ] Every PASS has a command and output in `gates.log`.
- [ ] Every FAIL has a finding file with a failing test or a numbered exploit.
- [ ] Every `0.0`/silent-success path either fixed or listed as residual risk.
- [ ] No secret, key, seed or preimage anywhere in the bundle.
- [ ] `sign-off.md` names who accepted the residual risks.

## Handing it to a paid firm

The bundle is what makes a human audit cheap: scope is already bounded, the
invariants are already enumerated, and the gates already run. A firm re-runs the
bundle, attacks the invariants marked PASS, and signs. Ask for a quote on that
basis — "review these 24 invariants and this evidence bundle" — not on "audit our
protocol". The difference is usually weeks of billable discovery.
