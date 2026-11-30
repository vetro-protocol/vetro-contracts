// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

/// @title IConcreteLPVault - What the YieldManager needs from the Concrete LP vault to rebalance it each week
interface IConcreteLPVault {
    /// @notice sVUSD the stake is short of what the shares require, plus a rounding margin. 0 when covered.
    function deficitSVusd() external view returns (uint256);

    /// @notice Restricted: unstake up to `max_` of the sVUSD above what the shares require and send the VUSD to
    /// `surplusReceiver`
    function releaseSurplus(uint256 max_) external returns (uint256 _released, uint256 _vusdOut);

    /// @notice sVUSD all shares require to be paid one ctDefiUSDT each
    function requiredSVusd() external view returns (uint256);

    /// @notice The spoke the vault stakes and unstakes through
    function spoke() external view returns (address);

    /// @notice sVUSD, which the vault holds as its stake
    function stakingVault() external view returns (address);

    /// @notice Receiver of the VUSD `releaseSurplus` unstakes
    function surplusReceiver() external view returns (address);

    /// @notice sVUSD above what the shares require, less a rounding margin while shares are out. 0 when short.
    function surplusSVusd() external view returns (uint256);
}
