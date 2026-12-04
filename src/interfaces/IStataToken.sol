// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// The parts of Aave's StataToken (ERC-4626 wrapper over an aToken) that the reserve uses.
interface IStataToken {
    function asset() external view returns (address);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function convertToShares(uint256 assets) external view returns (uint256);
    function maxRedeem(address owner) external view returns (uint256);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
}
