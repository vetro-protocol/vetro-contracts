// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IGateway} from "./interfaces/IGateway.sol";
import {IStakingRouter} from "./interfaces/IStakingRouter.sol";

/// @title StakingRouter - Mints PeggedToken through a Gateway and stakes it in a StakingVault in one transaction
/// @notice The Gateway mints the PeggedToken to the router. The caller is the StakingVault share receiver. The router
///         holds no tokens between transactions. The Gateway and the StakingVault do not change: for a new pair,
///         deploy a new router.
contract StakingRouter is IStakingRouter {
    using SafeERC20 for IERC20;

    /*/////////////////////////////////////////////////////////////
                        STATE VARIABLES
    /////////////////////////////////////////////////////////////*/

    string public constant VERSION = "1.0.0";

    IGateway public immutable GATEWAY;
    address public immutable PEGGED_TOKEN;
    address public immutable STAKING_VAULT;

    /*/////////////////////////////////////////////////////////////
                            ERRORS
    /////////////////////////////////////////////////////////////*/

    error AssetMismatch(address stakingVault, address peggedToken);

    /*/////////////////////////////////////////////////////////////
                            FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    constructor(address gateway_, address stakingVault_) {
        address _peggedToken = address(IGateway(gateway_).PEGGED_TOKEN());
        if (IERC4626(stakingVault_).asset() != _peggedToken) revert AssetMismatch(stakingVault_, _peggedToken);
        GATEWAY = IGateway(gateway_);
        PEGGED_TOKEN = _peggedToken;
        STAKING_VAULT = stakingVault_;
    }

    /*/////////////////////////////////////////////////////////////
                    EXTERNAL STATE-CHANGING FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @inheritdoc IStakingRouter
    function deposit(address tokenIn_, uint256 amountIn_, uint256 minPeggedTokenOut_)
        external
        returns (uint256 _peggedTokenOut, uint256 _shares)
    {
        _pullCollateral(tokenIn_, amountIn_);
        _peggedTokenOut = GATEWAY.deposit(tokenIn_, amountIn_, minPeggedTokenOut_, address(this));
        _shares = _stake(_peggedTokenOut);
    }

    /// @inheritdoc IStakingRouter
    function mint(address tokenIn_, uint256 peggedTokenOut_, uint256 maxAmountIn_)
        external
        returns (uint256 _amountIn, uint256 _shares)
    {
        _amountIn = GATEWAY.previewMint(tokenIn_, peggedTokenOut_);
        _pullCollateral(tokenIn_, _amountIn);
        GATEWAY.mint(tokenIn_, peggedTokenOut_, maxAmountIn_, address(this));
        _shares = _stake(peggedTokenOut_);
    }

    /*/////////////////////////////////////////////////////////////
                        PRIVATE FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    function _pullCollateral(address tokenIn_, uint256 amountIn_) private {
        IERC20(tokenIn_).safeTransferFrom(msg.sender, address(this), amountIn_);
        IERC20(tokenIn_).forceApprove(address(GATEWAY), amountIn_);
    }

    function _stake(uint256 amount_) private returns (uint256 _shares) {
        IERC20(PEGGED_TOKEN).forceApprove(STAKING_VAULT, amount_);
        _shares = IERC4626(STAKING_VAULT).deposit(amount_, msg.sender);
    }
}
