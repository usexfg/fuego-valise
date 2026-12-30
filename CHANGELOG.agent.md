# CHANGELOG.agent.md

## [2026-12-30] Connection, sync and daemon supervision

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| CONN-1 | The app asked walletd for the balance without the access token and got 401, so the balance never loaded. Balance and Hearth calls now send it. | claude | 2026-12-30 | DONE |
| CONN-2 | walletd restarts fuegod when it dies, stops it cleanly, ends one left by a killed walletd and reports why it is down. It gave a failed local node up for a remote one without saying so before. fuegod gets its own testnet P2P port; it collided with mainnet's. | claude | 2026-12-30 | DONE |
| CONN-3 | walletd follows its node, moves to a backup seed when it fails or falls 2 hours behind, and returns. The app's own seed probing is removed. | claude | 2026-12-30 | DONE |
| CONN-4 | About 25 node methods were all sent to `/estimate_cd_yield`, and "not found" replies were passed on as results. Each method now has its own address and a refusal is an error. | claude | 2026-12-30 | DONE |
| CONN-5 | The app restarts walletd and xfg-swapd, replaces old ones on their ports, names a foreign program on a port, and reopens the vault in a restarted walletd. walletd ends when the app does, even by a crash. | claude | 2026-12-30 | DONE |
| CONN-6 | xfg-swapd starts with the app once set up. Swap Settings really starts and stops it and shows its error. It refuses remote nodes. | claude | 2026-12-30 | DONE |
| CONN-7 | The status bar and Settings show the real node, sync and swap state. A Settings dialog that only claimed to save a daemon address is removed. | claude | 2026-12-30 | DONE |
| CONN-8 | Mainnet and testnet scan state shared one folder; testnet has its own. Android release builds had no internet permission and no data folder. | claude | 2026-12-30 | DONE |
| CONN-9 | Token and seed are withheld until walletd reports that it holds its port. | claude | 2026-12-30 | DONE |
| CONN-10 | Adding and withdrawing liquidity show what is public about it. `docs/LP_POSITIONS_PLAN.md` records what suite has and lacks. | claude | 2026-12-30 | DONE |

| Check | Result |
|-------|--------|
| `flutter analyze` | 0 errors / 0 warnings |
| `flutter test` | 274/274 passed |
| `cargo test --workspace` | 0 failed; 108 in walletd; 3 `fuegod_wire` tests ignored, not run |
| Live test, real daemons on testnet (Linux) | 5/5: mined coins reach the wallet; fuegod, walletd and xfg-swapd come back after SIGKILL; old walletd replaced; foreign port holder named; node failover and return |
| Mutation check | 14 deliberate breaks. 3 survived at first: one line was redundant and is removed, two tests were sharpened |
| Guardian review | 4 findings, fixed: token or seed could reach another program on walletd's port; xfg-swapd trusted a remote node on escrows; debug binary paths in release builds; node address in the status open to callers without a token. No open finding |
| Sign-off | claude |

Not run: Android, macOS, Windows, mainnet sync, and any public seed node. `trading_chart_test` "a pinch zooms" fails when run alone by name; it did before and uses a fixed pointer id.

## [2026-12-29] Wallet speaks the V11 package format

Built against suite `claude/v11-pq-package` at `a07c9a0`. The submodule pin is unchanged, so this must not merge before the pin holds the package: a node without it refuses these transactions.

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| V11-1 | HEAT, LP and pool outputs use the package's note output (tag `0x8` with a scheme byte). Kinds the wallet cannot own are skipped in place, so output positions and global indices stay right. Byte vectors come from the package's own C++ serializer, and its parser accepts what the SDK builds. | claude | 2026-12-29 | DONE |
| V11-2 | XFG and HEAT amounts are paid in notes. Every builder settles change and fee together: 1000 atoms per output, 8000 at least. Ordinary sends switch 180 blocks before the mainnet fork. | claude | 2026-12-29 | DONE |
| V11-3 | Mints make at least 16 notes and favour amounts the chain lacks. HEAT notes above 10 open one size at a time. | claude | 2026-12-30 | DONE |
| V11-4 | Swaps, liquidity and mint declare whole notes. Their estimates and the app's figures are rounded the same way. HEAT finer than 0.01 is refused before the PIN. | claude | 2026-12-30 | DONE |
| V11-5 | Liquidity can be added and withdrawn on mainnet without 8 equal LP outputs (replaces HEARTH-6d): the V11 ring rule accepts a lone output. Such a withdrawal shows which deposit it spends. | claude | 2026-12-30 | DONE |
| V11-6 | An order withdrawal gives HEAT below the smallest note to the reserve through extra tag `0x10`. | claude | 2026-12-30 | DONE |
| V11-7 | HEAT sends take the largest notes first. A 3.05 HEAT send joined about 35 notes before. | claude | 2026-12-30 | DONE |
| V11-8 | The app shows Hearth, mint and HEAT send fees as "from 0.0008 XFG", keeps 0.03 XFG back on Max, labels a HEAT sale's proceeds "before fee", and reads renamed node fields under both names. walletd forwards `/get_auntpol_info`. | claude | 2026-12-30 | DONE |

| Check | Result |
|-------|--------|
| `flutter analyze` | 0 errors / 0 warnings |
| `dart format` (changed files) | clean |
| `flutter test` | 244/244 passed |
| `cargo test --workspace` | 213 passed, 1 failed (`a_configured_token_gates_every_call`, failing since `6a81abe`), 3 ignored; those 3 (`fuegod_wire`) pass against the V11 node |
| Mutation check | 14 deliberate breaks, each fails a test. Two survived at first and got tests |
| Private testnet, V11 package node | mined: two mints, XFG send, HEAT send, swaps both ways, liquidity add, withdrawal of the only LP output (ring of 1), sell order placed, filled, cancelled and withdrawn. 24,477,909 atoms of HEAT proceeds paid 24,400,000 and left 77,909 through tag `0x10` |
| Guardian review | 1 finding, fixed: builder totals could wrap on absurd amounts from a node. No open finding |
| Sign-off | claude |

Open: holding a HEAT send until its amounts are well mixed needs a node RPC that does not exist. LP and limit-order outputs change again when suite wires its positions. A remote node can overstate how many HEAT notes exist and so open larger notes early; that costs privacy, not funds.

## [2026-12-28] walletd sends privately, spends everything it owns and shows it

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| WALLET-1 | Ordinary sends, sweeps, atomic-swap locks, HEAT sends and all CD transactions seeded their transaction key with the view public key, so anyone holding the sender's address could recompute it and test every output against known addresses. No funds could be taken. The full fix was written on 2026-10-03 (`ddb7d12`) but `2dd9c67` ported only the SDK half. They now use the view secret, which has its own type, so the public key no longer compiles there. Transactions already sent stay linkable. | claude | 2026-12-28 | DONE |
| WALLET-1a | `get_tx_proof` failed for every stored transaction: it rejected the signatures after the prefix, looked for the wrong key, and signed the prefix hash where suite verifies the transaction hash. Transactions sent under the old seed are provable too. | claude | 2026-12-28 | DONE |
| WALLET-2 | Every walletd ring now has 8 decoys. Ordinary sends, sweeps, HEAT sends and CD transactions defaulted to 4 and the atomic-swap lock used none, all below what a mainnet mempool accepts. A caller asking for fewer than 8 gets 8 on mainnet. | claude | 2026-12-28 | DONE |
| WALLET-2a | HEAT sends took the network fee out of HEAT, which settlement refuses, and paid the recipient in one output of the exact amount, which nobody else shares and so could not be spent on mainnet. They now pay in bills, HEAT in equals HEAT out, and the 0.0008 fee is XFG; the send screen shows and checks it that way. | claude | 2026-12-28 | DONE |
| WALLET-2b | A HEAT amount that is not a whole number of bills folded its remainder into the largest bill, as suite's wallets do, which made that whole bill unspendable on mainnet. The remainder is now an output of its own, and spends use bills first. The remainder itself (under 0.1 HEAT) still has no decoys. | claude | 2026-12-28 | DONE |
| WALLET-3 | Ordinary sends, sweeps and swap locks carried no janus base tag, so every mainnet mempool would have refused them from block 1,111,832 on. They now carry it once the next block is past V11 (1,111,111) and not before, when it is refused. | claude | 2026-12-28 | DONE |
| WALLET-4 | walletd scans the miner transaction of every block, so mined coins show up. It never looked at them before. The block parser is checked against testnet blocks and a merge-mined layout serialized by suite; a block it cannot read is logged and its other transactions are still scanned. | claude | 2026-12-28 | DONE |
| WALLET-4a | The first XFG output of each amount (global index 0) can be spent. 0 doubled as "index not known yet", so such outputs were skipped forever. | claude | 2026-12-28 | DONE |
| WALLET-4b | Outputs with an unlock time (mined coins for 60 blocks on mainnet, own swap locks) are reported as immature and not picked for a send until fuegod would accept them. Wallets rescan once from genesis (`SCAN_VERSION` 3). | claude | 2026-12-28 | DONE |
| WALLET-5 | walletd's `getBalance` reports spendable HEAT, locked HEAT and LP shares, and the home screen, portfolio sheet, Hearth pool bar and withdraw dialog show them. Before, the fields were missing and the app printed 0 as if it had been read. LP shares no longer count as HEAT or as certificates. A figure walletd does not report is shown as unread, never as zero. | claude | 2026-12-28 | DONE |
| WALLET-5a | XFG in a transaction that is not mined yet, and immature XFG, count in the total but not as spendable. | claude | 2026-12-28 | DONE |
| WALLET-6 | One output whose amount fewer than 8 others share no longer blocks a payment. XFG and HEAT selection pass over it and use other outputs, and name the amounts if nothing else covers the payment. Found on testnet: mined coins contain such amounts and selection starts with the small ones. | claude | 2026-12-28 | DONE |
| WALLET-6a | Two inputs of the same amount got the same 8 decoys, so the two rings differed only in the real outputs and named them. Each input now gets its own draw. The newest decoy was also always the one dropped, which made the real output look newest; the one dropped is now random. | claude | 2026-12-28 | DONE |
| WALLET-6b | A sweep moves what it can and counts the outputs it had to leave behind as remaining. | claude | 2026-12-29 | DONE |
| WALLET-7 | walletd survives a chain reorganisation. It used to scan the replacement blocks on top of the old state, so coins from replaced blocks stayed in the balance, coins spent in them stayed gone, and one stale output index made every later send fail. It now returns to a checkpoint the node still knows, at most a few hundred blocks back, and sends mined in replaced blocks are pending again. Found when the test node lost its newest block in a crash; the same wallet recovered with this fix. | claude | 2026-12-29 | DONE |
| WALLET-7a | A node that serves absurd amounts can no longer make the XFG, HEAT or LP totals wrap around. | claude | 2026-12-29 | DONE |
| WALLET-8 | A remote node that lies about the pool or the HEAT price can no longer cost the user money on its own. walletd asks the suite seed nodes as well (`--check-node host:port` replaces the list) and uses the highest answer: consensus refuses a figure that is too high and accepts one that is too low. It covers mint, LP add, swaps and LP removal. If no other node answers, the send is refused until the user agrees to rely on one node. A local node is not cross-checked. | claude | 2026-12-29 | DONE |
| WALLET-8a | `mint_heat` needs `min_heat` and `add_liq` needs `min_shares`, taken from the new `estimate_mint_heat` and `estimate_add_liq`. `estimate_swap` and `estimate_remove_liq` do the same for swaps and withdrawals. The confirm steps show the figure and how many nodes checked it. | claude | 2026-12-29 | DONE |
| WALLET-8b | Minting from the app never worked: it called `heat_mint`, which walletd does not have, and showed 1 HEAT per XFG. It now calls `mint_heat` with the exact amount, shows the real figure and the real 0.0008 XFG fee, and waits 2 minutes so that a sent mint is not reported as failed. A crash after the PIN dialog closed is fixed. | claude | 2026-12-29 | DONE |
| WALLET-9 | AGENTS.md no longer says HEAT-paid fees wait for a v12 shielded pool. That pool is dropped; fees are XFG only. Documentation only. | claude | 2026-12-29 | DONE |

| Check | Result |
|-------|--------|
| `flutter analyze` | 0 errors / 0 warnings |
| `dart format --set-exit-if-changed` (changed files) | clean |
| `flutter test` | 241/241 passed |
| `cargo test --workspace` | 191 passed, 1 failed (`a_configured_token_gates_every_call`, fails at the base commit too), 3 ignored |
| Mutation check | each task's deliberate breaks failed its tests |
| Testnet end to end | ordinary send, HEAT send and receive, a send larger than the old build could see, recovery after the node lost a block; deposit, mint, swap and full withdrawal through a node that halved the pool figures; deposit and mint credited the exact true amount, swap and withdrawal the true amount less the 1% slippage allowance |
| Guardian review | no open finding. Limits: nobody has checked that the four seed nodes serve public RPC, the project runs all four, and RPC is plain HTTP, so whoever controls the network path can fake every answer |
| Sign-off | claude |

## [2026-12-25] Hearth trading works end to end

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| HEARTH-1 | walletd POSTs JSON to fuegod's `/amm_pool_info`, `/amm_quote` and `/estimate_cd_yield` REST paths; a missing field or non-OK status is an error. Because the pool call now works, `mint_heat` takes the oracle value less the 1% premium instead of pool spot, and CD claim and rollover claim the pool-capped interest for the real term, failing instead of claiming 0 | claude | 2026-12-25 | DONE |
| HEARTH-2 | Swaps declare the constant-product net output (port of `AmmPool.cpp`, C++ vectors) instead of 99% of spot; `min_output` 0, output under it, a move past the block price band and an unknown direction are refused. HEAT to XFG pays the XFG fee from the output, as the suite wallet does, so it is no longer fee-less. Swaps seed the tx key with the view secret, not the view public key | claude | 2026-12-25 | DONE |
| HEARTH-3 | `withdraw_limit_order`, `cancel_limit_order` and `get_my_limit_orders`, ported from `TransactionExtra.cpp` with C++ byte vectors. Placement uses per-order keys instead of the main address hash, expires at next height + ttl (default 1260, max 5400), needs 1 XFG, takes the price as a decimal string in tick steps, and an unknown side is refused. BUY stays refused | claude | 2026-12-25 | DONE |
| HEARTH-3a | Every LP removal was rejected by consensus: the outputs took the formula amounts while the auth declared the caller minimums, and no XFG fee was left. The auth now declares the current payout and the XFG outputs are that payout less the fee. Mint, LP add and LP remove seed the transaction key with the view secret, not the public view key. | claude | 2026-12-25 | DONE |
| HEARTH-4 | Reproduced: after fuegod answered `Failed`, the reserved inputs stayed in the persisted spent set, so HEAT and deposit outputs never became spendable again. Reservations are now a separate, unpersisted set rebuilt from the pending list, released only on `Failed`. XFG coin selection and legacy sweep now skip reserved and spent outputs. | claude | 2026-12-25 | DONE |
| HEARTH-5 | The Hearth client posts quotes, swaps, limit order calls and liquidity calls to walletd on 127.0.0.1 with its bearer token; none goes to the chain host. walletd forwards `/amm_quote` and `/get_limit_orders` as POSTs. | claude | 2026-12-25 | DONE |
| HEARTH-6 | Hearth screen and liquidity dialogs: exact 7-decimal parsing; a quote holds its side and input, dies on any edit or after 30 s and is what Confirm sends, with the minimum at 1% below it shown; every action has a confirm step, a locked button while sending and a visible result; the book comes from `/get_limit_orders`; My Orders has Withdraw and Cancel; limit Buy is hidden; forms are closed before activation (mainnet 1,111,111, testnet 30) or without a height. | claude | 2026-12-25 | DONE |
| HEARTH-6a | Every walletd Hearth path (mint, swap, LP, limit orders) built rings of 5. suite requires ring 8 or more from block major 10 on mainnet and accepts any size on testnet, so mainnet mempools would have rejected all of them. They now use suite's own minimum mixin, 8. | claude | 2026-12-25 | DONE |
| HEARTH-6b | A commitment with per-amount index 0, the first output of each amount, was read as "index not fetched" and could never be spent. Found on testnet: the first LP removal reported 0 shares. | claude | 2026-12-25 | DONE |
| HEARTH-6c | The decoy request now sends ring_term, as suite's wallet does. Without it fuegod returns decoys of any asset class and consensus rejects a mixed ring. | claude | 2026-12-25 | DONE |
| HEARTH-6d | A mainnet LP add is refused unless 8 other LP outputs of exactly the same share amount exist: the removal ring needs them, so the deposit could not be withdrawn otherwise. | claude | 2026-12-25 | DONE |
| HEARTH-6e | A commitment spend with no commitment output, such as a HEAT to XFG swap with no HEAT change, was built as version 1 and refused by every mempool. Found on testnet. The version now follows inputs as well as outputs; the one pinned vector that encoded version 1 is updated. | claude | 2026-12-25 | DONE |
| HEARTH-6f | From 720 blocks after V11 suite refuses any transaction with XFG key inputs and no janus base tag, and walletd wrote none: mint, XFG swap, liquidity add, order place, cancel, withdraw and HEAT send or CD transactions would all have been refused on mainnet. Found on testnet past height 751. The assemblers now append suite's filler tag; the pinned vectors are re-verified with suite's C++ parser. | claude | 2026-12-26 | DONE |
| HEARTH-6g | Guardian finding (high): a limit withdrawal takes the escrow from consensus state, and consensus gives any XFG the transaction leaves out to the miner, so a hostile node reporting a smaller unfilled amount could mine the difference. walletd now records each order's deposit when it signs it, or from the chain on a rescan, and refuses a withdrawal whose missing escrow the proceeds do not pay for. Left: price improvement over the limit and per-fill rounding stay unverifiable. | claude | 2026-12-26 | DONE |
| HEARTH-8a | A swap declared the whole curve output, so any trade mined first made it invalid. Swaps and liquidity removals now declare the higher of the caller's minimum and 1% under the pool's figure; consensus pays exactly that, so expect about the minimum. Liquidity adds still declare the full share count. | claude | 2026-12-27 | DONE |
| HEARTH-8b | A transaction a node accepted and no block took kept its inputs locked for good. walletd lists such transactions and, when the user asks, releases one 12 hours after it was sent (the mempool lifetime), only once synced to the node. No key image is sent to the node for this. The app shows the list with a Release button and states that releasing does not cancel. | claude | 2026-12-27 | DONE |

### Testnet run (blocks above 750, fuegod from the pinned submodule)

| Action | Transaction | Block | Result |
|--------|-------------|-------|--------|
| mint, 40 XFG | `74542c0c96492957fe38b02342adc0a81d0793ae1c32c7b6ef4789e72f0317ee` | 1065 | XFG 412.1958354 to 372.1950354 |
| swap, 10 XFG | `965b54c52b5c1527df51ad796233005e05792c36b8a79c8d932df3f8c799672a` | 1068 | 0.7859138 HEAT quoted |
| swap, 2 HEAT | `daca5db1ce5bfe4eb2ca96e85fea256011934bf740697ad981c3c963d726a640` | 1069 | XFG 362.1942354 to 387.0978842 |
| sell order, 384 XFG at 0.07771 | `d2775d432db397f525a5192f11031c8954f1dc6dcdedfd3fa086ce44175c5b29` | 1194 | partly filled: 271.0782004 left, 8.6874015 HEAT |
| cancel it | `bac3a7fbd1d9f3be09df22f42802f15ab9a25d976602ca31534c87999b6172e5` | 1196 | XFG 3.0970842 to 3.0962842 |
| withdraw it | `49dc3d49e1b3a397fc562dbbe24347c1d5e7008cbb810efdedf28e4688fb89e0` | 1197 | XFG to 274.1736846; a second withdraw was rejected |
| sell order, 5 XFG at 1.0 | `8e789e60ea6b84c35b7e45d730cf9b9450b4833aa1d426705bf75ceed5c613f2` | 1212 | resting |
| cancel from an empty data directory | `c06f2d33401b677d6567e216ca59181edea3a83ccfd7af15aac1efb537af451a` | 1213 | deposit learned from the chain |
| withdraw from the same | `0e20534f51454ed55ad1112615d51028881bfd4b5f8b24ce50eb150a94556b93` | 1214 | XFG 269.1720846 to 274.1712846 |
| add liquidity, 5 XFG | `94fee04d39b5d6537dc1033b6523056e362fe3d4f6359fd5c5ec227b7b3c6fe8` | 1226 | XFG 274.1712846 to 269.1704846 |
| remove it | `49a399fa6a6f5069e3177acc9e9bd42ea6f0d23d6c5a6cf8b0cf4d477415c522` | 1229 | XFG to 274.1696835 |

### Testnet run, stale trades (2026-12-27)

| Step | Result |
|------|--------|
| Two 2 XFG swaps ahead of one block, quoted 1,542,961 each | `1e6af66fa665d7c2d26e59a516c8f052bec0082e5e364306053189e3b736724b` mined at 1274, `16b01fa04232b2ddb6e379eaa8f13887b234f723ba14ca68aa0dbabd0ba48e3b` at 1273; both pay 1,527,531 HEAT, the declared floor |
| Release `d6fbf52d` before the wait ended | refused |
| Release it with a walletd build whose wait was zero | released |
| Spend the freed funds while the node still held the old transaction | rejected, "used already spent inputs" |
| Node pool file set aside (stands in for expiry), 270 XFG swap | `d97e5c477901090900eff0e3937e90251f07cbb1139932ecaa5b2971ab44a7e5` mined; 272.1688835 to 2.1680835 XFG |

The release run used a build that also asked the node about key images; that
query was removed afterwards and the released path is covered by unit tests. A
real 12 hour wait was not sat through.

### Sign-off

| Check | Result |
|-------|--------|
| `flutter analyze` | 0 errors / 0 warnings |
| `dart format --set-exit-if-changed` (changed files) | clean |
| `flutter test` | 227/227 passed |
| `cargo test --workspace` | 159 passed, 1 failed (`a_configured_token_gates_every_call`, fails at the base commit too), 3 ignored |
| Mutation check | each task's deliberate breaks failed its tests |
| Testnet end to end | the runs above |
| Guardian review | 2 findings, below; fixed on 2026-12-29 by WALLET-8 |

Fixed by WALLET-8, both only against a dishonest node (remote mode, the mobile
default), and both reachable only because of this branch:
- Liquidity add declares the share count computed from the node's pool figures,
  and consensus accepts fewer shares than the deposit earns. A node that
  understates the share supply leaves the deposit to the other providers.
- Mint takes its HEAT amount from the node's quote with no user minimum, and
  consensus accepts less HEAT than the burn is worth.

Limits: the 1% headroom covers same-direction trades mined first that total up
to about 0.5% of the pool's input reserve; a larger one still strands the swap
until release. Liquidity adds, mints and withdrawals have no headroom. A front
runner can push a swap past its floor to lock its funds for 12 hours.

## [2026-12-25] Full send address, exact swap rates

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| CHECK-1 | The send confirm step shows the whole recipient address instead of the first 15 and last 10 characters | agent | 2026-12-25 | DONE |
| CHECK-2 | An OpenAlias must be resolved before the confirm step. Before this, an alias could resolve behind the dialog, so the address sent to was never the one confirmed | agent | 2026-12-25 | DONE |
| CHECK-3 | Swap rates carry six significant digits, and a tapped offer fills its exact XFG amount. Four decimals showed and prefilled BTC rates as 0.0000 | agent | 2026-12-25 | DONE |

Built on `fix/hearth-prices-and-launch-point`.

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | 0 errors / 0 warnings |
| `dart format --set-exit-if-changed` (changed files) | clean |
| `flutter test` | 216/216 passed |
| Mutation check | 3 of 3 deliberate breaks failed the tests |
| Guardian review | 1 finding fixed: the alias case in CHECK-2 |

## [2026-12-25] Hearth prices, HEAT value, swap history and the launch point

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| PRICE-1 | Hearth screen: `spot_price` and reserves are divided by COIN before display; the 10:1 fallback, the hard-coded $1.58 and the fixed `24h 0.00%` chip are gone; dollars come from the daemon's `hearthstone`, and stay blank without it. The rate bar's direction is corrected to XFG per HEAT | agent | 2026-12-25 | DONE |
| PRICE-2 | `FuegoPrice` reads `hearthstone` (the daemon no longer sends `heat_peg_usd`); a snapshot without it is unpriced, never $0 | agent | 2026-12-25 | DONE |
| PRICE-3 | `SwapTradeSdk` reads the fields `/getswaptrades` sends (`xfgAmount`, `rate`, `timestamp`) and shows coin per XFG. The Block column is now Date: the daemon always reports block 0 | agent | 2026-12-25 | DONE |
| PRICE-4 | XFG/USD launch point is $0.1975 (8 XFG per HEAT at $1.58): a dashed line always, and a candle dated at mainnet block 1,111,111 once a node can date it, retried on every node connection and whenever the portfolio opens. Percentages never cross it | agent | 2026-12-25 | DONE |
| PRICE-5 | The Hearth pool loads even when the order book or HEAT value request fails, and reloads on every node connection. Before this, `/getorderbook?pair=0&depth=20` got a 404 (fuegod matches the whole URL, query included), which hid the pool and every Hearth price | agent | 2026-12-25 | DONE |

Not changed here:
- Hearth trading does not work at all: trades, limit orders and liquidity go to fuegod, which has no such methods, instead of walletd, and quotes fail like the order book does. Once routed, typed amounts would go out as atomic units though labelled XFG and HEAT.
- The Hearth order book tab asks for pair 0, which is the SOL swap book, not Hearth limit orders.
- The Hearth chart shows XFG/USD history and is now labelled so. A HEAT chart needs a price-history call in fuego-suite.

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | 0 errors / 0 warnings |
| `dart format --set-exit-if-changed` (changed files) | clean |
| `flutter test` | 213/213 passed |
| Mutation check | 10 of 10 deliberate breaks of the new logic failed the tests |
| Guardian review | 3 findings fixed: launch candle tried only once before the node was up; HEAT value request delayed the pool screen; out-of-range swap times could throw |

Not proven: nothing was run against a live fuegod; field names were read from the suite source.

## [2026-12-06] Valise 12 — maiden-start FFI symbol root cause (stale dylib)

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P3-FFI-STALE | Local macOS build carried a **stale `libfuego_ffi.dylib`** that predated the `fuego_vault_get_address_for_network` / `fuego_make_address_for_network` exports added to the Rust SDK — the maiden-start (create wallet) flow failed at the address step with `Failed to lookup symbol 'fuego_vault_get_address_for_network': dlsym(...)` (-34018-adjacent FFI lookup failure). Fix: `cargo build -p fuego-ffi --release` → copy to `macos/Runner/libfuego_ffi.dylib` → `flutter build macos --release`; fresh bundle dylib md5-verified identical across Runner/Frameworks/rust target. FFI boundary checker: 0 errors/0 warnings (24 lookups vs 39 exports); `cargo test -p fuego-ffi`: 6/6 passed |

### Sign-off
| Check | Result |
|-------|--------|
| `python3 .claude/skills/fuego-ffi/scripts/check_ffi_bindings.py` | 0 errors / 0 warnings |
| `cargo test -p fuego-ffi` | 6 passed / 0 failed |
| `flutter analyze` | 0 errors / 0 warnings |
| `flutter test` | 191/191 passed |

## [2026-12-03] Phase 3 follow-ups round 2 — swap page scaffold, maiden start, home swap removal

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P3-FOLLOW-2 | `SwapSettingsScreen` → **Open Swap** now pushes `PeerSwapScreen` wrapped in a `Scaffold` + `AppBar` (title "Swap") — the page previously pushed bare (no app bar / back button / frame), which is why it looked broken ("kindergarten styled"); post-reset navigation now routes to `OnboardingScreen` (maiden start) instead of the app shell; home balance-card SWAP action removed entirely (swap entry moved to swap wallet menu) |

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | 0 errors / 0 warnings |
| `dart format --set-exit-if-changed` | clean |
| `flutter test` | 191/191 passed |

## [2026-12-03] Phase 3 follow-ups — home swap entry, post-reset maiden start

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P3-FOLLOW | Home balance-card SWAP action removed (no longer links to `PeerSwapScreen`); new **Open Swap** entry added to the swap wallet menu (`SwapSettingsScreen`) that pushes `PeerSwapScreen`; post-reset navigation now routes to `OnboardingScreen` (maiden start) instead of dropping into the app shell |

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | 0 errors / 0 warnings |
| `dart format --set-exit-if-changed` | clean |
| `flutter test` | 191/191 passed |

## [2026-12-01] Phase 3 D4 — real xfg-swapd + unified daemon build/bundle

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P3-D4 | `scripts/build-and-run.sh`: unifyd build fixed to the real ninja target (`unified` → binary at `fuego-suite/build/src/unified`); new Step 2 builds `xfg-swapd` via Go (`go build -o ../build/src/xfg-swapd .`); steps renumbered (Rust=3, Flutter=4, Run=5); macOS/Linux bundle now copies `unified` + `xfg-swapd` into the app bundle; `scripts/sign-macos-app.sh`, `scripts/bundle-macos-dylibs.sh`, `scripts/test-daemon.sh`, and `DaemonManager` binary discovery/pid-allowlist updated from stale `unifyd` name to real `unified` binary name |

### Sign-off
| Check | Result |
|-------|--------|
| `bash -n` on touched scripts | OK |
| `flutter analyze` | 0 errors / 0 warnings |
| `dart format --set-exit-if-changed` | clean |
| `flutter test` | 191/191 passed |

## [2026-11-30] Phase 3 D1 — active wallet key for xfg-swapd

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P3-D1 | `WalletProvider.getActiveSpendSecret()` added (unlocked-gated, index 0); `SwapSettingsScreen` gains "Use active wallet key" flow — confirmation dialog with custody warning ("This key controls your active Fuego wallet. xfg-swapd will store it encrypted in the swap keystore. Anyone with this key can spend your XFG.") → loads derived key into swap secret field → persisted via `_saveConfig` → `SwapConfigService.generateConfig` (SwapKeystore seal) | agent | 2026-11-30 | DONE |

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | clean (0 errors/warnings) |
| `flutter test` | 191/191 passed |

## [2026-12-01] macOS -34018 — reset flow keychain deletes made best-effort end-to-end

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P0-3a | `FuegoVaultService._deleteUnlockEnvelope` keychain delete wrapped in try/catch so `vault.wipe()` (reset path) no longer aborts before `SecurityService.clearWalletData()` runs; combined with P0-2a (`clearWalletData` best-effort) the Forgot-PIN Reset Wallet flow now completes past keychain cleanup | agent | 2026-12-01 | DONE |

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | clean (0 errors/warnings) |
| `flutter test` | 191/191 passed |

## [2026-11-30] Phase 3 D3 — deterministic swap config save

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P3-D3 | `SwapSettingsScreen._saveConfig` / `_saveUtxoChain` secure-storage writes wrapped in try/catch with specific error messages; counterparty-chain validation (`chains.isEmpty -> "No executable chain is configured"`) retained; config path returned only after `generateConfig` succeeds | agent | 2026-11-30 | DONE |

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | clean (0 errors/warnings) |
| `flutter test` | 191/191 passed |

## [2026-11-30] macOS `-34018` on wallet reset (Forgot PIN)

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P0-2a | `SecurityService.clearWalletData` made best-effort per-key (`safeDelete` swallows keychain cleanup failures) so the Forgot-PIN **Reset Wallet** flow is not aborted by `errSecMissingEntitlement` (-34018) during keychain deletes | agent | 2026-11-30 | DONE |

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | clean (0 errors/warnings) |
| `flutter test` (security/startup/pin/bloc suites) | 22/22 passed |

## [2026-11-30] macOS `-34018` on saving PIN + stale `wallet_pin_hash`

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P0-1a | `SecurityService.setPIN` made atomic: `_pinKey` write is the only required step; secondary `_failedAttemptsKey` / `_lockUntilKey` / `_encSaltKey` writes and `_lockUntilKey` delete are best-effort (no `errSecMissingEntitlement` (-34018) false "Could not save PIN" when the PIN was stored) | agent | 2026-11-30 | DONE |
| P0-1b | `_initStorage` now probes **write + delete** (`__probe__`), not only `read`, so an unreadable/unwritable keychain fails closed instead of surfacing on first `_write` | agent | 2026-11-30 | DONE |
| P0-1c | CI re-sign preserves entitlements: `scripts/sign-macos-app.sh` optional 3rd arg; `macos-release.yml` passes `macos/Runner/Release.entitlements`; no `keychain-access-groups`, `com.apple.security.app-sandbox` not enabled | agent | 2026-11-30 | DONE |

### Sign-off
| Check | Result |
|-------|--------|
| `flutter analyze` | clean (0 errors/warnings) |
| `flutter test` | 191/191 passed 2026-11-30 (after clearing a corrupted `build/test_cache`; full suite ~85s, `--concurrency=1`) |

### Known keychain cleanup (user/runtime, not code)
Service `flutter_secure_storage_service`. Clear stale `wallet_pin_hash`, `pin_failed_attempts`, `pin_lock_until_ms`, `pin_enc_salt`, `wallet_enc_salt`, `wallet_seed_enc`, `wallet_keys_enc`, `vault_unwrap_key`, `walletd_container_password`, `walletd_auth_token`, `vault_envelope_key_*`. Stale `wallet_pin_hash` => `hasPIN()==true` => PIN screen for a PIN never created. Verify with `security add-generic-password` write probe.

## [2026-11-29] Valise bug remediation phases 2–3: swapd ownership, alias gate, mining gate

**Started**: 2026-11-29
**Agent**: Claude Code
**Status**: Phase 2 C3 + Phase 3 D2 implemented locally; C2/D1/D4 follow-ups open

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P2-1 | Home mining gate: mining start now requires `WalletCubit.state.isUnlocked` and an address (Phase 2, C3); status text "Unlock your wallet to start mining" | agent | 2026-11-29 | DONE |
| P2-2 | Sub-address FFI + walletd count sync / legacy sweep (Phase 2, C2) | agent | 2026-11-29 | DONE (changelog rows 81–84) |
| P3-1 | `SwapSettingsScreen._startSwapd` now starts xfg-swapd through `DaemonManager.startAll(swapConfigPath: …)` — DaemonManager is the sole process owner (Phase 3, D2); `SwapConfigService.startDaemon` no longer used by the settings start path | agent | 2026-11-29 | DONE |
| P3-2 | Settings → Alias: Register Alias tile is unclickable, subtitle `Register a human-readable alias (coming v12)` | agent | 2026-11-29 | DONE |

### Not done / open items (PR notes)

- Phase 3 D1: dedicated swap wallet key (Phase 2 workstream) — deferred; Phase 1 keeps the primary wallet spend key with the custody warning flow.
- Phase 3 D4: real `xfg-swapd` binary bundling/offline swap test — blocked locally (no `xfg-swapd` binary, empty `fuego-suite` submodule).
- Phase 5: alias registration implementation (walletd `register_alias` Phase-7 stub).
- iOS keychain entitlement mirror.
- Real-device keychain write/unlock run.

### Sign-off

| Check | Result |
|-------|--------|
| `flutter analyze` | OK locally 2026-11-29: 0 errors, 0 warnings |
| `flutter test` | OK locally 2026-11-29: 191/191 passed |
| Real swapd run | Not run (no binary) |

## [2026-11-29] Valise bug remediation phases 0–1: secure storage, first-run onboarding, truthful unlock state

**Started**: 2026-11-28
**Agent**: Claude Code
**Status**: Phase 0 done; Phase 1 code implemented and analyzed/tested locally

### Phase 0 — secure storage & PIN correctness

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P0-1 | macOS keychain `-34018` "a required entitlement isn't present": removed the `keychain-access-groups` entitlement additions (they require a development certificate to sign; unsigned/ad-hoc builds fail signing AND keychain access) and default `createSecureStorage()` to `usesDataProtectionKeychain: false` (legacy login keychain, no entitlement needed). Secrets remain encrypted at rest. | agent | 2026-11-29 | DONE |
| P0-2 | New `lib/services/secure_storage.dart` with `createSecureStorage()` factory (`usesDataProtectionKeychain: true`, iOS accessibility `first_unlock_this_device`) as the single keychain construction point | agent | 2026-11-29 | DONE |
| P0-3 | `SecurityService._initStorage` and all direct `FlutterSecureStorage()` constructors (`swap_keystore`, `evm_account_service`, `auth_cubit`, `swap_settings_screen`) moved to the factory; `_initFailed` / `_storageFuture` reset via `secureStorageReadable(retry: true)` | agent | 2026-11-29 | DONE |
| P0-4 | `SensitiveBytes` returned by `extractBytes()` is unmodifiable; `_hashPIN`, `_encryptBytes`, `_decryptBytes` now copy to a mutable `Uint8List` before zeroizing (was throwing "bytes are unmodifiable" before the PIN hash path could complete) | agent | 2026-11-29 | DONE |
| P0-5 | Shared PIN policy exported as `SecurityService.validatePin` (6–12 numeric digits, rejects repeated/sequential); change-PIN dialog now uses it, digits-only input, `LengthLimitingTextInputFormatter(12)`, `barrierDismissible: false`, try/catch/finally around verify + set | agent | 2026-11-29 | DONE |
| P0-6 | Home middle action replaced `MINT ΗΞΔŦ` → `SWAP` (`PeerSwapScreen`); the HeatPlate/PortfolioSheet mint stays | agent | 2026-11-29 | DONE |

### Phase 1 — device-bound vault envelope, onboarding, truthful lock state

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| P1-1 | `SecurityService`: `vault_envelope_key_<walletId>` keychain key + `getVaultEnvelopeKey` / `getOrCreateVaultEnvelopeKey` / `deleteVaultEnvelopeKey` (random 32-byte device key; never derived from PIN or password) | agent | 2026-11-29 | DONE |
| P1-2 | `FuegoVaultService`: writes `vault_unlock_<walletId>.json` (`encryptBytesWithKey` under device key) on create / unlock / switch; `unlockActiveWithEnvelope`, `hasUnlockEnvelope`; `cachedAddress` getter; remove/wipe clean up envelope + key | agent | 2026-11-29 | DONE |
| P1-3 | `WalletProvider`: `unlockWithEnvelope()`, `_isUnlocked` synced from vault after create/restore/switch/unlock/biometric; refresh uses `cachedAddress` | agent | 2026-11-29 | DONE |
| P1-4 | `WalletCubit`: `isUnlocked` now comes from the vault (`_vaultUnlocked`) instead of hardcoding `true`; `address` uses vault cached address; `lock()` preserves address with `isUnlocked: false` | agent | 2026-11-29 | DONE |
| P1-5 | `PinEntryScreen`: PIN verifies then tries device envelope; falls back to one-shot wallet-password prompt (dialog with error) which rewrites the envelope on success | agent | 2026-11-29 | DONE |
| P1-6 | Startup routing: `StartupDestination { onboarding, pin, storageError }`; unreadable keyring → storage error (retry = re-run splash); wallet with no PIN / no wallet → onboarding; wallet + PIN or lockout → pin | agent | 2026-11-29 | DONE |
| P1-7 | New `OnboardingScreen` (create / restore / set-PIN step), new `StorageErrorScreen` (retry re-runs splash) | agent | 2026-11-29 | DONE |
| P1-8 | Create/restore flow: wallet is written before the first-PIN step; `_walletCreated` guard prevents duplicate create/restore after backing into an already-written wallet | agent | 2026-11-29 | DONE |

### Sign-off

| Check | Result |
|-------|--------|
| Build compiles | OK locally 2026-11-29: `flutter analyze` exit 0, 0 errors, 0 warnings |
| Tests pass | OK locally 2026-11-29: `flutter test` 191/191 passed (incl. rewritten `test/startup_route_test.dart`) |
| Real keychain write/unlock | Not run — needs device/simulator with signed keychain entitlement (ad-hoc/debug unsigned builds may still fail until a real signing identity is used) |
| iOS entitlement added | Not added yet (macOS only) — follow-up for `ios/Runner/*.entitlements` |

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

## [2026-11-27] CDs open at v12: CD actions replaced by a cover screen

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 124 | Merge origin/master into feat/network-catalog (master wins for the suite pin and PR #15 auth, PIN, splash, walletd token) | agent | 2026-11-27 | DONE |
| 125 | CD page keeps the POOL summary card; create, withdraw, rollover, ladder and marketplace flows replaced by the `CdV12Cover` wiki screen (terms 6/18/36/72, creation fee, yield sources, Bonus Vault) | agent | 2026-11-27 | DONE |
| 126 | Widget tests for the cover and for the overview having no CD actions | agent | 2026-11-27 | IN PROGRESS |
| 127 | PR #18 `flutter analyze` compile fixes: define `_PoolSummary` POOL summary card in `lib/screens/fuego/cd/cd_overview_screen.dart`; drop unused `package:fuego/models/swap_models.dart` import from `test/network_catalog_test.dart` (generated `network_catalog.g.dart` is the single source of `SwapPairSdk`) | agent | 2026-11-28 | DONE |

### Sign-off

| Check | Result |
|-------|--------|
| Build compiles | OK locally 2026-11-28: `flutter analyze --fatal-warnings --no-fatal-infos` exit 0, 0 errors, 0 warnings, 869 pre-existing info lints (untouched files) |
| Tests pass | OK locally 2026-11-28: `flutter test test/network_catalog_test.dart` 5/5 passed |
| All tasks done | No — pending full CI on the branch |

## [2026-11-11] DeXFG cross-curve delivery (Valise): suite pin, catalog, keystore (X9, R7)

**Started**: 2026-11-10
**Agent**: Claude Code
**Status**: DONE; pinned to usexfg/fuego-suite master `165ec97`
**Scope**: `fuego-suite` (submodule pin), `lib/models/swap_pair_catalog.g.dart` (generated), `lib/services/swap_keystore.dart` (new), `lib/services/swap_config_service.dart`, `test/swap_keystore_test.dart` (new)

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| X9 pin | Suite pin moved from `a2df2f3` to `db3f5b5e`: point locks for BTC, LTC, BCH, EVM and SOL, the sigma_fun cross-curve proof, the daemon keystore. The daemon build now needs cargo, which the desktop backend build already installs for the wallet crates | Claude Code | 2026-11-11 | DONE |
| X9 re-pin | Suite pin moved from `db3f5b5e` to usexfg/fuego-suite master `165ec97`, which holds pull requests 78 (point locks, sigma_fun proof, keystore), 79 and 80 (F29 fix). The swap pair catalog is unchanged by it | Claude Code | 2026-11-25 | DONE: `gen_swap_pair_catalog --check` OK, `flutter test` 124/124 |
| X9 catalog | `swap_pair_catalog.g.dart` regenerated: BTC, LTC and BCH are active; XMR, KMD, DCR, DOGE, DASH and ZEC now read gated, as the daemon has refused them since the catalog gained that level (the committed file predated it) | Claude Code | 2026-11-11 | DONE; `gen_swap_pair_catalog.dart --check` passes |
| R7 | Chain keys, node RPC passwords and the XFG swap key no longer reach `swap_config.json`. `SwapKeystore.seal` replaces each with a `keystore:<name>` reference; the values go into xfg-swapd's own encrypted keystore, written through `xfg-swapd --keystore-put` over stdin and swapped in only when complete. The keystore passphrase is generated once, kept in the OS keychain and handed to the daemon in its environment. A secret the daemon could not substitute (spaces, quotes, backslashes, non-ASCII) is refused when the configuration is built | Claude Code | 2026-11-11 | DONE; 5 new tests, all 123 pass. Not covered by a test: the keystore write and daemon start against a real xfg-swapd binary |

## [2026-11-07] DeXFG review (Valise): SPV quorum wording

**Started**: 2026-11-07
**Agent**: Claude Code
**Status**: DONE; matches xfg-swapd's quorum (ColinRitman/fuego `claude/fuego-docs-atomic-swaps-0ta1n9`)
**Scope**: `lib/screens/settings/swap_settings_screen.dart`

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| review | xfg-swapd now requires agreement from at least the quorum and more than half of the configured servers; the Swap Settings quorum label says so | Claude Code | 2026-11-07 | DONE |

## [2026-11-07] DeXFG remediation (Valise): role-aware swap readiness

**Started**: 2026-11-07
**Agent**: Claude Code
**Status**: DONE; takes effect with an xfg-swapd that reports `readyRoles` (ColinRitman/fuego `claude/fuego-docs-atomic-swaps-0ta1n9`)
**Scope**: `lib/services/swap_daemon_client.dart`, `lib/screens/dex/dex_screen.dart`, `test/swap_daemon_client_test.dart`

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 2.5 | `SwapChain.readyRoles` from `list_chains`; the pre-initiate check admits a role the daemon is ready for (an SPV chain admits Bob, refuses Alice), and chain info says "Ready to sell XFG (SPV); buying XFG needs a full node" | Claude Code | 2026-11-07 | DONE; `flutter test` 118/118 |

## [2026-11-07] DeXFG remediation (Valise): forward the maker-signed AFK fill result (F32)

**Started**: 2026-11-07
**Agent**: Claude Code
**Status**: DONE; AFK stays disabled in xfg-swapd and fuegod
**Scope**: `lib/services/swap_daemon_client.dart`, `lib/bloc/dex/dex_cubit.dart`, `test/swap_daemon_client_test.dart`

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| F32 | The AFK taker forwards `offer_id`, `ctr_address`, `ctr_claim_pubkey`, `created_at` and `maker_signature` from `/getswaprequests` to `initiate_swap` unchanged, so xfg-swapd can check the offer maker's signature; an unsigned result is refused before any lock | Claude Code | 2026-11-07 | DONE |

### Sign-off

| Gate | Status | Signed | Date |
|------|--------|--------|------|
| `flutter test` | 117/117 | Claude Code | 2026-11-07 |
| `flutter analyze` | 0 errors, 0 warnings | Claude Code | 2026-11-07 |

## [2026-11-07] DeXFG remediation (Valise): full-node UTXO config, SPV that xfg-swapd trusts, KMD/DCR removed

**Started**: 2026-11-07
**Agent**: Claude Code
**Status**: DONE; takes effect against an xfg-swapd built from ColinRitman/fuego `claude/fuego-docs-atomic-swaps-0ta1n9` (the pinned usexfg/fuego-suite `a2df2f3` predates the daemon side)
**Scope**: `lib/services/swap_config_service.dart`, `lib/screens/settings/swap_settings_screen.dart`, `lib/models/chain_info.dart`, `test/swap_config_service_test.dart`

Implements fuego `docs/dexfg/SWAP_REMEDIATION_PLAN.md` 1.x (full node from Valise), 2.3 and 2.4 for Valise.

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 1.x | BTC, LTC, BCH: "Full node" mode writes `<chain>_rpc_host/_rpc_port/_rpc_user/_rpc_pass/_network`; the RPC must be on this machine (plain HTTP with a password) and authenticated | Claude Code | 2026-11-07 | DONE |
| 2.4 | "SPV" mode (sells XFG only) requires three Electrum servers on different hosts, a quorum of 2..n and a checkpoint height and hash; defaults are three servers from the Electrum, Electrum-LTC and Electron Cash lists and the checkpoints xfg-swapd's example uses | Claude Code | 2026-11-07 | DONE |
| 2.3 | KMD and DCR are no longer offered in Swap Settings; `buildConfig` refuses them and every chain without a transport instead of writing an SPV section | Claude Code | 2026-11-07 | DONE |
| fix | `validateWif` accepted uncompressed WIFs (`5…`, `6…`) that xfg-swapd refuses; it now accepts 52-character compressed WIFs only (K/L, T) | Claude Code | 2026-11-07 | DONE |
| fix | "Generate Fresh WIFs" JSON-decoded the generator's output, which carries `//` comments, so it always failed; `parseGeneratedConfig` strips comments outside strings | Claude Code | 2026-11-07 | DONE |
| fix | Unused placeholder `addressFromWif` (returned "(derive from … WIF)") removed. Chain info text: BTC/LTC/BCH configurable here; KMD/DCR reasons; Solana needs a local RPC and the program ID, not a "HashedTimelock registry" | Claude Code | 2026-11-07 | DONE |

Not changed: R7 (keys into xfg-swapd's encrypted keystore) still waits for the suite pin to carry the keystore. Stored KMD/DCR keys in the OS keychain are left in place.

### Sign-off

| Gate | Status | Signed | Date |
|------|--------|--------|------|
| `flutter test` | 117/117 | Claude Code | 2026-11-07 |
| `flutter analyze` | 0 errors, 0 warnings (793 infos, 794 before) | Claude Code | 2026-11-07 |

## [2026-11-07] DeXFG remediation (Valise): suite repin, generated pair catalog, live readiness

**Started**: 2026-11-07
**Agent**: Claude Code
**Status**: DONE except R7 (Valise half) — see below
**Scope**: `fuego-suite` gitlink, `tool/gen_swap_pair_catalog.dart` (new), `lib/models/swap_pair_catalog.g.dart` (generated), `lib/models/swap_models.dart`, `lib/bloc/dex/dex_cubit.dart`, `lib/screens/dex/dex_screen.dart`, `lib/models/chain_info.dart`, `test/swap_pair_catalog_test.dart` (new), `.github/workflows/fuego-wallet-ci.yml`

Implements fuego `docs/dexfg/SWAP_REMEDIATION_PLAN.md` 0.6, R2 and R8 for Valise.

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 0.6 | `fuego-suite` repinned from `c787f7f` (served by no remote; `git submodule update` failed) to `a2df2f3`, usexfg/fuego-suite master, which carries catalog ids 29-45 | Claude Code | 2026-11-07 | DONE |
| R2 | `tool/gen_swap_pair_catalog.dart` generates `kSwapPairCatalog` from the pinned `SwapPairCatalog.h`; `SwapPairSdk.catalog` binds each pair to its row; `SwapPairSdk.fromId` throws on unknown ids instead of returning ETH, and the DEX list parsers drop such rows one by one; CI checks out the submodule and runs `--check` | Claude Code | 2026-11-07 | DONE; `swap_pair_catalog_test` 5/5 |
| R8 | Chain info "Setup" row shows xfg-swapd's own verdict (`Ready`, its `readinessError`, or not configured); static text only when the daemon is unreachable. Static text corrected: BTC/LTC/BCH/KMD/DCR are not swappable yet (full node not configurable in Valise; transport gate open); EVM needs a funded key and the registry | Claude Code | 2026-11-07 | DONE |
| R7 | Write keys into xfg-swapd's encrypted keystore instead of plaintext `swap_config.json` | — | — | NOT DONE: Valise builds xfg-swapd from the pinned suite, and keystore support exists only on ColinRitman/fuego `claude/fuego-docs-atomic-swaps-0ta1n9`, not on usexfg/fuego-suite. Valise already holds the keys in the OS keychain (FlutterSecureStorage); the plaintext copy remains for the daemon until the suite pin carries the keystore |

Also: `test/swap_pair_expansion_test.dart` reformatted; as committed in `b0395a0` it failed `dart format --set-exit-if-changed`.

Found, not changed:
- Valise has no wallet pair for DOGE (20), DASH (21), ZEC (22); the test names them.
- Valise writes UTXO chains only in SPV mode; Phase 1's full-node path (btc_rpc_host, btc_network, ...) is not configurable from Valise.
- At pin `a2df2f3` the catalog has no GATED level; the regenerated table will carry it after the suite change lands upstream and the pin moves.

### Sign-off

| Gate | Status | Signed | Date |
|------|--------|--------|------|
| `flutter analyze` | 0 errors, 0 warnings | Claude Code | 2026-11-07 |
| `flutter test` | PASS, 108/108 | Claude Code | 2026-11-07 |
| `dart run tool/gen_chains.dart --check`, `gen_swap_pair_catalog.dart --check` | PASS | Claude Code | 2026-11-07 |

## [2026-11-06] DeXFG: promote the 17 catalog generic-adapter EVM chains to swap tier

fuego-suite's `SwapPairCatalog.h` already carries LINEA … SEI as executable ADAPTER pairs
(ids 29-45), registered through `evm_chains`. The wallet listed them as ERC20-only. Tempo
stays wallet tier: it has no native coin and `HashedTimelock.lock()` escrows only native
value. Contract deployment is out of scope.

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 145 | `chains.yaml`: 17 chains `tier: wallet` → `swap`; regenerate `chain_registry.g.dart` | Claude Code | 2026-11-06 | Done; `kWalletTierKeys` is now `{tempo}` |
| 146 | `SwapPairSdk` ids 29-45 and `ChainTypeSdk` ids 23-39; each pair carries its chain, each chain its `EvmChainKey` | Claude Code | 2026-11-06 | Done; removes `DexCubit._chainForPair` and `DexScreen._evmChainKey` switch tables |
| 147 | `SwapInfo.pairName` resolves by wire id before the daemon's `pairName` | Claude Code | 2026-11-06 | Done; the daemon sends catalog symbols (`ZKSYNC`, `OPTIMISM`, `KMD_SPV`), so `ctrAmountDecimal` fell back to XFG's 7 decimals for 8 existing pairs and would have for 8 new ones |
| 148 | `SwapChain.pairTicker` for peer-swap chips and filter | Claude Code | 2026-11-06 | Done; 14 pairs settle in ETH, so `ticker` labelled 14 chips "ETH" and the filter matched only Ethereum |
| 149 | `ChainInfo`: desc, info, PTLC and explorer entries; `swapableChains` derived from `SwapPairSdk` | Claude Code | 2026-11-06 | Done; 15 explorers verified. DOMA (tx path unverified) and PEAQ (docs disagree on primary explorer) left out and listed as known gaps |
| 150 | Tests: id table to 45, daemon-symbol regression, chains.yaml ↔ `SwapPairSdk` lock, `pairTicker` | Claude Code | 2026-11-06 | Done; corrected `swap_daemon_client_test` fixture that sent `pair: 45` with `pairName: 'TON'` (TON is 27) |
| 151 | `AGENTS.md` swap section rewritten against suite `a2df2f3` | Claude Code | 2026-11-06 | Done |
| 152 | PEAQ price feed id | — | — | TODO; `coingecko:peaq-2` untested, network to DeFiLlama/CoinGecko blocked in this session. Until then xfg-swapd refuses new PEAQ swaps |

## [2026-11-22] First launch no longer asks for a PIN that was never set

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 122 | A locked or missing keyring made `isLockedOut()` throw, and splash treated that as “a PIN exists,” so a first launch opened Welcome Back. Route to the wallet unless a PIN or lockout is actually stored. When the keyring cannot store the walletd bearer token, mint a session token instead of refusing to start. Scale the PIN pad so a short window does not paint the yellow-black overflow band. Replace the Material fire icon with `assets/logo/fuegologo.png`; the HEAT screen keeps its fire mark. Desktop debug no longer wraps the app in Device Preview. | grok | 2026-11-22 | ✅ done |
| 123 | A readable store whose wallet check fails, or whose lockout record cannot be read, still requires the PIN. A keyring that never opens does not, because that prompt cannot be checked. A lockout-message failure no longer skips the gate. | grok | 2026-11-22 | ✅ done |

### Sign-off

| Check | Result |
|-------|--------|
| Source change | Splash routing, PIN layout, logo, desktop Device Preview |
| Expected | First launch opens the wallet. PIN pad fits. Fire icon remains only on the HEAT screen |

## [2026-11-10] Mobile CI iOS simulator FFI missing

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 121 | iOS mobile CI failed at Build for simulator: Xcode could not find `rust-fuego-wallet/target/x86_64-apple-ios/release/libfuego_ffi.a` (force_load in OTHER_LDFLAGS). The Xcode build phase script only builds arches present in $ARCHS; on the arm64 macos-latest runner the simulator build still referenced the x86_64 slice. Pre-build all three iOS targets in the workflow before flutter build. Updated artifact upload to the simulator .app path. | grok | 2026-11-10 | ✅ fixed in `.github/workflows/fuego-wallet-mobile-ci.yml` |

### Sign-off

| Check | Result |
|-------|--------|
| `flutter test` (Flutter 3.44.4) | ✅ 103 passed, 0 failed |
| `flutter analyze` | ✅ 0 errors, 0 warnings; no findings on changed lines |
| `dart format --set-exit-if-changed lib/` | ✅ 0 changed |
| `dart run tool/gen_chains.dart --check` | ✅ up to date |
| Submodule pin | ⚠️ `c787f7f` is not fetchable from `usexfg/fuego-suite`; verified against suite master `a2df2f3` |

| Source change | CI workflow only; no source edits |
| Expected | Next mobile CI run should produce the static libs and complete the iOS simulator build |

## [2026-11-10] Desktop CI binary name mismatch (unifyd vs unified)

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 120 | Build Linux and Build macOS failed at "Build backends" with `unifyd missing after the PaymentGateService build`. The PaymentGateService target links `src/unified`. AGENTS.md and prior task 76 document the binary as `unified`. The composite actions looked for and installed `unifyd`. | grok | 2026-11-10 | ✅ fixed in `.github/actions/build-desktop-backends/action.yml` and `bundle-desktop-backends/action.yml` |

### Sign-off

| Check | Result |
|-------|--------|
| Source change | CI workflow actions only; no suite source edits |
| Expected | Next CI run should locate `unified` and complete desktop builds |


## [2026-10-04] Merge Colin's owner-bound commitment keys into the audit branch

Merge `origin/feat/owner-bound-commitment-keys` (`51598e6`) into `origin/claude/okoc-valise-daemon-audit-1niqzp` (`5f32382`), fork `75034c0`. 4 files / 25 hunks. Performed in a scratch worktree; the dirty working tree was not touched. **Not pushed.**

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 112 | Resolve `transaction_builder.rs` (11 hunks) by keeping our side | opencode | 2026-10-04 | Done; ours carries `ddb7d12`, which changed every builder signature `view_pub` -> `view_secret`. Colin's side seeds `r = Hs(viewPub ‖ inputsHash)`, and his file has 4 `deterministic_tx_key(view_pub` against our 6 `deterministic_tx_key(view_secret`. Taking his side would have re-exposed `r` to anyone knowing the sender's address, defeating owner-bound commitments |
| 113 | Resolve `phase7_vectors.rs` (7 hunks) by keeping our side | opencode | 2026-10-04 | Done; keeps the C++ `parseAndValidate` round-trip hashes `e39df476…` / `7006fa39…` and clears Colin's 2 failures |
| 114 | Resolve `wallet_service.rs` (5 hunks) by keeping our side + his comment | opencode | 2026-10-04 | Done; his entire diff to this file was 5 `spend_pub` lines we already had plus one comment |
| 115 | Resolve `scanner.rs` (2 hunks) by keeping ours and adding his legacy-account loop | opencode | 2026-10-04 | Done; **taking his side wholesale would have regressed two things** — it drops `state.owners.insert` for commitments, which breaks the existing `commitments_found_owner_bound_by_owner_and_legacy` owner assertions, and it raises `highest_subaddress` with a *legacy keypair index*, corrupting the suite-sub-address lookahead |
| 116 | Close the partial gap in his fix | opencode | 2026-10-04 | His `None` fallback still uses the master `derivation`, so a legacy-*form* commitment at a legacy account is still missed on his branch. The merged loop tries owner-bound then legacy-form, each under the account's own derivation |
| 117 | Add regression test `commitments_found_on_legacy_accounts` | opencode | 2026-10-04 | Done; **negative control**: with the patch removed it fails `left: 0, right: 2`, independently reproducing the gap. With the patch, both commitments are found and every recorded scalar opens its key |
| 118 | Route our builder helper onto Colin's `ring.rs` wrapper | opencode | 2026-10-04 | Done; his 4 wrappers auto-merged and all compile. `owner_bound_commit_key` now calls `derive_owner_bound_commit_key`, so the factoring is shared without any regression |
| 119 | Record that `b8b0e93`'s commit message overclaims | opencode | 2026-10-04 | `CommitmentEntry.exposed` and `SCAN_VERSION 3` are named in the message but exist in neither branch. Noted in task 110 of the 2026-10-04 entry above |

### Sign-off

| Check | Result |
|-------|--------|
| `cargo build --workspace` | ✅ clean, no errors, no warnings |
| `cargo test --workspace` | ✅ **115 passed, 0 failed** (fuego-crypto 20, fuego-ffi 6, fuego-sdk 65, walletd 24) |
| Both vector suites coexist | ✅ `ownerbound_vectors` (Colin's, 70 vectors) **and** `commitment_owner_bound_vectors` (ours) both pass; `crosscheck_ownerbound_vectors` proves parity 70/70 |
| `phase7_vectors` | ✅ 10/10; Colin's 2 failures cleared |
| Regression test negative control | ✅ fails `0 vs 2` without the patch, passes with it |
| Byte-vector parity negative control | ✅ flipping one expected byte fails the assert |
| All tasks done | Merge resolved and verified in a scratch worktree. **No push, no PR** |
| `flutter test` | ✅ **72 passed, 0 failed** — includes Colin's 13 `swap_pair_drift_test.dart` |
| `flutter analyze --no-pub --fatal-warnings --no-fatal-infos` | ✅ exit 0; 0 errors, 0 warnings (780 info-level, pre-existing) |
| Scope | Merge + scanner fix + two test files. The pre-existing dirty working tree, local branches and refs were left untouched |

## [2026-10-01] Swap-pair drift: 10 DeXFG pairs rendered as `PAIR_<n>`

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 90 | `SwapInfo.pairName` (`swap_daemon_client.dart`) carried a private 0-11 id table. Pairs with ids ≥ 12 — GLEEC(12), RHC(13), AVAX(14), CRO(15), BOB(16), UNI(18), XPL(19), PLS(23), MON(25), OP(26) — resolved to `PAIR_12`..`PAIR_26`, so **10 of the 22** DeXFG pairs lost name, colour, icon, decimals and explorer link, and their Direct-tab filter chips could never match. Now derived from `SwapPairSdk` | opencode | 2026-10-01 | ✅ done |
| 91 | `POLYGON` vs `POLY` key mismatch: three emitters returned `'POLYGON'` (`swap_daemon_client.dart`, `daemon_event_bus.dart`, `dex_cubit._pairNameForChain`) while every `ChainInfo` map is keyed `'POLY'`. Dead explorer link, dead POLY filter chip, default 7-decimal formatting on Polygon. All three now emit `'POLY'` | opencode | 2026-10-01 | ✅ done |
| 92 | `DaemonEventBus._extractPairName` had the same 0-11 table *and* a duplicate inline 12-entry `explorerTx` map. Now derives from `SwapPairSdk` and delegates to `ChainInfo.explorerTxUrl`, so there is one explorer map rather than two | opencode | 2026-10-01 | ✅ done |
| 93 | `ChainInfo.explorerTx` was missing 7 wired swap chains. Added OP (`optimistic.etherscan.io`), PLS (`scan.pulsechain.com`), MON (`monadscan.com`), UNI (`uniscan.xyz`). **GLEEC, RHC and XPL deliberately left absent** — no authoritative explorer URL exists in-repo and a wrong one in a wallet is a phishing risk, so they are pinned as known gaps in the new test instead of guessed | opencode | 2026-10-01 | ✅ done (3 gaps tracked by test) |
| 94 | `ChainInfo.ptlc` had no descriptor for KMD or DCR despite both being wired `SwapPairSdk` pairs; added. Also `gleec.png` was referenced but absent (sourced from the suite dashboard's copy) and `chains.yaml` pointed `rsk` at a non-existent `rsk.png` (corrected to `rootstock.png`); registry regenerated | opencode | 2026-10-01 | ✅ done |
| 95 | `gen_chains.dart --check` existed but ran in **no** CI job — the manifest could drift from `chain_registry.g.dart` undetected. Added a "Chain registry is in sync with chains.yaml" step to the `analyze` job in `fuego-wallet-ci.yml` | opencode | 2026-10-01 | ✅ done |
| 96 | New `test/swap_pair_drift_test.dart` (13 tests) locks the fix: ids match C++ `SwapTypes.h` verbatim, `pairName` never falls back to `PAIR_<n>`, the ten previously-broken ids are named individually, every swapable chain has colour/icon/decimals/PTLC, referenced icon assets exist on disk, explorer coverage matches the explicit known-gap set, and `ChainInfo.swapableChains == SwapPairSdk` tickers | opencode | 2026-10-01 | ✅ done |
| 97 | `AGENTS.md` was stale: claimed 12 `SwapPair` values (29 — 25 registered, 4 staged) and listed POLYGON as missing from four C++ tables (it is present in all four upstream). Replaced the Known Issues list with the four *silent* failure modes (`MAX_PAIR_INDEX`, `DOT` loop sentinels, `ctrDivisor` defaulting to a plausible-wrong `1e8`, the 12-char parse guard) and the stale `swapxfg` / dashboard / `swap_config.example.json` / orphan `CLV/` facts. Left the Rust SDK's "12 pairs" line alone — verified accurate | opencode | 2026-10-01 | ✅ done |

### Sign-off

| Check | Result |
|-------|--------|
| `flutter analyze --fatal-warnings --no-fatal-infos` | ✅ 0 errors, 0 warnings, exit 0 (781 infos, all pre-existing) |
| `flutter test` | ✅ 72/72 (59 pre-existing + 13 new) |
| `dart run tool/gen_chains.dart --check` | ✅ up to date (33 chains) |
| Not touched | `rust-fuego-wallet/fuego-sdk/fuego-crypto/src/ring.rs` and the untracked `ownerbound_vectors*` are pre-existing unrelated working-tree changes — deliberately left alone |
| Source changes in this entry | 6 files + 1 new test + 1 icon asset + CI step + AGENTS.md |

## [2026-10-01] OKOC valise-daemon audit continuation (local index, no source change)

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 85 | The **local** git index held `rust-fuego-wallet/src/walletd.rs` as a byte-exact revert of `ebc6b8a` ("harden walletd password handling + seed perms"). If committed it would have restored a literal `"fuego"` default (ignoring the SecureStorage password Dart passes as `WALLETD_CONTAINER_PASSWORD`/`WALLETD_PASSWORD`) and re-exposed the password via `ps` (CWE-214) — ADV-03, weighted 9.4/10 in the 2026-09-16 guardian audit. Confined to the local index; restored locally, then verified the remote tip already carries the hardened file byte-identically | opencode | 2026-10-01 | ✅ done (no remote change needed) |
| 86 | `chain_registry.g.dart` differed from the pre-branch baseline by 10 lines (`tier: wallet` → `tier: swap` for op, avax, cro, monad, xpl, pls, uni, rh, bob, gleec). Confirmed intentional: the matching change is in `chains.yaml` and matches the branch's swap-chain commits (`1ab5eee`, `67df1af`). `gen_chains.dart --check` passes on the tip. The stale copy was the local branch, not the tip — no fix applied | opencode | 2026-10-01 | ✅ done (false positive) |
| 87 | `web/icons/Icon-*.png` (referenced by `web/index.html:27`, `web/manifest.json`) present on the tip; `setup.sh` (Sideloadly/mitmproxy GSA sideload workaround) never tracked on the tip. Neither needed restoring | opencode | 2026-10-01 | ✅ done (no change needed) |
| 88 | Discarded local commit `c10a4bc` (kept as `backup/c10a4bc-redundant-squash`): it re-squashed 28 commits already on the branch — including the `origin/master` merge `698900e` and tip `db0d4d1` "walletd: serve the vault wallet, not a key of its own" — and held the pre-tier-promotion `chain_registry.g.dart`. Pushing it would have removed 33,866 lines | opencode | 2026-10-01 | ✅ done |
| 89 | `fuego-suite` submodule was uninitialized, so `fuego-ffi/build.rs:85` panicked and `cargo check` exited 101. Initialized to the recorded pin `524454dd` (an interrupted earlier attempt had left it on unpinned `master` `a36eccb`) | opencode | 2026-10-01 | ✅ done |

### Sign-off

| Check | Result |
|-------|--------|
| `cargo check` | ✅ exit 0 (4 pre-existing C warnings in suite `slow-hash.c`: unused `tmp` ×2, `aligned_malloc`, `aligned_free`) |
| `flutter analyze` / `dart analyze` | ✅ 0 errors, 0 warnings (779 infos) |
| `flutter test` | ✅ 59/59 |
| `dart run tool/gen_chains.dart --check` | ✅ up to date (33 chains) |
| Source changes in this entry | none — investigation, submodule init, and changelog only |

## [2026-09-26] PR #12 CI and review fixes

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 67 | iOS archive had no `fuego_*` symbols: release links dead-strip, and ld64 does not keep a main executable's unreferenced globals. Added `-Xlinker -export_dynamic` next to each `-force_load` | claude | 2026-09-26 | ✅ done (verified by CI) |
| 68 | Runner build phase "Build fuego-ffi" (`scripts/build-ios-ffi.sh`) builds the Rust slice for the active SDK/arch; clean Xcode/flutter builds no longer need a manual cargo step (review #7) | claude | 2026-09-26 | ✅ done |
| 69 | Android natives: cargo-ndk 4.1.2 could not link against NDK r25b (`crtbegin_so.o`, `-llog`). Use the runner's preinstalled NDK (27.x), which master's green builds used | claude | 2026-09-26 | ✅ done |
| 70 | walletd JSON-RPC: the `is_wallet_method` allowlist omitted the sub-address methods and several handled aliases (`getHealth`, `transfer`, `send_heat`, `create_afk_lock`, `heat_cd`, ...), which returned "unknown method". Removed it; the handler is the only list, and unhandled names fall through to the fuegod proxy. Dropped the placeholder zero-APY arm so `cd::apy` still reaches fuegod (review #4) | claude | 2026-09-26 | ✅ done |
| 71 | Outputs whose `get_o_indexes` failed keep global index 0 and could never be spent or swept; retried every sync round (review #3) | claude | 2026-09-26 | ✅ done |
| 72 | Zero 8-byte stratum target rejected (-2) (review #8) | claude | 2026-09-26 | ✅ done |
| 73 | Core client wallet port follows mainnet/testnet switches when the local proxy runs (review #2) | claude | 2026-09-26 | ✅ done |
| 74 | Backgrounding locks through `WalletProvider.lockWallet()` (clears cached data), and resuming routes to `PinEntryScreen` when a PIN is set (review #5) | claude | 2026-09-26 | ✅ done |
| 75 | Linux launcher symlink pointed at "Fuego Valise" (display name); the binary is `fuegowallet` (`BINARY_NAME`). Bundle step reads it from CMakeLists and checks the link resolves; flatpak fixed too (review #6) | claude | 2026-09-26 | ✅ done |
| 76 | `unified` is required: the desktop build fails without it, and bundling requires all four backends (review #1) | claude | 2026-09-26 | ✅ done |
| 77 | Main CI Analyze passed `--fatal-warnings` but infos were still fatal by default (red on master too); added `--no-fatal-infos` as the step's comment intends | claude | 2026-09-26 | ✅ done |
| 78 | Suite's CMake adds `-march=native` to Crypto whenever `CI`/`GITHUB_*` is set at configure; release `fuegod`/`xfg-swapd` could SIGILL on user CPUs older than the runner, and the cached wire-check build did SIGILL on another runner. Desktop builds and the wire check now configure with those vars unset; cache key bumped | claude | 2026-09-27 | ✅ done |
| 79 | Android export check used `readelf -s --dyn-syms \| grep -q` under pipefail: grep exits on the match, readelf takes SIGPIPE (141), the step failed with the symbol present. Now `--dyn-syms` only, full read | claude | 2026-09-27 | ✅ done |
| 80 | iOS symbol check failed on the debug simulator build: Xcode `ENABLE_DEBUG_DYLIB` puts app code in `Runner.debug.dylib`. The script now includes it when present | claude | 2026-09-27 | ✅ done |
| 81 | walletd ran on its own random `master_seed.bin`: GUI balance (`scan_balance` ignored the keys), sends, history and sub-addresses were that key's, not the vault's. walletd now starts with `--await-wallet`; the app sends the vault seed (`open_wallet`) after unlock and `close_wallet` on lock; per-wallet state dirs with a wallet-id guard; `scan_balance` checks keys (409) | claude | 2026-09-29 | ✅ done |
| 82 | Existing `master_seed.bin` wallet is synced as the legacy wallet and swept into the vault wallet from the receive screen (`get_legacy_wallet`, `sweep_legacy_wallet`, 50 inputs per tx); file kept | claude | 2026-09-29 | ✅ done |
| 83 | Sync wrote the top block hash per block but the height/outputs per batch: quitting mid-batch skipped blocks for good. Hash and state now written in one sled batch; scanner skips outputs already held or spent (re-scan idempotent) | claude | 2026-09-29 | ✅ done |
| 84 | Sub-address list reconciled with walletd's (labels and hidden entries kept by address); legacy sub-addresses re-registered per opened wallet; stale pre-`open_wallet` walletd is restarted instead of reused | claude | 2026-09-29 | ✅ done |
| 90 | Commitment outputs (HEAT, LP, swap receipts, CDs) were built with the legacy key, spendable by the sender and any view-key holder (`send_heat` even discarded the recipient's spend key). Builders now emit owner-bound keys `derive_public_key(D, i, B)` (suite `keyderiv` parity); scanner matches owner-bound via the sub-address table, falls back to the legacy form | claude | 2026-10-02 | ✅ done |
| 91 | Byte-for-byte C++/Rust vectors from keyderiv (primary + sub-addresses, 5 indices, legacy); Rust-built mint and HEAT-send txs parse and round-trip in suite's production parser with matching hashes | claude | 2026-10-02 | ✅ done |
| 92 | Every SDK builder seeded the tx secret r = Hs(seed ‖ inputsHash) with the sender's view **public** key; anyone holding the sender's address could recompute r, link the sender's txs and test outputs against known addresses. Builders now take the view secret (suite `generateDeterministicTransactionKeys`). `get_tx_proof` tries the secret seed, then the public seed for txs sent before the fix (it produced invalid proofs for every Rust-built tx). Pinned hashes regenerated; suite's C++ parser round-trips each | claude | 2026-10-03 | ✅ done |
| 93 | `send_heat`, `create_cd`/`heat_cd`, `claim_cd`, `rollover_cd` paid the fee out of HEAT. suite's `pushBlock` (v10+) conserves HEAT exactly; the mempool sums both assets and accepted them, then any block including one was invalid. New `build_commitment_spend_xfg_fee_transaction`: XFG key inputs pay MINIMUM_FEE. `claim_cd` paid CDs out as XFG (rejected); it now returns principal + interest as HEAT bills. GUI shows the HEAT send fee as 0.0008 XFG | claude | 2026-10-03 | ✅ done |
| 94 | 8 HEAT epoch-to-epoch auto-roll CD (900-block term) removed from walletd and the GUI: suite rejects terms below 6 epochs and keeps auto-roll off until v13. 8 HEAT is the minimum CD amount with normal terms | claude | 2026-10-03 | ✅ done |
| 95 | `docs/IOS_WALLETD_FFI_SCOPE.md` rewritten: run walletd's axum server in-process on iOS (FFI start/stop in `fuego-ffi` behind a `walletd` feature) instead of wrapping 39 methods; prerequisite token auth on walletd for all platforms | claude | 2026-10-03 | ✅ plan |
| 96 | Not fixed, found: walletd accepts any local caller (only a `Host` check); while a wallet is open any local process, or any Android app with INTERNET, can call `send_transaction`. Plan step 1 in the iOS scope doc | claude | 2026-10-03 | ⏳ open |
| 97 | Not fixed, suite consensus: commitment rings mix terms of the same amount and `classifyInputAsset` classifies by the first ring member, so a HEAT spend whose lowest-index decoy is an LP or pool output is misclassified; `fee_summary` adds the combined-asset fee, so treasury burns and HEAT→XFG swap deltas are paid to the miner as XFG. Both are in keyderiv's Part 2 (asset accounting), not started | claude | 2026-10-03 | ⏳ open (suite) |

### Sign-off

| Check | Result |
|-------|--------|
| `cargo test --workspace` | ✅ 109 passed (after rows 92–94) |
| `check_ffi_bindings.py --strict` | ✅ clean |
| `flutter analyze --fatal-warnings --no-fatal-infos` / `flutter test` | ✅ / ✅ 59 |
| `dart format --set-exit-if-changed lib/ test/` | ❌ 94/108 files, same on master; not reformatted in this PR |
| iOS link, Android NDK link, desktop bundles | — CI on the PR |

## [2026-11-10] FV-09: network-aware address prefix

FFI and vault address creation no longer hardcode the mainnet prefix. `fuego_make_address_for_network` and `fuego_vault_get_address_for_network` take a testnet flag. Dart threads it through, and the vault service re-derives the cached address when the provider switches network. Mainnet still starts with `fire`, testnet with `TEST`.

## [2026-11-27] F9: alias owners are funsa subaddresses (spec: suite docs/developer/funsa-subaddress-rollout-plan.md 4.4)

| # | Task | Owner | Date | Status |
|---|------|-------|------|--------|
| 1 | `dart format` applied by hand to the FV-09 signatures in `lib/ffi/fuego_native.dart` (this branch did not touch the file; master has the same format failure) | claude | 2026-11-27 | DONE, CI to confirm |
| 2 | SDK scanner: alias owners (0, `ALIAS_MINOR_BASE` + k) scanned in their own lookahead window, window slides on use and after restore; `subaddress()` refuses minors at or above the base | claude | 2026-11-27 | DONE, CI to confirm |
| 3 | walletd: `next_alias_owner` returns the lowest k not held and not already an alias owner on chain; `register_alias` and `next_alias_owner` refuse below block major 12 (read from `/getinfo` `block_major_version`) | claude | 2026-11-27 | DONE, CI to confirm |
| 4 | Dart: alias screen asks walletd for the owner instead of creating a payment subaddress | claude | 2026-11-27 | DONE, CI to confirm |
| 5 | Building the 0xEA registration (`addressHash = H(D ‖ C)` of the owner) | claude | 2026-11-27 | TODO: `register_alias` still returns the Phase 7 error after the v12 check |
| 6 | Pin fuego-suite to master `3afe5ebf` (PR #83 merged). `src/crypto` and `hash-ops.h` unchanged since the old pin `165ec97a`; `CryptoNoteFormatUtils.cpp` diff has no `longhash` change | claude | 2026-11-27 | DONE, CI to confirm |

### Sign-off

| Check | Result |
|-------|--------|
| `cargo test` | CI |
| `dart format --set-exit-if-changed lib/ test/` | CI |
