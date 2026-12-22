// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Gateway} from "src/Gateway.sol";
import {PeggedToken} from "src/PeggedToken.sol";
import {SanctionsList} from "src/SanctionsList.sol";
import {StakingRouter} from "src/StakingRouter.sol";
import {StakingVault} from "src/StakingVault.sol";
import {Treasury} from "src/Treasury.sol";
import {IStakingRouter} from "src/interfaces/IStakingRouter.sol";
import {deployTreasury} from "test/helpers/Deploy.sol";
import {MockChainlinkOracle} from "test/mocks/MockChainlinkOracle.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {MockSanctionsList} from "test/mocks/MockSanctionsList.sol";
import {MockYieldVault} from "test/mocks/MockYieldVault.sol";

contract StakingRouterTest is Test {
    bytes32 constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    PeggedToken peggedToken;
    Treasury treasury;
    Gateway gateway;
    StakingVault vault;
    StakingRouter router;
    MockSanctionsList sanctionsOracle;
    address token;

    address admin = makeAddr("admin");
    address frontRunner = makeAddr("frontRunner");
    uint256 userKey = 0xA11CE;
    address user = vm.addr(userKey);

    function setUp() public {
        peggedToken = new PeggedToken("VUSD", "VUSD", address(this));
        treasury = deployTreasury(address(peggedToken), admin);
        peggedToken.updateTreasury(address(treasury));
        gateway = Gateway(
            address(
                new ERC1967Proxy(
                    address(new Gateway()),
                    abi.encodeCall(Gateway.initialize, (address(peggedToken), type(uint256).max, 7 days))
                )
            )
        );
        peggedToken.updateGateway(address(gateway));

        sanctionsOracle = new MockSanctionsList();
        token = address(new MockERC20());
        vm.startPrank(admin);
        treasury.updateSanctionsList(address(new SanctionsList(address(peggedToken), address(sanctionsOracle))));
        treasury.addToWhitelist(
            token, address(new MockYieldVault(token)), address(new MockChainlinkOracle(1e8)), 1 hours
        );
        treasury.grantRole(treasury.MAINTAINER_ROLE(), address(this));
        vm.stopPrank();
        gateway.updateMintFee(token, 30);

        vault = _deployVault(address(peggedToken));
        router = new StakingRouter(address(gateway), address(vault));
    }

    function _deployVault(address asset_) internal returns (StakingVault) {
        return StakingVault(
            address(
                new ERC1967Proxy(
                    address(new StakingVault()),
                    abi.encodeCall(StakingVault.initialize, (asset_, "Staked VUSD", "sVUSD", address(this)))
                )
            )
        );
    }

    function _signPermit(uint256 privateKey_, uint256 value_)
        internal
        view
        returns (IStakingRouter.PermitParams memory)
    {
        address _owner = vm.addr(privateKey_);
        uint256 _deadline = block.timestamp + 1 hours;
        bytes32 _structHash = keccak256(
            abi.encode(PERMIT_TYPEHASH, _owner, address(router), value_, peggedToken.nonces(_owner), _deadline)
        );
        bytes32 _digest = keccak256(abi.encodePacked("\x19\x01", peggedToken.DOMAIN_SEPARATOR(), _structHash));
        (uint8 _v, bytes32 _r, bytes32 _s) = vm.sign(privateKey_, _digest);
        return IStakingRouter.PermitParams(value_, _deadline, _v, _r, _s);
    }

    function _emptyPermit() internal pure returns (IStakingRouter.PermitParams memory _permit) {}

    function _fundAndApprove(uint256 amount_) internal {
        deal(token, user, amount_);
        vm.prank(user);
        IERC20(token).approve(address(router), amount_);
    }

    function _assertRouterIsEmpty() internal view {
        assertEq(IERC20(token).balanceOf(address(router)), 0, "router collateral balance");
        assertEq(peggedToken.balanceOf(address(router)), 0, "router PeggedToken balance");
        assertEq(IERC20(token).allowance(address(router), address(gateway)), 0, "router allowance to Gateway");
        assertEq(peggedToken.allowance(address(router), address(vault)), 0, "router allowance to vault");
    }

    /*/////////////////////////////////////////////////////////////
                            CONSTRUCTOR
    /////////////////////////////////////////////////////////////*/

    function test_constructor() public view {
        assertEq(address(router.GATEWAY()), address(gateway));
        assertEq(router.PEGGED_TOKEN(), address(peggedToken));
        assertEq(router.STAKING_VAULT(), address(vault));
        assertEq(router.VERSION(), "1.0.0");
    }

    function test_constructor_revertIfAssetMismatch() public {
        StakingVault _vault = _deployVault(token);
        vm.expectRevert(
            abi.encodeWithSelector(StakingRouter.AssetMismatch.selector, address(_vault), address(peggedToken))
        );
        new StakingRouter(address(gateway), address(_vault));
    }

    /*/////////////////////////////////////////////////////////////
                            DEPOSIT
    /////////////////////////////////////////////////////////////*/

    function test_deposit() public {
        uint256 _amountIn = 1_000e6;
        uint256 _expectedPeggedToken = gateway.previewDeposit(token, _amountIn);
        uint256 _expectedShares = vault.previewDeposit(_expectedPeggedToken);
        _fundAndApprove(_amountIn);
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, _expectedPeggedToken);

        vm.expectEmit(address(gateway));
        emit Gateway.Deposit(token, _amountIn, _expectedPeggedToken, user);
        vm.prank(user);
        (uint256 _peggedTokenOut, uint256 _shares) = router.deposit(token, _amountIn, _expectedPeggedToken, _permit);

        assertEq(_peggedTokenOut, _expectedPeggedToken);
        assertEq(_shares, _expectedShares);
        assertEq(vault.balanceOf(user), _shares);
        assertEq(peggedToken.balanceOf(user), 0);
        assertEq(IERC20(token).balanceOf(user), 0);
        _assertRouterIsEmpty();
    }

    function test_deposit_whenSharePriceIsNotOne() public {
        address _staker = makeAddr("staker");
        deal(address(peggedToken), _staker, 1_000e18);
        vm.startPrank(_staker);
        peggedToken.approve(address(vault), 1_000e18);
        vault.deposit(1_000e18, _staker);
        vm.stopPrank();
        deal(address(peggedToken), address(vault), 1_300e18);

        uint256 _amountIn = 1_000e6;
        uint256 _expectedPeggedToken = gateway.previewDeposit(token, _amountIn);
        uint256 _expectedShares = vault.previewDeposit(_expectedPeggedToken);
        assertLt(_expectedShares, _expectedPeggedToken);
        _fundAndApprove(_amountIn);
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, _expectedPeggedToken);

        vm.prank(user);
        (, uint256 _shares) = router.deposit(token, _amountIn, 0, _permit);

        assertEq(_shares, _expectedShares);
        assertEq(vault.balanceOf(user), _shares);
        _assertRouterIsEmpty();
    }

    function test_deposit_keepsUserBalanceAndPermitMargin() public {
        uint256 _amountIn = 1_000e6;
        uint256 _margin = 5e18;
        uint256 _expectedPeggedToken = gateway.previewDeposit(token, _amountIn);
        deal(address(peggedToken), user, 7e18);
        _fundAndApprove(_amountIn);
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, _expectedPeggedToken + _margin);

        vm.prank(user);
        router.deposit(token, _amountIn, 0, _permit);

        assertEq(peggedToken.balanceOf(user), 7e18);
        assertEq(peggedToken.allowance(user, address(router)), _margin);
        _assertRouterIsEmpty();
    }

    function test_deposit_revertIfPeggedTokenOutIsLessThanMinimum() public {
        uint256 _amountIn = 1_000e6;
        uint256 _expectedPeggedToken = gateway.previewDeposit(token, _amountIn);
        _fundAndApprove(_amountIn);
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, _expectedPeggedToken);

        vm.expectRevert(
            abi.encodeWithSelector(
                Gateway.MintableIsLessThanMinimum.selector, _expectedPeggedToken, _expectedPeggedToken + 1
            )
        );
        vm.prank(user);
        router.deposit(token, _amountIn, _expectedPeggedToken + 1, _permit);
    }

    function test_deposit_revertIfBadPermitAndNoAllowance() public {
        uint256 _amountIn = 1_000e6;
        uint256 _expectedPeggedToken = gateway.previewDeposit(token, _amountIn);
        _fundAndApprove(_amountIn);
        IStakingRouter.PermitParams memory _permit = _signPermit(0xB0B, _expectedPeggedToken);

        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientAllowance.selector, address(router), 0, _expectedPeggedToken
            )
        );
        vm.prank(user);
        router.deposit(token, _amountIn, 0, _permit);
    }

    function test_deposit_withStandingAllowance() public {
        uint256 _amountIn = 1_000e6;
        _fundAndApprove(_amountIn);
        vm.prank(user);
        peggedToken.approve(address(router), type(uint256).max);

        vm.prank(user);
        (, uint256 _shares) = router.deposit(token, _amountIn, 0, _emptyPermit());

        assertGt(_shares, 0);
        assertEq(vault.balanceOf(user), _shares);
        _assertRouterIsEmpty();
    }

    function test_deposit_permitFrontRun() public {
        uint256 _amountIn = 1_000e6;
        uint256 _expectedPeggedToken = gateway.previewDeposit(token, _amountIn);
        _fundAndApprove(_amountIn);
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, _expectedPeggedToken);

        vm.prank(frontRunner);
        peggedToken.permit(user, address(router), _permit.value, _permit.deadline, _permit.v, _permit.r, _permit.s);

        vm.prank(user);
        (, uint256 _shares) = router.deposit(token, _amountIn, 0, _permit);

        assertGt(_shares, 0);
        assertEq(vault.balanceOf(user), _shares);
        _assertRouterIsEmpty();
    }

    function test_deposit_revertIfUserIsSanctioned() public {
        _fundAndApprove(1_000e6);
        sanctionsOracle.setSanctioned(user, true);

        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, user));
        vm.prank(user);
        router.deposit(token, 1_000e6, 0, _emptyPermit());
    }

    function test_deposit_revertIfUserIsBlacklisted() public {
        _fundAndApprove(1_000e6);
        peggedToken.addToBlacklist(user);

        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, user));
        vm.prank(user);
        router.deposit(token, 1_000e6, 0, _emptyPermit());
    }

    function test_deposit_revertIfRouterIsSanctioned() public {
        _fundAndApprove(1_000e6);
        sanctionsOracle.setSanctioned(address(router), true);

        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, address(router)));
        vm.prank(user);
        router.deposit(token, 1_000e6, 0, _emptyPermit());
    }

    function testFuzz_deposit(uint256 amountIn_) public {
        amountIn_ = bound(amountIn_, 1e6, 1e30);
        uint256 _expectedPeggedToken = gateway.previewDeposit(token, amountIn_);
        uint256 _expectedShares = vault.previewDeposit(_expectedPeggedToken);
        _fundAndApprove(amountIn_);
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, _expectedPeggedToken);

        vm.prank(user);
        (uint256 _peggedTokenOut, uint256 _shares) = router.deposit(token, amountIn_, 0, _permit);

        assertEq(_peggedTokenOut, _expectedPeggedToken);
        assertEq(_shares, _expectedShares);
        assertEq(vault.balanceOf(user), _shares);
        _assertRouterIsEmpty();
    }

    /*/////////////////////////////////////////////////////////////
                            MINT
    /////////////////////////////////////////////////////////////*/

    function test_mint() public {
        uint256 _peggedTokenOut = 1_000e18;
        uint256 _expectedAmountIn = gateway.previewMint(token, _peggedTokenOut);
        uint256 _expectedShares = vault.previewDeposit(_peggedTokenOut);
        _fundAndApprove(_expectedAmountIn + 100);
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, _peggedTokenOut);

        vm.expectEmit(address(gateway));
        emit Gateway.Deposit(token, _expectedAmountIn, _peggedTokenOut, user);
        vm.prank(user);
        (uint256 _amountIn, uint256 _shares) = router.mint(token, _peggedTokenOut, _expectedAmountIn + 100, _permit);

        assertEq(_amountIn, _expectedAmountIn);
        assertEq(_shares, _expectedShares);
        assertEq(vault.balanceOf(user), _shares);
        assertEq(peggedToken.balanceOf(user), 0);
        assertEq(IERC20(token).balanceOf(user), 100);
        _assertRouterIsEmpty();
    }

    function test_mint_revertIfTokenAmountIsHigherThanMax() public {
        uint256 _peggedTokenOut = 1_000e18;
        uint256 _expectedAmountIn = gateway.previewMint(token, _peggedTokenOut);
        _fundAndApprove(_expectedAmountIn);

        vm.expectRevert(
            abi.encodeWithSelector(
                Gateway.TokenAmountIsHigherThanMax.selector, _expectedAmountIn, _expectedAmountIn - 1
            )
        );
        vm.prank(user);
        router.mint(token, _peggedTokenOut, _expectedAmountIn - 1, _emptyPermit());
    }

    function test_mint_revertIfBadPermitAndNoAllowance() public {
        uint256 _peggedTokenOut = 1_000e18;
        _fundAndApprove(gateway.previewMint(token, _peggedTokenOut));
        IStakingRouter.PermitParams memory _permit = _signPermit(0xB0B, _peggedTokenOut);

        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientAllowance.selector, address(router), 0, _peggedTokenOut
            )
        );
        vm.prank(user);
        router.mint(token, _peggedTokenOut, type(uint256).max, _permit);
    }

    function test_mint_withStandingAllowance() public {
        uint256 _peggedTokenOut = 1_000e18;
        _fundAndApprove(gateway.previewMint(token, _peggedTokenOut));
        vm.prank(user);
        peggedToken.approve(address(router), type(uint256).max);

        vm.prank(user);
        (, uint256 _shares) = router.mint(token, _peggedTokenOut, type(uint256).max, _emptyPermit());

        assertEq(_shares, vault.balanceOf(user));
        assertEq(vault.convertToAssets(_shares), _peggedTokenOut);
        _assertRouterIsEmpty();
    }

    function test_mint_permitFrontRun() public {
        uint256 _peggedTokenOut = 1_000e18;
        _fundAndApprove(gateway.previewMint(token, _peggedTokenOut));
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, _peggedTokenOut);

        vm.prank(frontRunner);
        peggedToken.permit(user, address(router), _permit.value, _permit.deadline, _permit.v, _permit.r, _permit.s);

        vm.prank(user);
        (, uint256 _shares) = router.mint(token, _peggedTokenOut, type(uint256).max, _permit);

        assertEq(_shares, vault.balanceOf(user));
        _assertRouterIsEmpty();
    }

    function test_mint_revertIfUserIsSanctioned() public {
        _fundAndApprove(gateway.previewMint(token, 1_000e18));
        sanctionsOracle.setSanctioned(user, true);

        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, user));
        vm.prank(user);
        router.mint(token, 1_000e18, type(uint256).max, _emptyPermit());
    }

    function test_mint_revertIfUserIsBlacklisted() public {
        _fundAndApprove(gateway.previewMint(token, 1_000e18));
        peggedToken.addToBlacklist(user);

        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, user));
        vm.prank(user);
        router.mint(token, 1_000e18, type(uint256).max, _emptyPermit());
    }

    function testFuzz_mint(uint256 peggedTokenOut_) public {
        peggedTokenOut_ = bound(peggedTokenOut_, 1, 1e36);
        uint256 _expectedAmountIn = gateway.previewMint(token, peggedTokenOut_);
        uint256 _expectedShares = vault.previewDeposit(peggedTokenOut_);
        _fundAndApprove(_expectedAmountIn);
        IStakingRouter.PermitParams memory _permit = _signPermit(userKey, peggedTokenOut_);

        vm.prank(user);
        (uint256 _amountIn, uint256 _shares) = router.mint(token, peggedTokenOut_, _expectedAmountIn, _permit);

        assertEq(_amountIn, _expectedAmountIn);
        assertEq(_shares, _expectedShares);
        assertEq(IERC20(token).balanceOf(user), 0);
        assertEq(vault.balanceOf(user), _shares);
        _assertRouterIsEmpty();
    }
}
