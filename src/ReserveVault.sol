// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";
import {ReentrancyGuard} from "solmate/src/utils/ReentrancyGuard.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IStataToken} from "./interfaces/IStataToken.sol";

/// Holds the USDC and StataToken inventory that ReserveHook trades against.
/// Input from a swap reaches the vault as ERC-6909 claims on the PoolManager, because
/// the manager does not yet hold the swapper's tokens while the hook runs. `settleClaims`
/// turns those claims into tokens. LP shares are plain balances, not an ERC-20.
contract ReserveVault is IUnlockCallback, ReentrancyGuard {
    using SafeTransferLib for ERC20;
    using CurrencyLibrary for Currency;

    address public immutable usdc;
    address public immutable stata;
    IPoolManager public immutable poolManager;
    /// The only address that may make the first deposit, which sets the share price.
    address public immutable bootstrapFunder;

    address public owner;
    address public guardian;
    address public hook;
    bool public paused;
    uint256 public maxStataShareBips = 8_000;
    uint256 public maxTradeUsdc = 1_000_000e6;

    uint256 public totalShares;
    mapping(address => uint256) public shares;

    event Deposited(address indexed sender, address indexed receiver, uint256 amount);
    event Withdrawn(address indexed owner, address indexed receiver, uint256 shares, uint256 usdcOut, uint256 stataOut);
    event Redeemed(uint256 stataShares, uint256 usdcReceived);
    event ClaimsSettled(uint256 usdcClaims, uint256 stataClaims);
    event Paused(bool paused);
    event LimitsSet(uint256 maxStataShareBips, uint256 maxTradeUsdc);

    error Unauthorised();
    error NotEmpty();
    error ZeroAddress();
    error ZeroAmount();
    error HookAlreadySet();
    error InvalidLimit();

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorised();
        _;
    }

    constructor(
        address usdc_,
        address stata_,
        IPoolManager manager_,
        address owner_,
        address guardian_,
        address bootstrapFunder_
    ) {
        if (bootstrapFunder_ == address(0)) revert ZeroAddress();
        bootstrapFunder = bootstrapFunder_;
        usdc = usdc_;
        stata = stata_;
        poolManager = manager_;
        owner = owner_;
        guardian = guardian_;
    }

    // Administration

    function setHook(address hook_) external onlyOwner {
        if (hook != address(0)) revert HookAlreadySet();
        hook = hook_;
    }

    function setGuardian(address guardian_) external onlyOwner {
        guardian = guardian_;
    }

    function setLimits(uint256 maxStataShareBips_, uint256 maxTradeUsdc_) external onlyOwner {
        if (maxStataShareBips_ > 10_000) revert InvalidLimit();
        maxStataShareBips = maxStataShareBips_;
        maxTradeUsdc = maxTradeUsdc_;
        emit LimitsSet(maxStataShareBips_, maxTradeUsdc_);
    }

    function setPaused(bool paused_) external {
        if (msg.sender != guardian) revert Unauthorised();
        paused = paused_;
        emit Paused(paused_);
    }

    // Liquidity providers

    /// Accepts USDC only from the bootstrap funder and only while there are no shares, so a
    /// stranger cannot set the share price or hold shares of an empty vault.
    function deposit(uint256 amount, address receiver) external nonReentrant {
        if (msg.sender != bootstrapFunder) revert Unauthorised();
        if (receiver == address(0)) revert ZeroAddress();
        if (totalShares != 0) revert NotEmpty();
        if (amount == 0) revert ZeroAmount();
        ERC20(usdc).safeTransferFrom(msg.sender, address(this), amount);
        totalShares = amount;
        shares[receiver] = amount;
        emit Deposited(msg.sender, receiver, amount);
    }

    /// Pays out the caller's share of both tokens, after turning any claims into tokens.
    function withdraw(uint256 amount, address receiver)
        external
        nonReentrant
        returns (uint256 usdcOut, uint256 stataOut)
    {
        if (amount == 0) revert ZeroAmount();
        _settleClaims();
        uint256 total = totalShares;
        shares[msg.sender] -= amount;
        totalShares = total - amount;
        usdcOut = ERC20(usdc).balanceOf(address(this)) * amount / total;
        stataOut = ERC20(stata).balanceOf(address(this)) * amount / total;
        if (usdcOut != 0) ERC20(usdc).safeTransfer(receiver, usdcOut);
        if (stataOut != 0) ERC20(stata).safeTransfer(receiver, stataOut);
        emit Withdrawn(msg.sender, receiver, amount, usdcOut, stataOut);
    }

    // Inventory

    /// Redeems as much StataToken as Aave currently allows. Anyone can call it: the
    /// redemption is at the StataToken exchange rate, so it does not change vault value.
    function redeemAvailable() external nonReentrant returns (uint256 assets) {
        _settleClaims();
        uint256 held = ERC20(stata).balanceOf(address(this));
        uint256 allowed = IStataToken(stata).maxRedeem(address(this));
        uint256 amount = held < allowed ? held : allowed;
        if (amount == 0) return 0;
        assets = IStataToken(stata).redeem(amount, address(this), address(this));
        emit Redeemed(amount, assets);
    }

    function settleClaims() external nonReentrant {
        _settleClaims();
    }

    /// Tokens held by the vault, not counting claims.
    function liquid() public view returns (uint256 usdcBal, uint256 stataBal) {
        usdcBal = ERC20(usdc).balanceOf(address(this));
        stataBal = ERC20(stata).balanceOf(address(this));
    }

    /// Tokens plus claims on the PoolManager.
    function inventory() public view returns (uint256 usdcTotal, uint256 stataTotal) {
        (usdcTotal, stataTotal) = liquid();
        usdcTotal += poolManager.balanceOf(address(this), Currency.wrap(usdc).toId());
        stataTotal += poolManager.balanceOf(address(this), Currency.wrap(stata).toId());
    }

    /// Vault value in USDC at the StataToken exchange rate.
    function nav() external view returns (uint256) {
        (uint256 usdcTotal, uint256 stataTotal) = inventory();
        return usdcTotal + IStataToken(stata).convertToAssets(stataTotal);
    }

    // Hook

    /// Sends tokens to the PoolManager as the output of a swap.
    function payOut(address token, address to, uint256 amount) external {
        if (msg.sender != hook || to != address(poolManager) || (token != usdc && token != stata)) {
            revert Unauthorised();
        }
        ERC20(token).safeTransfer(to, amount);
    }

    /// Makes `amount` of `token` available as tokens, redeeming claims from earlier swaps if
    /// needed. The hook calls this before it syncs the manager, so the manager's balance
    /// reading stays valid. It works because the manager is unlocked during a swap.
    function release(address token, uint256 amount) external {
        if (msg.sender != hook || (token != usdc && token != stata)) revert Unauthorised();
        if (ERC20(token).balanceOf(address(this)) < amount) _redeemClaim(Currency.wrap(token));
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert Unauthorised();
        _redeemClaim(Currency.wrap(usdc));
        _redeemClaim(Currency.wrap(stata));
        return "";
    }

    function _settleClaims() internal {
        uint256 usdcClaims = poolManager.balanceOf(address(this), Currency.wrap(usdc).toId());
        uint256 stataClaims = poolManager.balanceOf(address(this), Currency.wrap(stata).toId());
        if (usdcClaims == 0 && stataClaims == 0) return;
        poolManager.unlock("");
        emit ClaimsSettled(usdcClaims, stataClaims);
    }

    function _redeemClaim(Currency currency) internal {
        uint256 claims = poolManager.balanceOf(address(this), currency.toId());
        if (claims == 0) return;
        poolManager.burn(address(this), currency.toId(), claims);
        poolManager.take(currency, address(this), claims);
    }
}
