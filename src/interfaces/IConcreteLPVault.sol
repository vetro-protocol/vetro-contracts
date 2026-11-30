// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

/// @title IConcreteLPVault - What the YieldManager needs from the Concrete LP vault to square it up each week
interface IConcreteLPVault {
    /// @notice sVUSD above what the shares need, less a rounding margin while shares are out. 0 when short.
    function extraSVusd() external view returns (uint256);

    /// @notice Restricted: unstake up to `max_` of the extra sVUSD and send the VUSD to `vetroTreasury`
    function harvestExtraAssets(uint256 max_) external returns (uint256 _extra, uint256 _vusdOut);

    /// @notice sVUSD all shares need to be paid one ctDefiUSDT each
    function neededSVusd() external view returns (uint256);

    /// @notice sVUSD the vault is short of what the shares need, plus a rounding margin. 0 when covered.
    function shortfallSVusd() external view returns (uint256);

    /// @notice sVUSD, which the vault holds
    function stakingVault() external view returns (address);

    /// @notice Receiver of the VUSD `harvestExtraAssets` unstakes
    function vetroTreasury() external view returns (address);
}
