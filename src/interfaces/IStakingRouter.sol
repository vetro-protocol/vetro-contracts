// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {IGateway} from "./IGateway.sol";

/// @title IStakingRouter - Interface for the router that mints PeggedToken and stakes it in one transaction
interface IStakingRouter {
    /// @notice EIP-2612 permit of the user for the PeggedToken, with the router as the spender
    struct PermitParams {
        uint256 value;
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @notice Deposits an exact amount of collateral, mints PeggedToken to the caller and stakes it for the caller
    /// @param tokenIn_ Collateral token to deposit
    /// @param amountIn_ Amount of collateral to deposit
    /// @param minPeggedTokenOut_ Minimum PeggedToken to mint
    /// @param permit_ Permit of the caller for the PeggedToken. A failed permit is ignored, the allowance is used
    /// @return _peggedTokenOut Amount of PeggedToken minted and staked
    /// @return _shares Amount of StakingVault shares sent to the caller
    function deposit(address tokenIn_, uint256 amountIn_, uint256 minPeggedTokenOut_, PermitParams calldata permit_)
        external
        returns (uint256 _peggedTokenOut, uint256 _shares);

    /// @notice Returns the Gateway that mints the PeggedToken
    function GATEWAY() external view returns (IGateway);

    /// @notice Mints an exact amount of PeggedToken to the caller and stakes it for the caller
    /// @param tokenIn_ Collateral token to deposit
    /// @param peggedTokenOut_ Amount of PeggedToken to mint and stake
    /// @param maxAmountIn_ Maximum collateral to deposit
    /// @param permit_ Permit of the caller for the PeggedToken. A failed permit is ignored, the allowance is used
    /// @return _amountIn Amount of collateral deposited
    /// @return _shares Amount of StakingVault shares sent to the caller
    function mint(address tokenIn_, uint256 peggedTokenOut_, uint256 maxAmountIn_, PermitParams calldata permit_)
        external
        returns (uint256 _amountIn, uint256 _shares);

    /// @notice Returns the PeggedToken of the Gateway. It is the asset of the StakingVault
    function PEGGED_TOKEN() external view returns (address);

    /// @notice Returns the StakingVault that receives the PeggedToken
    function STAKING_VAULT() external view returns (address);
}
