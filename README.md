# Kelvotem Reserve Market

A prototype Uniswap v4 hook that lets a holder of the Aave V3 USDC StataToken (`waEthUSDC`) sell it for USDC from a prefunded reserve when direct redemption through Aave is constrained, for example when the Aave USDC reserve is paused or has no free liquidity.

Scope of this prototype: Ethereum mainnet fork only, one pair (StataToken / USDC), exact-input swaps only. It uses the live Aave USDC StataToken and the live v4 PoolManager. Nothing is deployed to mainnet and no keys are involved.

## How it works

- `src/ReserveHook.sol`: a v4 hook with `beforeSwap`, `afterSwap` and `beforeSwapReturnDelta`. It accepts only the pool key (USDC, StataToken, LP fee 0, tick spacing 1, this hook) and reverts `WrongPool` for any other. It takes the full exact-input amount through its before-swap delta and pays the output from the vault, so the pool needs no liquidity. `afterSwap` reverts if vault value fell or if StataToken exposure rose above the limit. Each swap may also use at most half of the pre-trade inventory value (USDC plus StataToken converted to USDC, including PoolManager claims), measured as the input value: `convertToAssets(amountIn)` for StataToken input and `amountIn` for USDC input. This caps one pricing calculation, not the total across swaps: several swaps in one transaction can move more than half of the inventory (`test_capIsPerSwapNotAggregate`).
- Protocol fee: because the hook takes the whole swap through its before-swap delta, the PoolManager computes no protocol fee itself. The hook reads the pool's protocol fee for the swap direction from `slot0` (lower 12 bits for USDC to StataToken, upper 12 bits for StataToken to USDC, in pips of 1,000,000), charges `ceil(grossOutput * fee / 1e6)` out of the output, and sends it to the TokenJar named by the PoolManager's fee controller (`protocolFeeController().TOKEN_JAR()`, looked up on every fee-paying swap, not cached). The vault pays the gross output, so LP value is unchanged by the fee, and the recipient gets the net output. The zero-output check and the router's minimum apply to the net output. This follows Uniswap's custom-accounting `ProtocolFees` (`v4-hooks-public`, `src/aggregator-hooks/ProtocolFees.sol`) with two differences: the stored fee is used as is (no multiplier), and if the fee is nonzero but the controller names no TokenJar (no code, a reverting or malformed `TOKEN_JAR()` answer, or the zero address) the swap reverts with `ProtocolFeeRecipientUnavailable` instead of waiving the fee. See `AUDIT.md` for the full comparison. A zero fee needs no lookup. The hook does not implement `protocolFeeFlags()`, so the live fee policy gives this pool a fee of 0 unless governance sets one.
- `src/InventoryCurve.sol`: a pure library. The price is the StataToken exchange rate less a spread. The spread is charged on every unit of the trade at the inventory level that unit moves the reserve to, so the cost of a trade is the integral of the marginal spread over the trade. The marginal spread is `baseBips + slopeBips * level`, capped at `maxBips`, and flat once the level reaches 1. The integral is computed in closed form, piece by piece, including the point where the spread reaches the cap.
The inventory level of a trade is the value of the asset the reserve receives (StataToken value when the reserve buys StataToken, USDC when it sells it) divided by LP capital, which is `vault.totalShares()`. Trading does not change LP capital, and an LP withdrawal scales it together with the inventory. The reserve receives the whole input of a swap, so the level moves by exactly the input, and the cost of one large order equals the cost of the same input split into several orders, up to integer rounding. Split comparisons assume no other state change in between, such as redemptions, LP withdrawals or exchange-rate moves. The tests enforce a regression threshold of three units per part plus three. That threshold is set from measurements and is not a proven bound. This level is not the share of inventory value that the exposure limit uses. The two differ when the vault's value differs from its LP capital, for example after retained spreads or StataToken yield. The constructor requires `baseBips <= 10`, `slopeBips <= 500` and `baseBips <= maxBips < 10000`. Those two limits are provisional: they mark the region that has been measured, not a region with a proven bound.
- `src/ReserveVault.sol`: holds the USDC and StataToken. Only the immutable `bootstrapFunder` (set in the constructor) can deposit, only while the vault has no shares, and never to the zero address. LPs withdraw a proportional mix of both tokens. `redeemAvailable()` redeems StataToken through Aave up to `maxRedeem`. A guardian can pause trading. The owner sets exposure and trade-size limits.
- `src/ReserveRouter.sol`: the exact-input entry point for the pool. `swapExactInput(key, zeroForOne, amountIn, amountOutMinimum, recipient, deadline)` pays from `msg.sender`, so it cannot spend another account's approval, and sends the output to an explicit `recipient`. It reverts with `Expired` after the deadline, `TooLittleReceived` if the output is below `amountOutMinimum`, and `ZeroOutput` if the output is zero. The hook also rejects zero-output trades. ERC-20 tokens only.

Swap input arrives at the vault as ERC-6909 claims on the PoolManager, because the swapper's tokens are not in the manager while the hook runs. `settleClaims()`, `withdraw()` and `redeemAvailable()` turn claims into tokens, and a swap that pays out of claims redeems them inline.

## Run the fork tests

Requires Foundry and an Ethereum mainnet RPC URL. A free public endpoint works, and it follows the latest block. An archive endpoint is only needed if you want to pin a block.

```
git clone --recurse-submodules <this repo>
cd kelvotem-reserve-market
forge build
forge test --fork-url https://ethereum-rpc.publicnode.com
```

The fork tests fail in `setUp` with a clear message if the fork is missing. The curve tests do not need an RPC.

Fork tests pause and unpause the Aave USDC reserve by impersonating Aave's ACL admin. This only changes the local fork.

## Deploy and simulate on a local fork

`script/ReserveMarket.s.sol` mines a salt so the hook address carries the flag bits for `beforeSwap`, `afterSwap` and `beforeSwapReturnDelta` (`HookMiner`), then deploys `ReserveVault`, `ReserveHook` and `ReserveRouter` against the live Ethereum PoolManager, USDC and Aave USDC StataToken, and initialises the pool. Neither command needs a private key. Do not use `--broadcast` against a mainnet RPC: this is an unaudited prototype.

Run the whole cycle in-process on a fork (bootstrap deposit, a swap that sells StataToken for USDC, redemption of the vault's StataToken through Aave, a full LP withdrawal). Nothing is broadcast:

```
export ETH_RPC_URL=https://ethereum-rpc.publicnode.com
forge script script/ReserveMarket.s.sol --sig "simulate()" --fork-url $ETH_RPC_URL -vv
```

It prints the mined hook address and salt and the amounts at each step, and it reverts if a check fails: the hook address flags, a paid swap, a non-zero redemption, zero shares and an empty vault at the end, and a funder that gets back at least the deposit. The same function runs as a test, `test/ReserveMarketScript.fork.t.sol`.

Deploy to a local fork node, which uses anvil's built-in test account and never a real key:

```
anvil --fork-url $ETH_RPC_URL --port 8545 &
forge script script/ReserveMarket.s.sol --sig "run()" \
  --rpc-url http://127.0.0.1:8545 --broadcast --unlocked \
  --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 -vv
```

`run()` deploys through the CREATE2 proxy (`0x4e59b44847b379578588920cA78FbF26c0B4956C`). The broadcaster becomes the vault owner and calls `setHook`. Optional environment variables: `GUARDIAN` and `BOOTSTRAP_FUNDER` (default: the broadcaster), and `BASE_BIPS`, `SLOPE_BIPS`, `MAX_BIPS` (default 10, 90, 200). The values are checked by the same limits as the constructor. Afterwards, `cast call <vault> "hook()(address)"` should return the printed hook address, and the hook address should end in `...c8`.

## What the tests check

- The hook is etched at an address with the correct flag bits.
- A supplier sells StataToken for USDC while Aave redemption reverts.
- Liquidity exhaustion (`test/AaveLiquidityExhaustion.fork.t.sol`): the supplier first gets StataToken by depositing USDC through the StataToken (shares checked against `previewDeposit`). Then, with the Aave USDC reserve active and unpaused, a WETH-backed borrower borrows all free USDC (the test lifts the WETH supply cap and the USDC borrow cap on the fork only). `maxRedeem` is zero and a direct StataToken redemption reverts, but a supplier still sells StataToken to the reserve for USDC. After a partial repayment the vault redeems exactly `maxRedeem`, and after full repayment it redeems the rest and the LP exits whole. Solvency, claim backing and exactly proportional withdrawals are checked after every step. Each LP withdrawal is checked against the LP's actual balance increases and against the entitlement computed from the vault's raw token and claim balances.
- Protocol fee (`test/ProtocolFee.fork.t.sol`): fees are set through the live mainnet `V4FeeAdapter` (fee-setter override, then `triggerFeeUpdate`). The gross output is measured by the same swap at a zero fee, and the expected fee is computed in the test. Covered: zero fee, a nonzero fee in both directions, different fees per direction, small trades and rounding up, a 64-run fuzz over both rates and sizes, a net output of zero (rejected), the router minimum failing because of the fee, a fee change between swaps, a controller with no TokenJar (zero address, no `TOKEN_JAR`, zero `TOKEN_JAR`, a short answer, a word that is not an address), which reverts with `ProtocolFeeRecipientUnavailable` with a nonzero fee and is not consulted with a zero fee, and a failed lookup that leaves every balance, claim and share unchanged while the LP can still withdraw and redeem, with swaps restored once the controller is. Each swap checks the payer, recipient and TokenJar balances, the vault's input and output, that vault value did not fall, that PoolManager balances net of vault claims are unchanged, and that nothing accrues in `protocolFeesAccrued`. With the fee handling removed, 10 of these 14 tests fail (the four that pass are the zero-fee, live-policy and control tests). Three further tests reject other pool keys with the same tokens and hook (LP fee 3000 with tick spacing 60, LP fee 3000 with tick spacing 1, LP fee 0 with tick spacing 60) in both directions with `WrongPool`, check that nothing changed, and check that the canonical pool still pays its fee. A hookless control pool with the same fee accrues 0.1% of the input and the adapter collects it to the TokenJar.
- Output narrowing (`test/OutputCastBoundary.t.sol`, no RPC): with stand-in tokens on a local PoolManager and a zero spread, a net output of exactly `int128.max` is paid, and `2^127` and `2^128 + 5` revert with `SafeCastOverflow` before the vault pays anything or the PoolManager settles or mints.
- Universal Router (`test/UniversalRouter.fork.t.sol`): the deployed Universal Router 2.1.2 (`0x23617e59A5925b2A4Bf75d73ff6711cD0b29De85`) with Permit2, command `V4_SWAP` and actions `SWAP_EXACT_IN_SINGLE`, `SETTLE_ALL`, `TAKE`, empty hookData. Both directions with and without a protocol fee: the payer is debited exactly the input, the recipient gets the net output, the TokenJar gets the fee, and the router keeps nothing. A minimum equal to the gross output reverts with `V4TooLittleReceived`. Exact output through the router reverts with the hook's `ExactOutputUnsupported`.
- Stateful accounting (`test/StatefulAccounting.fork.t.sol`): a scripted lifecycle (sales while Aave is paused, claim settlement, a buy, a partial LP withdrawal, recovery, redemption and full exit), rejected swaps that must leave state unchanged, and a fuzzed sequence test: 40 runs of 24 random steps each (swaps in both directions, settlement, redemption, Aave pause toggles, partial withdrawals), checking after every step that the hook and router hold nothing, share bookkeeping is exact, and value including payouts does not fall beyond rounding. It ends with recovery and a full exit. This is a sequence test written as a fuzz test, not a Foundry invariant campaign with handlers, and not a proof.
- After the reserve is unpaused, the vault redeems and its USDC goes up.
- An LP withdraws a proportional mix of both tokens.
- Only the bootstrap funder can deposit, only into an empty vault, and not to the zero address.
- The router pays the recipient and charges the payer exactly. It reverts on insufficient output, an expired deadline, zero amount, zero recipient and zero output.
- The limits are enforced exactly at each edge and rejected one unit above: base 10 and 11, slope 500 and 501, base plus slope against max, and the half-inventory cap at exact equality (both directions, with claims in the inventory).
- Pure curve: the exact integral in each region (linear, at the cap, past level 1, across the knee), rounding up in favour of the reserve, and a fuzz of 1,000 runs showing that a trade split into 2 to 20 parts costs the same as one trade within one unit per part. The cases that used to show 4.0 and 8.10 bips against a numerical path estimate now match it to 0 units.
- Exact-rational reference for the curve (`test/InventoryCurveReference.t.sol`): cap boundary, level-1 clamp, flat region, zero slope and zero spread, checked against the exact total rounded up once at the end. It covers a boundary sweep (just below, at and just above the cap boundary and level 1, tiny and crossing trades), 2,000 generated exact fixtures, a 20,000-run fuzz, a 30,000-case scan that reports the largest gaps, and a 200,000-run lower-bound fuzz up to capital 1e24.
- Split-order comparison grid (`test/SplitBound.fork.t.sol`): one order against 2, 5, 17 and 33 parts with exactly equal total input, both directions, three starting compositions, 16 curve configurations (base 0 and 10, slope 0, 100, 250 and 500, with a cap that is never reached and with a cap a third of the way up the slope) and three sizes (10,001 units, 40% of the cap, the cap). It asserts a regression bound, not a guaranteed bound.
- The deployment script's `simulate()` runs as a test: the mined address has exactly the required flags, the vault points at the hook, the swap pays less than the StataToken's USDC value but more than 99%, and the vault ends empty with the funder holding at least the deposit.
- Vault value never decreases from trading alone, and the gain is at most the spread cap (fuzzed).
- Unauthorised callbacks and admin calls revert. Paused vault, exposure limit, trade size limit, exact-output, wrong pool and empty inventory are rejected.
- Curve spread is bounded and monotonic (fuzzed).

## Not yet implemented

- No mainnet deployment and no audit. The deployment script is only exercised on a fork or a local fork node. It has no contract verification, no multisig or timelock handling, and no ownership transfer: the broadcaster stays the owner.
- Exact-output swaps are rejected, including through the Universal Router.
- Protocol fees are charged on the output, as in Uniswap's custom-accounting hooks, not on the input as v4-core does for ordinary pools. Whether Uniswap governance expects this denomination for an unclassified custom-accounting pool has not been confirmed.
- If the PoolManager's fee controller is changed to one that does not expose `TOKEN_JAR()` while this pool has a nonzero fee, every swap reverts until the controller is restored or the fee is set to 0.
- The hook does not emit URC-2's `HookSwap` event or implement URC-4's `IALFHook`. Both are discussion drafts, not adopted standards.
- Not allowlisted for Uniswap Labs interface routing. Uniswap's docs say some hooks must be reviewed and allowlisted; the criteria were not read. Universal Router compatibility is tested only for exact-input single-pool swaps on the 2.1.2 router.
- One pair and one chain only. No multi-pool support.
- Pricing uses the StataToken exchange rate only. There is no external oracle, no check that the Aave USDC reserve is healthy, and no handling of a USDC depeg.
- Vault value is measured at the StataToken exchange rate, so unredeemable StataToken is counted at full value.
- No deposits after the first one. The vault has no way to add liquidity without emptying it, and only the bootstrap funder can re-bootstrap it.
- The router is not audited and has no multi-hop, permit or native ETH support.
- LP shares are plain balances, not a transferable token. No withdrawal fee or queue.
- The guardian and owner are single addresses with no timelock or multisig. The hook address is set once and cannot change.
- The hook stores per-swap state in storage and relies on the PoolManager lock for isolation. Gas has not been optimised.
- Fork tests do not pin a block themselves: they use whatever block `--fork-url` gives unless `--fork-block-number` is passed. Recorded validation runs pass a block number; results at other blocks can differ.
- No Foundry invariant campaign with handlers. Multi-step behaviour is covered by the scripted lifecycle and the fuzzed 24-step sequence test in `test/StatefulAccounting.fork.t.sol` (40 runs), which is evidence for the sampled sequences only.
- Maximum observed discrepancy in the tested scenarios: 960 comparisons of one order against a split of the same total input, on a 100,000 USDC reserve. This is not a guaranteed bound. Measured at Ethereum fork block 26556969, run on 2026-12-04:
  - Largest positive gap: 0 units. The split never paid more than the single order.
  - Largest negative gap (the single order paid more) at normal sizes: 76 units, buy from a 30% StataToken start, base 10, slope 250, cap 93 bips, an order of 11,399.999999 USDC (40% of the cap) against 33 equal parts.
  - Largest negative gap on tiny orders (10,001 units): 68 units, on 33 parts.
  - Largest gap above three units per part: 0 in this run.
  - A review run at fork block 26556943 reported 80 units on 33 parts: buy from a 60% StataToken start, base 10, slope 100, cap 43 bips, 20,040.71 USDC. I have not reproduced that case, because the fork block differs. It is within the threshold. Different blocks have different exchange rates, so maxima differ between blocks.
  - Main fork suite, one order against splits (latest block when run): selling 80,000 StataToken, the single order received 95,554,428,357 USDC units, 4 parts 95,554,428,355 and 16 parts 95,554,428,341. Buying with 40,000 USDC, the single order received 33,129,188,603 StataToken units and 8 parts 33,129,188,597.
  - The tests run at the latest block, not a pinned one. The grid asserts a gap of at most three units per part plus 3.
- The 'for any valid parameter set' property is tested, not proven: the fuzz and the grid cover the parameter limits above and the listed inventory compositions and sizes, not every state.
- Several swaps in one transaction can move more than half of the inventory, because the half-inventory cap applies to each swap.
- One pool only: the hook serves exactly the key (USDC, StataToken, LP fee 0, tick spacing 1, this hook). Any other key reverts with `WrongPool`, so a second pool with the same tokens cannot reach the vault or avoid the canonical pool's protocol fee (finding O1 in `AUDIT.md`, resolved).
- Cost rounding: every division inside the integral rounds up when it is inexact. Against an exact rational reference, the cost was never below the exact total rounded up once, in any sample. For capital up to 1e15 it was at most one unit above it (4 of 30,000 sampled cases were one unit above; in all four the exact cost is a whole number and a division by the capital is inexact, for example base 10, slope 0, capital 3, value 1000: exact 1, charged 2). At larger capital the excess grows with the capital, roughly capital / 1e18 units per rounding step: the largest sampled overcharge was 3 units at capital near 1e18, 3,092 at 1e21 and 2,675,564 at 1e24. The reference (`test/InventoryCurveReference.t.sol`) covers the linear region, the cap boundary, the level-1 clamp, the flat region, zero slope, and a zero spread. It was derived separately from the production code and agrees exactly with a second oracle written with Python fractions (`test/reference/gen_cost_fixtures.py`, 2,000 generated cases). Tested domain: base 0 to 10, slope 0 to 500, max up to 9,999, capital 1 to 1e15 (1e24 for the wide scan), inventory up to 3 times capital, value up to 3 times capital. This is evidence for that domain, not a proof. Of the mutations to the integral, rounding the start level down or the trade length down is caught only at capital of roughly 1e21 and above (a dedicated fuzz at capital up to 1e24). Rounding the cap-boundary knee down or the flat rate down is not caught by any test, including 2 million fuzz runs at capital up to 1e24. That means "not detected in this domain", not "harmless" or "equivalent". Moving the cap boundary, removing the level-1 clamp or the flat region, and rounding the final scaling or the linear terms down are all caught.
