# Kelvotem Reserve Market

A prototype Uniswap v4 hook that lets a holder of the Aave V3 USDC StataToken (`waEthUSDC`) sell it for USDC from a prefunded reserve when direct redemption through Aave is constrained, for example when the Aave USDC reserve is paused or has no free liquidity.

Scope of this prototype: Ethereum mainnet fork only, one pair (StataToken / USDC), exact-input swaps only. It uses the live Aave USDC StataToken and the live v4 PoolManager. Nothing is deployed to mainnet and no keys are involved.

## How it works

- `src/ReserveHook.sol`: a v4 hook with `beforeSwap`, `afterSwap` and `beforeSwapReturnDelta`. It takes the full exact-input amount through its before-swap delta and pays the output from the vault, so the pool needs no liquidity. `afterSwap` reverts if vault value fell or if StataToken exposure rose above the limit.
- `src/InventoryCurve.sol`: a pure library. The price is the StataToken exchange rate less a spread between `baseBips` and `maxBips`. The spread when the reserve buys StataToken rises with its StataToken share. When the reserve sells StataToken it falls with that share.
Trades use an average-share approximation that accounts for inventory movement. The constructor requires `baseBips + slopeBips <= maxBips`, preventing spread clipping over the valid inventory-share range. Retained spreads and integer rounding can still cause differences between split and unsplit execution; the implementation does not guarantee equal execution cost, and the size of the difference depends on the parameters and the trade size relative to the reserve.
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

## What the tests check

- The hook is etched at an address with the correct flag bits.
- A supplier sells StataToken for USDC while Aave redemption reverts.
- After the reserve is unpaused, the vault redeems and its USDC goes up.
- An LP withdraws a proportional mix of both tokens.
- Only the bootstrap funder can deposit, only into an empty vault, and not to the zero address.
- The router pays the recipient and charges the payer exactly. It reverts on insufficient output, an expired deadline, zero amount, zero recipient and zero output.
- Vault value never decreases from trading alone, and the gain is at most the spread cap (fuzzed).
- Unauthorised callbacks and admin calls revert. Paused vault, exposure limit, trade size limit, exact-output, wrong pool and empty inventory are rejected.
- Curve spread is bounded and monotonic (fuzzed).

## Not yet implemented

- No deployment script, no mainnet deployment, no audit.
- Exact-output swaps are rejected.
- One pair and one chain only. No multi-pool support.
- Pricing uses the StataToken exchange rate only. There is no external oracle, no check that the Aave USDC reserve is healthy, and no handling of a USDC depeg.
- Vault value is measured at the StataToken exchange rate, so unredeemable StataToken is counted at full value.
- No deposits after the first one. The vault has no way to add liquidity without emptying it, and only the bootstrap funder can re-bootstrap it.
- The router is not audited and has no multi-hop, permit or native ETH support.
- LP shares are plain balances, not a transferable token. No withdrawal fee or queue.
- The guardian and owner are single addresses with no timelock or multisig. The hook address is set once and cannot change.
- The hook stores per-swap state in storage and relies on the PoolManager lock for isolation. Gas has not been optimised.
- Fork tests follow the latest block, so results can change if Aave or StataToken state changes. They are not pinned.
- No invariant test with multi-step handlers, only a one-trade fuzz.
- The average-share pricing is not exact once a trade crosses the spread cap, which is only possible for curve parameters that skip `InventoryCurve.validate`. In the pure-curve cases measured, a large order is overcharged against the same input split small. `test_documentsCapCrossingDiscrepancy` compares one trade with a 4000-step numerical path estimate (not an analytical integral): about 4.0 bips for a share path of 10% to 50%, and about 8.10 bips for 0% to 100%, with base 10, slope 500 and cap 100. A separate fork comparison of one sale against 16 sales, with slope 5000, was reported at about 8.25 bips. That configuration is now rejected by `validate`, and I have not reproduced it here.
- Measured on the fork, one sale against 16 equal sales (100,000 USDC reserve): with the default parameters (10, 90, 200) the split paid the supplier 0.24 to 0.31 bips more at 5% and 25% of the reserve, and 0.00 and 0.06 bips more at 50% and 90%. With the accepted but aggressive parameters (10, 9000, 9500) it paid 0.43, 14.31, 106.12 and 518.62 bips more at 5%, 25%, 50% and 90%. There is no proven bound on this error for the whole accepted parameter range.
- The average-share price holds the starting total value fixed for the post-trade share. The spread the vault keeps changes that total, so the real post-trade share differs slightly. This effect is separate from cap clipping and is not measured here.
- Rounding in favour of the vault is assumed from the arithmetic and covered only by the fuzz above.
