// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {ISpoke} from "./ISpoke.sol";

/// @title IConcreteSpoke - What the Concrete LP vault needs from the Concrete spoke
interface IConcreteSpoke is ISpoke {
    /// @notice ctDefiUSDT, the share this spoke holds
    function asset() external view returns (address);

    /// @notice Whether a wallet may mint and redeem
    function isWhitelisted(address account_) external view returns (bool);

    /// @notice VUSD the spoke can still mint: 0 while it is shut down, Concrete has ctDefiUSDT paused, its share price
    /// is unreadable or it is worth less than its supply
    function maxMint() external view returns (uint256);

    /// @notice Deposit ctDefiUSDT and receive sVUSD (whitelisted caller and receiver)
    function mintAndStake(uint256 amountIn_, uint256 minSharesOut_, address receiver_) external returns (uint256);

    /// @notice sVUSD `mintAndStake` gives for `amountIn_` ctDefiUSDT now
    function previewMintAndStake(uint256 amountIn_) external view returns (uint256);

    /// @notice VUSD per whole share (18 decimals); reverts while Concrete's accounting is paused or stale
    function sharePrice() external view returns (uint256);

    /// @notice sVUSD, used by the staked entry and exit
    function stakingVault() external view returns (address);

    /// @notice Return sVUSD and receive ctDefiUSDT (whitelisted caller)
    function unstakeAndRedeem(uint256 sharesIn_, uint256 minAmountOut_, address receiver_) external returns (uint256);
}
