// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Gateway} from "src/Gateway.sol";
import {PeggedToken} from "src/PeggedToken.sol";
import {StakingRouter} from "src/StakingRouter.sol";
import {StakingVault} from "src/StakingVault.sol";
import {IStakingRouter} from "src/interfaces/IStakingRouter.sol";
import {
    cbBTC,
    USDC,
    USDT,
    VUSD,
    VUSD_GATEWAY,
    SVUSD,
    VETBTC,
    VETBTC_GATEWAY,
    SVETBTC
} from "test/helpers/Address.ethereum.sol";

/// @dev Mints and stakes through the deployed VUSD and vetBTC Gateways and StakingVaults
contract StakingRouterForkTest is Test {
    using SafeERC20 for IERC20;

    uint256 constant FORK_BLOCK = 26279532;
    bytes32 constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    StakingRouter vusdRouter;
    StakingRouter vetBtcRouter;
    uint256 userKey = 0xA11CE;
    address user = vm.addr(userKey);

    function setUp() public {
        vm.createSelectFork("ethereum", FORK_BLOCK);
        vusdRouter = new StakingRouter(VUSD_GATEWAY, SVUSD);
        vetBtcRouter = new StakingRouter(VETBTC_GATEWAY, SVETBTC);
    }

    function test_constructor() public view {
        assertEq(vusdRouter.PEGGED_TOKEN(), VUSD);
        assertEq(vetBtcRouter.PEGGED_TOKEN(), VETBTC);
    }

    function _signPermit(StakingRouter router_, uint256 value_)
        internal
        view
        returns (IStakingRouter.PermitParams memory)
    {
        PeggedToken _peggedToken = PeggedToken(router_.PEGGED_TOKEN());
        uint256 _deadline = block.timestamp + 1 hours;
        bytes32 _structHash = keccak256(
            abi.encode(PERMIT_TYPEHASH, user, address(router_), value_, _peggedToken.nonces(user), _deadline)
        );
        bytes32 _digest = keccak256(abi.encodePacked("\x19\x01", _peggedToken.DOMAIN_SEPARATOR(), _structHash));
        (uint8 _v, bytes32 _r, bytes32 _s) = vm.sign(userKey, _digest);
        return IStakingRouter.PermitParams(value_, _deadline, _v, _r, _s);
    }

    function _fundAndApprove(StakingRouter router_, address token_, uint256 amount_) internal {
        deal(token_, user, amount_);
        vm.prank(user);
        IERC20(token_).forceApprove(address(router_), amount_);
    }

    function _assertRouterIsEmpty(StakingRouter router_, address token_) internal view {
        address _router = address(router_);
        IERC20 _peggedToken = IERC20(router_.PEGGED_TOKEN());
        assertEq(IERC20(token_).balanceOf(_router), 0, "router collateral balance");
        assertEq(_peggedToken.balanceOf(_router), 0, "router PeggedToken balance");
        assertEq(IERC20(token_).allowance(_router, address(router_.GATEWAY())), 0, "router allowance to Gateway");
        assertEq(_peggedToken.allowance(_router, router_.STAKING_VAULT()), 0, "router allowance to vault");
    }

    function _checkDeposit(StakingRouter router_, address token_, uint256 amountIn_) internal {
        address _gateway = address(router_.GATEWAY());
        StakingVault _vault = StakingVault(router_.STAKING_VAULT());
        uint256 _expectedPeggedToken = Gateway(_gateway).previewDeposit(token_, amountIn_);
        uint256 _expectedShares = _vault.previewDeposit(_expectedPeggedToken);
        _fundAndApprove(router_, token_, amountIn_);
        IStakingRouter.PermitParams memory _permit = _signPermit(router_, _expectedPeggedToken);

        vm.expectEmit(_gateway);
        emit Gateway.Deposit(token_, amountIn_, _expectedPeggedToken, user);
        vm.prank(user);
        (uint256 _peggedTokenOut, uint256 _shares) = router_.deposit(token_, amountIn_, _expectedPeggedToken, _permit);

        assertEq(_peggedTokenOut, _expectedPeggedToken);
        assertEq(_shares, _expectedShares);
        assertEq(_vault.balanceOf(user), _shares);
        assertEq(IERC20(router_.PEGGED_TOKEN()).balanceOf(user), 0);
        _assertRouterIsEmpty(router_, token_);
    }

    function _checkMint(StakingRouter router_, address token_, uint256 peggedTokenOut_) internal {
        address _gateway = address(router_.GATEWAY());
        StakingVault _vault = StakingVault(router_.STAKING_VAULT());
        uint256 _expectedAmountIn = Gateway(_gateway).previewMint(token_, peggedTokenOut_);
        uint256 _expectedShares = _vault.previewDeposit(peggedTokenOut_);
        _fundAndApprove(router_, token_, _expectedAmountIn);
        IStakingRouter.PermitParams memory _permit = _signPermit(router_, peggedTokenOut_);

        vm.expectEmit(_gateway);
        emit Gateway.Deposit(token_, _expectedAmountIn, peggedTokenOut_, user);
        vm.prank(user);
        (uint256 _amountIn, uint256 _shares) = router_.mint(token_, peggedTokenOut_, _expectedAmountIn, _permit);

        assertEq(_amountIn, _expectedAmountIn);
        assertEq(_shares, _expectedShares);
        assertEq(_vault.balanceOf(user), _shares);
        assertEq(IERC20(router_.PEGGED_TOKEN()).balanceOf(user), 0);
        assertEq(IERC20(token_).balanceOf(user), 0);
        _assertRouterIsEmpty(router_, token_);
    }

    function test_deposit_vusd() public {
        _checkDeposit(vusdRouter, USDC, 1_000e6);
    }

    function test_mint_vusd() public {
        _checkMint(vusdRouter, USDC, 1_000e18);
    }

    function test_deposit_vusd_usdt() public {
        _checkDeposit(vusdRouter, USDT, 1_000e6);
    }

    function test_mint_vusd_usdt() public {
        _checkMint(vusdRouter, USDT, 1_000e18);
    }

    function test_deposit_vetBtc() public {
        _checkDeposit(vetBtcRouter, cbBTC, 0.01e8);
    }

    function test_mint_vetBtc() public {
        _checkMint(vetBtcRouter, cbBTC, 0.01e18);
    }
}
