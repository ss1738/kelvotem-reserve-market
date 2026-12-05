# Kelvotem Reserve Market: audit candidate notes

Status: unaudited prototype, not deployed. This file describes the code as it is in this
working tree so that a reviewer can scope it. It makes no statement about customers,
committed liquidity, audit arrangements, deployment dates, grant or subsidy eligibility, or
the legal status of any entity. None of those has been verified in preparing this file.

Claims about behaviour are backed by a named test or a line reference. Where something is
inferred from reading code rather than measured, it says so.

## 1. Scope

In scope (Solidity 0.8.26, `via_ir`, optimizer 200 runs, EVM `cancun`):

| File | Lines (non-blank, non-comment; 441 total) | Role |
|---|---|---|
| `src/ReserveHook.sol` | 150 | v4 hook: pricing, custom accounting, protocol fee, post-swap checks |
| `src/ReserveVault.sol` | 154 | holds inventory, LP shares, redemption, admin limits |
| `src/InventoryCurve.sol` | 57 | pure pricing library (integral of a capped linear spread) |
| `src/ReserveRouter.sol` | 72 | exact-input router for this pool |
| `src/interfaces/IStataToken.sol` | 8 | interface |

Out of scope: `script/ReserveMarket.s.sol` (deployment and simulation, never broadcast to
mainnet), everything under `test/`, and all dependencies.

Dependencies (git submodules, exact revisions):

| Path | Repository | Revision | Used for |
|---|---|---|---|
| `lib/v4-core` | https://github.com/Uniswap/v4-core | `bea7f6d1c11cd5dc4f0d5151ffa37a1c239feee6` | PoolManager types and libraries |
| `lib/v4-periphery` | https://github.com/Uniswap/v4-periphery | `0c4e5bd3715ce2e72fd7609a1e2835f8300baf7b` | tests only (V4Router types) |
| `lib/v4-hooks-public` | https://github.com/Uniswap/v4-hooks-public | `2264ac8b023011fdca8fd3422ada172dc10184e0` | `BaseHook`, `HookMiner` |
| `lib/v4-core/lib/solmate` | https://github.com/transmissions11/solmate | `4b47a19038b798b4a33d9749d25e570443520647` | ERC20, SafeTransferLib, ReentrancyGuard, FixedPointMathLib |
| `lib/v4-core/lib/forge-std` | https://github.com/foundry-rs/forge-std | `1de6eecf821de7fe2c908cc48d3ab3dced20717f` | tests only |

Ethereum mainnet contracts the system integrates with (addresses as used in tests):

| Contract | Address |
|---|---|
| USDC | `0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48` |
| Aave V3 USDC StataToken (`waEthUSDC`) | `0xD4fa2D31b7968E448877f69A96DE69f5de8cD23E` |
| Uniswap v4 PoolManager | `0x000000000004444c5dc75cB358380D2e3dE08A90` |
| v4 protocol fee controller (V4FeeAdapter) at time of writing | `0x89A5D5bF00a27D55c02951E49078a5C5771051dB` |
| TokenJar named by that adapter | `0xf38521f130fcCF29dB1961597bc5d2B60F995f85` |
| Universal Router 2.1.2 (tests) | `0x23617e59A5925b2A4Bf75d73ff6711cD0b29De85` |
| Permit2 (tests) | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |

## 2. Architecture and asset flows

One pool: currency0 = USDC, currency1 = StataToken, LP fee 0, tick spacing 1, hook =
`ReserveHook` at an address mined to carry exactly `BEFORE_SWAP | AFTER_SWAP |
BEFORE_SWAP_RETURNS_DELTA` (address ends in `...c8`). The pool itself holds no liquidity.

Exact-input swap (both directions), all inside one `PoolManager.unlock`:

1. Router calls `PoolManager.swap`. PoolManager calls `ReserveHook.beforeSwap`
   (`BaseHook` restricts it to the PoolManager). The hook rejects any key other than
   (USDC, StataToken, fee 0, tick spacing 1, this hook) with `WrongPool` (see section 4).
2. The hook prices the trade (`src/ReserveHook.sol:87-131`): `mid` is the StataToken exchange
   rate conversion of the input, `cost` is the inventory curve integral, and
   `grossOut = mid - ceil(mid * cost / tradeValue)`.
3. Protocol fee (`:132-139`): the directional rate from `slot0` (lower 12 bits for
   zeroForOne, upper 12 for oneForZero, pips of 1e6, at most 1000), `protocolFee =
   ceil(grossOut * rate / 1e6)`, `netOut = grossOut - protocolFee`, reverting `ZeroOutput`
   if `netOut == 0`, then `SafeCast.toInt128(netOut)`. `InsufficientInventory` if `grossOut` exceeds the vault's tokens plus
   claims of the output currency (`:141`).
4. Input: `poolManager.mint(vault, input, amountIn)` (`:144`). The vault receives ERC-6909
   claims; the hook's delta is `-amountIn`.
5. Gross output: `vault.release` redeems the vault's output-currency claims if its token
   balance is short (`src/ReserveVault.sol:179-182`), then `sync`, `vault.payOut(grossOut)`
   to the PoolManager, `settle` (`src/ReserveHook.sol:145-148`). Hook delta `+grossOut`.
6. Fee: if nonzero, `poolManager.take(output, tokenJar, protocolFee)` (`:149-153`). Hook delta
   `-protocolFee`. TokenJar receives tokens immediately.
7. Return delta `(+amountIn, -netOut)` (`:158`). The PoolManager's own swap then runs with
   amount 0 and returns early, so it computes no LP or protocol fee (v4-core `Pool.swap`).
8. Hook deltas, each currency separately:
   - input currency: `-amountIn` (mint to the vault) `+ amountIn` (returned specified delta) `= 0`;
   - output currency: `+grossOut` (settle) `- protocolFee` (take) `- netOut` (returned
     unspecified delta) `= 0`, because `grossOut = netOut + protocolFee`.
   Caller deltas: input currency `-amountIn`, output currency `+netOut`. The narrowing of
   `netOut` to `int128` is checked with v4-core `SafeCast.toInt128` before any effect.
9. `afterSwap` (`:173-187`) reverts if vault value (tokens plus claims, StataToken at the
   exchange rate) fell, or if StataToken exposure rose above `maxStataShareBips`.
10. Router pays `amountIn` from the payer, takes `netOut` to the recipient, and enforces
    `amountOutMinimum` and nonzero output on `netOut` (`src/ReserveRouter.sol:60-87`).
11. `unlock` completes only if every delta is zero. Any revert in steps 1-10 rolls back the
    whole transaction, including the TokenJar transfer.

Measured conservation per swap (`test/ProtocolFee.fork.t.sol`, `_assertCharged`): payer paid
`amountIn`; vault gained `amountIn` (as claims) and paid `grossOut`; TokenJar received
`protocolFee`; recipient received `grossOut - protocolFee`; PoolManager token balances net of
vault claims unchanged; `protocolFeesAccrued` unchanged; hook and router hold no tokens or
claims; vault value did not fall.

Other flows:
- `deposit` (bootstrap only): USDC in, shares 1:1, only by `bootstrapFunder`, only when
  `totalShares == 0`.
- `withdraw`: settles claims, then pays `floor(balance * shares / totalShares)` of each token.
  Not affected by `paused`, the protocol fee, or the fee controller.
- `redeemAvailable` (anyone): settles claims, redeems StataToken through Aave up to
  `maxRedeem`.
- `settleClaims` (anyone): turns claims into tokens.

## 3. Invariants

Enforced on-chain on every swap:
- E1. Vault value (tokens plus claims at the StataToken exchange rate) does not decrease
  across a swap (`NavDecreased`, `src/ReserveHook.sol:181`).
- E2. StataToken share of vault value may not rise above `maxStataShareBips`
  (`ExposureExceeded`, `:185`).
- E3. One swap's input value is at most `maxTradeUsdc` and at most half of pre-trade vault
  value (`:114-115`).
- E4. All PoolManager deltas are zero when `unlock` returns (enforced by the PoolManager).
- E5. For the pool key a swap goes through, a configured nonzero protocol fee is either paid to
  the controller's TokenJar or the swap reverts (`src/ReserveHook.sol`, fee block and
  `_tokenJar`). Only the canonical key can reach the vault, so its fee is the only one that
  applies (section 4).

Authorization (enforced):
- A1. Hook callbacks only from the PoolManager (`BaseHook.onlyPoolManager`).
- A2. `vault.payOut` only from the hook, only to the PoolManager, only USDC or StataToken
  (`src/ReserveVault.sol:169-174`). `vault.release` only from the hook (`:179-182`).
- A3. `vault.unlockCallback` only from the PoolManager (`:184-189`); the PoolManager only calls
  back the account that called `unlock`, which is the vault itself.
- A4. `deposit` only by `bootstrapFunder`, only into an empty vault, never to address 0.
- A5. `setHook` once.
- A6. Only the canonical pool key reaches the vault through the hook (`WrongPool` otherwise).

Tested but not enforced on-chain (evidence, not proof):
- T1. Hook and router keep no tokens or claims after a swap (`StatefulAccounting`, `ProtocolFee`).
- T2. Withdrawals are exactly proportional to the vault's raw balances, and the LP's actual
  balance increase equals the returned amounts (`AaveLiquidityExhaustion`, `StatefulAccounting`).
- T3. Splitting an order does not lower its total cost beyond a measured regression bound
  (`SplitBound`, `InventoryCurve` fuzz).
- T4. Spread cost is never below the exact rational cost rounded up once
  (`InventoryCurveReference`).
- T5. LP value including payouts does not fall across sampled sequences of up to 24 steps
  (`StatefulAccounting.testFuzz_randomSequence`).

Structural facts that matter for review:
- Exactly one LP account per bootstrap cycle: shares are minted only by the bootstrap deposit
  to one receiver and are not transferable.
- The hook stores `_navBefore` and `_shareBefore` in storage between `beforeSwap` and
  `afterSwap` and relies on the PoolManager lock for isolation.

## 4. Resolved code finding

O1 (Medium, resolved). Found 2026-12-05 in the previous candidate (`3bdd5cc`): the hook checked
only the pool's currencies, and it has no `beforeInitialize` permission, so anyone could
initialise another pool with the same currencies and hook (for example LP fee 3000, tick
spacing 60) and swap against the same vault there. That key has its own `slot0.protocolFee`, 0
unless set, so a fee configured on the canonical key could be avoided. Measured on a fork with
a 0.1% fee on the canonical key: a 50,000 StataToken sale through the other key paid the
recipient the full 59,607.052270 USDC gross output and the TokenJar 0. LP value was not affected.

Fix: `_beforeSwap` accepts exactly one key and reverts `WrongPool` for any other, before
pricing or any asset movement. Fields of `PoolKey` and how each is bound:

| Field | Required value | Enforced by |
|---|---|---|
| `currency0` | the configured USDC | explicit check in `_beforeSwap` |
| `currency1` | the configured StataToken | explicit check |
| `fee` | `POOL_FEE = 0` (static, no dynamic-fee flag) | explicit check |
| `tickSpacing` | `POOL_TICK_SPACING = 1` | explicit check |
| `hooks` | this hook | not checked; guaranteed because the PoolManager calls the hook named in the key (`Hooks.beforeSwap` calls `key.hooks`) and `BaseHook` accepts calls only from the PoolManager |

Regression tests (`test/ProtocolFee.fork.t.sol`, with a 0.1% protocol fee on the canonical key):
`test_alternativeKey_fee3000_tick60_rejected` (the reproduced bypass),
`test_alternativeKey_feeChanged_rejected` (fee 3000, tick spacing 1) and
`test_alternativeKey_tickSpacingChanged_rejected` (fee 0, tick spacing 60). Each rejects swaps
in both directions with `WrongPool`, checks that token balances, vault tokens and claims, LP
shares, PoolManager balances and TokenJar balances are unchanged, and then checks that the
canonical pool still trades and pays its fee. Guard mutations, each compiled successfully before
testing: the hook at `3bdd5cc` fails all three; removing only the fee check fails only the
changed-fee test; removing only the tick-spacing check fails only the changed-tick-spacing test.

Adjacent paths (reviewed by reading, not separately tested): the hook's only enabled callbacks
are `beforeSwap` and `afterSwap`; every other `BaseHook` entry point reverts
`HookNotImplemented` and all are restricted to the PoolManager. `afterSwap` runs only after a
successful `beforeSwap` in the same swap. Initialising, adding or removing liquidity and donating
on any key never call this hook and never touch the vault. The vault's `payOut` and `release`
accept only the hook, and its other functions take no pool key. The hook never calls `swap`
itself, so the PoolManager's self-call shortcut does not apply.

## 5. Roles and powers

| Role | Can | Cannot |
|---|---|---|
| Vault owner (set in constructor; no transfer function) | `setHook` once; `setGuardian`; `setLimits(maxStataShareBips <= 10000, maxTradeUsdc any)`. Setting `maxTradeUsdc = 0` halts swaps. | move inventory, change shares, change curve parameters, pause withdrawals |
| Guardian | `setPaused`: blocks swaps (`Paused`) | block `withdraw`, `redeemAvailable`, `settleClaims` |
| Bootstrap funder (immutable) | the only deposit, into an empty vault | deposit while shares exist |
| Anyone | `redeemAvailable`, `settleClaims`, swap through any router | |
| Hook / Router | no admin functions; curve parameters immutable | |

External governance powers (not controlled by this project):
- PoolManager owner: `setProtocolFeeController`. It decides which contract names the TokenJar.
  With a nonzero fee on this pool and a controller that names none, all swaps revert until it
  is fixed (`test_unavailableDestinationRevertsInsteadOfWaiving`); LP withdrawals and
  redemption still work (`test_failedLookupRollsBackAndLpCanStillExit`).
- Fee controller (V4FeeAdapter fee setter and its policy): can set this pool's protocol fee up
  to 1000 pips (0.1%) per direction. The fee reduces what traders receive, not LP value.
- Aave governance: can pause the USDC reserve (blocks StataToken redemption and deposit),
  freeze it (blocks deposit only; redemption still works), change caps, and change rates; the
  tests use the ACL admin to pause the reserve and lift caps on a fork.
- Circle: can blacklist addresses for USDC. A blacklisted TokenJar would make USDC-output swaps
  with a nonzero fee revert (inferred, not tested).

## 6. External dependencies and failure modes

| Dependency | Failure | Effect |
|---|---|---|
| Aave USDC reserve | paused, or fully borrowed | StataToken cannot be redeemed (paused) or only up to the free USDC (borrowed down); the reserve keeps buying StataToken until `maxStataShareBips`; LPs may be paid partly in StataToken. Tested: `AaveLiquidityExhaustion`, `StatefulAccounting`. |
| Aave USDC reserve | frozen | new StataToken deposits are blocked; redemption is unaffected (measured on a fork, 2026-12-05), so the vault's `redeemAvailable` and holders' direct exits keep working |
| Aave loss socialised to suppliers | StataToken value falls | inventory valued at the exchange rate falls with it; no oracle or haircut. Not tested. |
| StataToken exchange rate | used as the only price | no external oracle, no depeg handling |
| USDC | depeg, blacklist | not handled |
| PoolManager fee controller | missing or malformed `TOKEN_JAR()` with nonzero fee | swaps revert with `ProtocolFeeRecipientUnavailable`; withdrawals unaffected |
| v4 fee policy upgrade | upstream `protocol-fees` main (`f89f9bc`) replaces flag families with ERC-165 rulesets | the hook reads only `slot0`, so it should be unaffected; inferred from reading, not tested against the new policy |

## 7. Book value versus realisable value

`vault.nav()` and the on-chain checks value StataToken at `convertToAssets` (Aave's liquidity
index). That is book value. When Aave has no free USDC, StataToken cannot be redeemed at that
value, and its realisable value on a secondary market may be lower. Consequences:
- E1 (no value decrease) is a book-value check. A swap that buys StataToken during a
  liquidity crunch passes E1 even if the StataToken could only be sold below book.
- LP withdrawals are paid in kind. An LP exiting during a crunch receives StataToken at book
  value and bears the redemption delay.
- The pricing spread (capped at `maxBips`) is the only compensation for that risk. The
  default cap is 200 bips (2%).

## 8. Test coverage (85 tests in 11 files, all passing at fork block 26563420)

| File | Tests | Kind |
|---|---|---|
| `InventoryCurve.t.sol` | 15 | unit and fuzz (up to 2,000 runs) on the pure curve |
| `InventoryCurveReference.t.sol` | 10 | exact-rational reference, fixtures checked against Python fractions, fuzz up to 200,000 runs |
| `ReserveMarket.fork.t.sol` | 17 | fork: swaps, router, limits, auth, LP, redemption, one-trade NAV fuzz |
| `SplitBound.fork.t.sol` | 10 | fork: split-order grid, half-inventory cap edges |
| `StatefulAccounting.fork.t.sol` | 3 | fork: scripted lifecycle, rejected swaps change nothing, fuzzed 24-step sequences (40 runs) |
| `AaveLiquidityExhaustion.fork.t.sol` | 1 | fork: genuine liquidity drain by borrowing, supplier deposit path, partial and full repayment |
| `ProtocolFee.fork.t.sol` | 17 | fork: fee amounts, rounding, directions, fuzz (64 runs), destination failures, rollback, control pool, alternative pool keys rejected |
| `UniversalRouter.fork.t.sol` | 4 | fork: deployed Universal Router 2.1.2, both directions, fee, minimum, exact-output rejection |
| `ReserveMarketScript.fork.t.sol` | 1 | fork: deployment script simulation incl. hook address mining |
| `ReserveMarketScriptParams.t.sol` | 4 | unit and fuzz on script parameter parsing |
| `OutputCastBoundary.t.sol` | 3 | local PoolManager with stand-in tokens: net output at `int128.max` paid, `2^127` and `2^128 + 5` rejected before any effect |

Mutation evidence: replacing the hook with the version without fee handling made 10 of the 14
protocol-fee tests fail (measured before the three pool-key tests were added). Removing either
pool-key check fails the matching pool-key test (section 4). The pricing-curve mutation results are listed in `README.md`
(two rounding mutations are not detected by any test).

## 9. Unproved properties and known limitations

- No formal verification, no Foundry invariant campaign with handlers. Fuzz and sequence tests
  sample the state space; they are not proofs.
- Split-order cost is bounded by a measured regression threshold, not a proven bound.
- Two curve rounding mutations (knee and flat rate rounded down) are not detected by any test.
- `int128` narrowing: `amountIn` is checked against `int128.max` (`AmountTooLarge`) and `netOut`
  is converted with v4-core `SafeCast.toInt128` before any effect (`SafeCastOverflow`).
  `test/OutputCastBoundary.t.sol` covers `int128.max` (paid), `2^127` and `2^128 + 5` (reverted
  before any payout, mint or settle) with stand-in tokens. Before this check, the PoolManager's
  own checked cast in `settle` reverted the same swaps, but only after the vault had paid out
  within the reverted transaction.
- The per-swap half-inventory cap does not limit several swaps in one transaction.
- Exact-output swaps are rejected, including through the Universal Router.
- One pair, one chain, one LP account per bootstrap cycle, no further deposits.
- Owner and guardian are single addresses; the owner cannot be transferred.
- The hook emits `ProtocolFeesCollected` but not URC-2 `HookSwap`, and does not implement
  URC-4 `IALFHook` (both are discussion drafts).
- Gas cost of the per-swap fee lookup has not been measured separately.

## 10. Protocol fee: implementation versus the official helper

Reference: `lib/v4-hooks-public/src/aggregator-hooks/ProtocolFees.sol` at `2264ac8`
(unchanged on `main` at `62eb555` apart from a SafeCast on the return value).

| Point | Official `ProtocolFees` | This hook |
|---|---|---|
| Rate source | `getSlot0(poolId).protocolFee`, directional 12-bit half | same |
| Multiplier | `rate * protocolFeeMultiplier` (25 in `BaseAggregatorHook`) | none (1x) |
| Side | unspecified currency (output for exact input) | same; exact input only |
| Rounding | `mulDivRoundingUp(unspecified, rate, 1e6)` | `mulDivUp(grossOut, rate, 1e6)` |
| Destination | `protocolFeeController().TOKEN_JAR()`, cached in storage, re-polled when zero | looked up on every fee-paying swap, not cached |
| Zero rate | no lookup, no fee | same |
| Destination unavailable | fee waived (returns 0) | swap reverts `ProtocolFeeRecipientUnavailable` |
| Malformed answer | not handled separately | treated as unavailable (tested) |
| Self-classification | `protocolFeeFlags()` returns `1 << 11` | not implemented |

Why no multiplier: the multiplier is a constant of Uniswap's aggregator hooks, and the live fee
policy pairs it with a family of its own (flag rule `1 << 11` maps to family 11, whose default
is 40 pips each way, i.e. 1000 pips after the 25x multiplier; measured with `cast` on
2026-12-05). This hook is not in that family and the policy has no rule for it, so there is no
documented scale to apply. Using the stored rate as is gives it the meaning it has in v4-core:
pips of the swap amount. This reasoning is an inference from the code and the live
configuration; the pinned code does not document why 25 was chosen.

Input side versus output side: they are not the same. v4-core charges the protocol fee on the
input, before pricing, and rounds it down. This hook charges it on the output, after pricing,
and rounds it up. In value terms the output-side fee is the rate times the value the trader
receives, which is smaller than the rate times the input value by the rate times the spread
(inferred from the formulas). The fee also does not move the inventory level used for pricing.

## 11. Open external questions

1. Protocol fee treatment: does Uniswap governance intend a fee for this kind of
   custom-accounting pool, and if so on which side, at what scale, and should the hook
   self-classify? Only Uniswap governance or the fee setter can answer this.
2. Destination failure: is reverting preferable to waiving when the controller names no
   TokenJar? The provisional choice is to revert; it trades availability for never waiving a
   configured fee.
3. Routing: Uniswap's docs say some hooks need review and allowlisting before the Uniswap Labs
   interface routes them. The criteria (in the support article "Routing for hooked pools")
   were not read. No allowlisting is claimed or requested.

## 12. Deployment wiring and HookMiner (operational dependencies)

`script/ReserveMarket.s.sol` is outside the core audit scope, but the system only works if it
is wired as the script does it. These are operational dependencies for whoever deploys:
- Hook address. `HookMiner.find(deployer, FLAGS, type(ReserveHook).creationCode, args)` mines a
  CREATE2 salt so the address carries exactly `BEFORE_SWAP | AFTER_SWAP |
  BEFORE_SWAP_RETURNS_DELTA` (`Hooks.ALL_HOOK_MASK` bits equal `FLAGS`, address ends in `...c8`).
  The address depends on the exact creation code (compiler version, `via_ir`, optimizer runs,
  `bytecode_hash = "none"`), the constructor arguments and the deployer. In `run()` the deployer
  is the CREATE2 proxy `0x4e59b44847b379578588920cA78FbF26c0B4956C`; `simulate()` uses the script
  contract. Any change to code, settings or arguments changes the salt and address. The
  simulation at this candidate (fork block 26563420) mined salt 5553 and hook
  `0x251A6eD6B6b05b6A62d5Da5F75Fae91e400740c8`; that address is specific to the simulation's
  deployer and arguments, not a planned deployment address.
- Wiring. The vault is deployed first, then the hook with the vault's address, then the owner
  calls `vault.setHook(hook)` (once, irreversible), then the pool is initialised with key
  (USDC, StataToken, LP fee 0, tick spacing 1, hook), the only key the hook accepts
  (`POOL_FEE`, `POOL_TICK_SPACING`). A wrong hook address cannot be corrected;
  the vault would have to be redeployed.
- Parameters. Curve parameters are constructor arguments of the hook and cannot change later.
  The script validates them with the same limits as the constructor (`ReserveMarketScriptParams`).
- Checks after deployment: `vault.hook()` equals the mined address; the address flag bits equal
  `FLAGS`; the pool's `slot0` is initialised; the fee controller and its `TOKEN_JAR()` resolve.
- The script has no contract verification, multisig handling or ownership transfer.

## 13. Deployment prerequisites and a capped launch proposal

Prerequisites before any mainnet deployment:
- An independent audit of the in-scope files, with findings resolved.
- Answers, or an explicit decision to proceed without them, on the open questions above.
- Owner and guardian chosen as production multisig addresses at construction, since ownership
  cannot be transferred; `setHook` then needs a multisig transaction. This is a deployment
  prerequisite, not a prerequisite for auditing the contracts.
- Deployment through the script's `run()` with the mined salt, followed by checks that the
  vault points at the hook and the hook address carries exactly the three flags.
- Monitoring of Aave reserve status, the vault's StataToken share and the fee controller.

Proposal for a first capped launch (a proposal only; nothing here is committed):
- Initial funding through the bootstrap deposit, for example 25,000 USDC. This is the initial
  funding only. Nothing in the contracts enforces a maximum TVL or inventory: vault value
  changes with retained spread, StataToken yield and any tokens sent to the vault directly,
  and the inventory mix changes with every swap.
- `maxTradeUsdc` at a fraction of that, for example 5,000 USDC.
- `maxStataShareBips` below the default 8,000, for example 5,000, so the vault keeps USDC to
  pay sellers during a crunch.
- Default curve parameters (base 10, slope 90, max 200 bips), which are inside the measured
  region.
- A guardian able to pause swaps quickly; withdrawals stay available regardless.
