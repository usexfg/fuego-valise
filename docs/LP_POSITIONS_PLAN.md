# LP deposits as standard-size positions

Checked 2026-12-30 against suite `claude/v11-pq-package` at `c2026ead`.
Spec: `docs/plans/2026-12-22-positions-and-pq-signatures.md` on that branch.

## Status: designed, not built

Only step 1 is in the tree: SLH-DSA signatures (`external/slhdsa-c`, `src/crypto/PositionSignature.cpp`). No consensus rule, node or wallet uses them. LP deposits still carry an exact share count.

## What it does and does not hide

| | Today | Positions at v11 | Positions with hidden withdrawals |
|---|---|---|---|
| Owner address | hidden | hidden | hidden |
| Coins that funded the deposit | ring of 8 | ring of 8 | ring of 8 |
| Deposit size | exact, unique | 1 or 3 times a power of ten | same |
| Which deposit a withdrawal closes | visible unless others have the same share count | **always visible** | hidden among deposits of its size |

Standard sizes alone do not hide a withdrawal at v11. The claim names its deposit by design. The link goes away only with the proof system of spec section 7, of which nothing exists and which needs an outside audit.

## Decision for the owner

- **A. Positions, as decided on 2026-12-22.** Post-quantum ownership and room for hidden withdrawals. Every withdrawal is linked to its deposit until those exist.
- **B. Keep rings, and let blocks accept only 1 or 3 times a power of ten shares.** Far less work. Withdrawals hide among 8 deposits of the same size as soon as 8 exist. Not post-quantum, and LP moves to positions in a later fork.

B gives liquidity providers more privacy at v11. A avoids a second change of format. B changes consensus as well, so either one has to be in before the fork height is final.

## Work for A in suite

| # | Work | Done when |
|---|---|---|
| 1 | First stable slhdsa-c release, or an outside review of the pinned commit | review on file |
| 2 | Commitment, tag set, claim input `0xa` in parsing, consensus, pool, template, cache, push and pop | one tag twice is refused in a block, across blocks, in the pool and across a reorg |
| 3 | LP positions, then limit orders. Remove the old LP output and withdrawal field | reserves, positions and notes balance at every height |
| 4 | Fee floor for claims, from the measured 0.9 to 1.9 ms per check | a claim flood costs at least as much per millisecond as ring spends |
| 5 | Both suite wallets: open, find after restore, claim, random delays | restore from seed finds every open position and no other |
| 6 | 26-word seed as default | only after this app can restore it |

Mainnet ring rules apply in every test, and each rule is proven by breaking it. The testnet is reset; its LP outputs do not migrate.

## Work in this app, after suite step 3

1. SDK: commitment, claim input and SLH-DSA signing, checked against byte vectors from suite's C++.
2. walletd: split a deposit into standard sizes, one transaction each, random delays. The queue has to survive a restart, and the user can stop it.
3. walletd: find positions on rescan. Claim whole positions; a partial withdrawal claims some of them.
4. Add screen: number of transactions, total fee, time until done, and the amount left undeposited.
5. Withdraw screen: choose among whole positions.
6. Replace the privacy lines. Under A the withdraw line has to say that anyone can see which deposit it closes, with no exception.
7. Restore from the 26-word seed.

One deposit becomes about two transactions per digit of its share count, so the split needs a smallest size worth its fee.
