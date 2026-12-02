// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Gateway} from "src/Gateway.sol";
import {Treasury} from "src/Treasury.sol";
import {deployTreasury} from "test/helpers/Deploy.sol";
import {PeggedToken} from "src/PeggedToken.sol";
import {MockChainlinkOracle} from "test/mocks/MockChainlinkOracle.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {MockYieldVault} from "test/mocks/MockYieldVault.sol";
import {MockYieldVaultRealistic} from "test/mocks/MockYieldVaultRealistic.sol";
import {MockSanctionsList} from "test/mocks/MockSanctionsList.sol";
import {SanctionsList} from "src/SanctionsList.sol";

contract GatewayTest is Test {
    using SafeERC20 for IERC20;
    using Math for uint256;

    PeggedToken VUSD;
    Gateway gateway;
    Treasury treasury;
    address owner;
    address admin = makeAddr("admin");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address token;
    MockChainlinkOracle mockOracle;
    MockYieldVault mockVault;

    function setUp() public {
        owner = address(this);
        VUSD = new PeggedToken("VUSD", "VUSD", owner);
        treasury = deployTreasury(address(VUSD), admin);
        VUSD.updateTreasury(address(treasury));
        // The tests act as keeper and maintainer
        vm.startPrank(admin);
        treasury.grantRole(treasury.KEEPER_ROLE(), address(this));
        treasury.grantRole(treasury.MAINTAINER_ROLE(), address(this));
        vm.stopPrank();

        // Deploy Gateway implementation
        Gateway implementation = new Gateway();

        // Deploy proxy and initialize
        bytes memory initData =
            abi.encodeWithSelector(Gateway.initialize.selector, address(VUSD), type(uint256).max, 7 days);
        ERC1967Proxy proxy = new ERC1967Proxy(address(implementation), initData);
        gateway = Gateway(address(proxy));

        VUSD.updateGateway(address(gateway));
        address _sanctionsList = address(new SanctionsList(address(VUSD), address(new MockSanctionsList())));
        vm.prank(admin);
        treasury.updateSanctionsList(_sanctionsList);

        token = address(new MockERC20());
        mockVault = new MockYieldVault(address(token));
        mockOracle = new MockChainlinkOracle(0.999e8);

        vm.startPrank(admin);
        treasury.addToWhitelist(token, address(mockVault), address(mockOracle), 1 hours);
        treasury.grantRole(treasury.UMM_ROLE(), owner);
        vm.stopPrank();
    }

    function mintPeggedToken(address user, uint256 VUSDAmount) internal returns (uint256) {
        uint256 tokenAmount = gateway.previewMint(token, VUSDAmount);
        deal(token, user, tokenAmount);

        vm.startPrank(user);
        IERC20(token).forceApprove(address(gateway), tokenAmount);
        gateway.mint(token, VUSDAmount, tokenAmount, user);
        vm.stopPrank();
        return VUSD.balanceOf(user);
    }

    function parseAmount(uint256 fromAmount, address fromToken, address toToken) internal view returns (uint256) {
        if (fromToken == address(0)) {
            return (fromAmount * 10 ** IERC20Metadata(toToken).decimals());
        }
        return ((fromAmount * 10 ** IERC20Metadata(toToken).decimals()) / (10 ** IERC20Metadata(fromToken).decimals()));
    }

    // --- deposit ---
    function testFuzz_deposit(int256 price, uint256 mintFee, uint256 tokenAmount) public {
        // Bound inputs
        price = bound(price, 0.998e8, 1.002e8);
        mintFee = bound(mintFee, 0, gateway.MAX_FEE_BPS());
        tokenAmount = bound(tokenAmount, 1, type(uint128).max);
        // Setup test conditions
        mockOracle.updatePrice(price);
        gateway.updateMintFee(token, mintFee);
        deal(token, bob, tokenAmount);

        uint256 expectedPeggedToken = gateway.previewDeposit(token, tokenAmount);
        uint256 sharesBefore = mockVault.balanceOf(address(treasury));

        vm.startPrank(bob);
        IERC20(token).forceApprove(address(gateway), tokenAmount);
        gateway.deposit(token, tokenAmount, expectedPeggedToken, bob);
        vm.stopPrank();

        assertEq(VUSD.balanceOf(bob), expectedPeggedToken, "Incorrect PeggedToken minted");

        uint256 sharesAfter = mockVault.balanceOf(address(treasury));
        assertEq(sharesAfter, sharesBefore + mockVault.convertToShares(tokenAmount), "Incorrect shares in treasury");
    }

    function test_deposit_revertIfTokenIsUnsupported() public {
        uint256 amount = 1000;
        address token2 = address(new MockERC20());
        deal(token2, alice, amount);

        vm.startPrank(alice);
        IERC20(token2).forceApprove(address(gateway), amount);
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", token2));
        gateway.deposit(token2, amount, 1, alice);
        vm.stopPrank();
    }

    function test_deposit_revertIfMintableIsNotEnough() public {
        uint256 amount = parseAmount(1000, address(0), token);
        deal(token, alice, amount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), amount);
        uint256 mintable = gateway.previewDeposit(token, amount);
        vm.expectRevert(abi.encodeWithSignature("MintableIsLessThanMinimum(uint256,uint256)", mintable, mintable + 1));
        gateway.deposit(token, amount, mintable + 1, bob);
        vm.stopPrank();
    }

    function test_deposit_revertIfMaxMintExceeded() public {
        mockOracle.updatePrice(1e8);
        // update mint limit to 100 PEGGED_TOKEN
        vm.prank(admin);
        gateway.updateMintLimit(100e18);

        uint256 amount = parseAmount(1000, address(0), token);
        deal(token, alice, amount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), amount);
        vm.expectRevert(abi.encodeWithSignature("ExceededMaxMint(uint256,uint256)", 1000e18, 100e18));
        gateway.deposit(token, amount, 1, address(this));
        vm.stopPrank();
    }

    function test_deposit_revertIfTokenHasFeeOnTransfer() public {
        MockERC20(token).setHasFeeOnTransfer(true);
        uint256 amt = 1_000_000; // 1 token with 6 decimals
        deal(address(token), address(this), amt);
        MockERC20(token).approve(address(gateway), amt);

        vm.expectRevert(abi.encodeWithSignature("FeeOnTransferToken(address)", address(token)));
        gateway.deposit(address(token), amt, 0, address(this));
    }

    function test_deposit_revertIfAmountIsZero() public {
        vm.expectRevert(Gateway.AmountIsZero.selector);
        gateway.deposit(token, 0, 0, alice);
    }

    function test_deposit_revertIfVaultMintsZeroShares() public {
        MockERC20 _token = new MockERC20();
        _token.setDecimals(18);
        MockYieldVaultRealistic _vault = new MockYieldVaultRealistic(address(_token));
        MockChainlinkOracle _oracle = new MockChainlinkOracle(1e8);
        vm.prank(admin);
        treasury.addToWhitelist(address(_token), address(_vault), address(_oracle), 1 hours);

        // 1 share outstanding against 1 token of assets: anything below 1 token rounds to 0 shares
        deal(address(_token), address(this), 1e18 + 1);
        _token.approve(address(_vault), 1e18 + 1);
        _vault.deposit(1, address(this));
        _vault.simulateYield(1e18);

        uint256 _dust = 0.1e18;
        assertGt(gateway.previewDeposit(address(_token), _dust), 0);
        assertEq(_vault.convertToShares(_dust), 0);

        deal(address(_token), alice, _dust);
        vm.startPrank(alice);
        _token.approve(address(gateway), _dust);
        vm.expectRevert(Treasury.ZeroShares.selector);
        gateway.deposit(address(_token), _dust, 0, alice);
        vm.stopPrank();

        assertEq(VUSD.balanceOf(alice), 0);
        assertEq(VUSD.totalSupply(), 0);
        assertEq(_token.balanceOf(alice), _dust);
    }

    function test_deposit_revertIfDepositCapExceeded() public {
        mockOracle.updatePrice(1e8);
        treasury.updateDepositCap(token, 100e6);
        deal(token, alice, 101e6);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), 101e6);
        gateway.deposit(token, 100e6, 0, alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.ExceededDepositCap.selector, token, 101e6, 100e6));
        gateway.deposit(token, 1e6, 0, alice);
        vm.stopPrank();
        assertEq(gateway.maxDeposit(token), 0);
    }

    function test_mint_revertIfDepositCapExceeded() public {
        mockOracle.updatePrice(1e8);
        treasury.updateDepositCap(token, 100e6);
        deal(token, alice, 101e6);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), 101e6);
        gateway.mint(token, 100e18, 100e6, alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.ExceededDepositCap.selector, token, 101e6, 100e6));
        gateway.mint(token, 1e18, 1e6, alice);
        vm.stopPrank();
    }

    function test_redeem_freesDepositCap() public {
        mockOracle.updatePrice(1e8);
        treasury.updateDepositCap(token, 100e6);
        mintPeggedToken(alice, 100e18);
        assertEq(gateway.maxDeposit(token), 0);

        gateway.setWithdrawalDelayEnabled(false);
        vm.prank(alice);
        gateway.redeem(token, 40e18, 0, alice);
        assertEq(gateway.maxDeposit(token), 40e6);
        mintPeggedToken(bob, 40e18);
        assertEq(gateway.maxDeposit(token), 0);
    }

    function test_redeem_afterRequest_freesDepositCap() public {
        mockOracle.updatePrice(1e8);
        treasury.updateDepositCap(token, 100e6);
        mintPeggedToken(alice, 100e18);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), 40e18);
        gateway.requestRedeem(40e18);
        vm.stopPrank();
        assertEq(treasury.netDeposited(token), 100e6, "a request moves only VUSD");

        vm.warp(block.timestamp + gateway.withdrawalDelay());
        mockOracle.updatePrice(1e8); // refresh after warp
        vm.prank(alice);
        gateway.redeem(token, 40e18, 0, alice);
        assertEq(treasury.netDeposited(token), 60e6);
        assertEq(gateway.maxDeposit(token), 40e6);
    }

    function test_mintToAMO_ignoresDepositCap() public {
        mockOracle.updatePrice(1e8);
        treasury.updateDepositCap(token, 100e6);
        mintPeggedToken(alice, 100e18);
        vm.prank(admin);
        gateway.updateAmoMintLimit(10e18);
        gateway.mintToAMO(10e18, bob);
        assertEq(VUSD.balanceOf(bob), 10e18);
    }

    // --- mint only UMM role ---
    function test_mintToAMO_onlyUMMRole() public {
        // add tokens in Treasury to build reserve. Token has 6 decimals.
        deal(address(token), address(treasury), 10000e6);

        // Set AMO mint limit
        vm.prank(admin);
        gateway.updateAmoMintLimit(2000e18);

        uint256 amount = 1000e18; // 1000 PeggedToken
        uint256 initialSupply = VUSD.totalSupply();
        assertEq(VUSD.balanceOf(bob), 0, "Incorrect PeggedToken balance");
        gateway.mintToAMO(amount, bob);
        uint256 newSupply = VUSD.totalSupply();
        assertEq(newSupply, initialSupply + amount, "UMM role should be able to mint PeggedToken");
        assertEq(VUSD.balanceOf(bob), amount, "Incorrect PeggedToken balance");
    }

    function test_mintToAMO_onlyUMMRole_revertIfReceiverIsZeroAddress() public {
        vm.expectRevert(Gateway.AddressIsZero.selector);
        gateway.mintToAMO(100e18, address(0));
    }

    function test_mintToAMO_onlyUMMRole_revertIfNotAuthorized() public {
        bytes32 _role = treasury.UMM_ROLE();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, _role));
        gateway.mintToAMO(100e18, alice);
    }

    function test_mintToAMO_onlyUMMRole_revertIfAmoMintLimitExceeded() public {
        // Set AMO mint limit to 10 PeggedToken
        vm.prank(admin);
        gateway.updateAmoMintLimit(10e18);

        // Try to mint more than the limit
        vm.expectRevert(abi.encodeWithSignature("ExceededMaxMint(uint256,uint256)", 11e18, 10e18));
        gateway.mintToAMO(11e18, bob);
    }

    function test_mintToAMO_onlyUMMRole_amoLimitIndependentOfUserLimit() public {
        mockOracle.updatePrice(1e8);
        // add tokens in Treasury to build reserve. Token has 6 decimals.
        deal(address(token), address(treasury), 200e6);

        // Set AMO mint limit high enough
        vm.prank(admin);
        gateway.updateAmoMintLimit(200e18);

        // update user mint limit to 100 PeggedToken (lower than AMO limit)
        vm.prank(admin);
        gateway.updateMintLimit(100e18);

        // AMO should still be able to mint up to its own limit (200e18), not constrained by user mintLimit
        gateway.mintToAMO(101e18, bob);
        assertEq(VUSD.balanceOf(bob), 101e18, "AMO mint should succeed regardless of user userMintLimit");
    }

    // --- burnFromAMO ---
    function test_burnFromAMO_onlyUMMRole_success() public {
        // Setup: mint AMO tokens
        vm.prank(admin);
        gateway.updateAmoMintLimit(500e18);
        gateway.mintToAMO(300e18, address(this));

        uint256 initialTotalSupply = VUSD.totalSupply();
        uint256 initialAmoSupply = gateway.amoSupply();
        assertEq(initialAmoSupply, 300e18, "Initial AMO supply should be 300");

        // Burn 100 tokens from owner
        uint256 burnAmount = 100e18;
        gateway.burnFromAMO(burnAmount);

        assertEq(VUSD.totalSupply(), initialTotalSupply - burnAmount, "Total supply should decrease");
        assertEq(gateway.amoSupply(), initialAmoSupply - burnAmount, "AMO supply should decrease");
    }

    function test_burnFromAMO_onlyUMMRole_burnAll() public {
        // Setup: mint AMO tokens
        vm.prank(admin);
        gateway.updateAmoMintLimit(500e18);
        gateway.mintToAMO(300e18, address(this));

        // Burn all AMO supply
        gateway.burnFromAMO(300e18);

        assertEq(gateway.amoSupply(), 0, "AMO supply should be zero after burning all");
    }

    function test_burnFromAMO_onlyUMMRole_revertIfNotAuthorized() public {
        bytes32 _role = treasury.UMM_ROLE();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, _role));
        gateway.burnFromAMO(100e18);
    }

    function test_burnFromAMO_onlyUMMRole_revertIfExceedsAmoSupply() public {
        // Setup: mint some AMO tokens
        vm.prank(admin);
        gateway.updateAmoMintLimit(500e18);
        gateway.mintToAMO(100e18, address(this));

        // Approve more than we have minted
        uint256 burnAmount = 150e18;
        // Mint additional regular tokens so we have enough balance, but AMO supply is only 100
        vm.prank(address(gateway));
        VUSD.mint(address(this), 50e18);

        VUSD.approve(address(gateway), burnAmount);
        // Should revert because burn amount exceeds AMO supply, even though we have token balance
        vm.expectRevert(abi.encodeWithSignature("AmoBurnExceedsSupply(uint256,uint256)", burnAmount, 100e18));
        gateway.burnFromAMO(burnAmount);
    }

    function test_burnFromAMO_onlyUMMRole_revertIfZeroAmoSupply() public {
        // Mint some regular tokens (not AMO) to test contract
        vm.prank(address(gateway));
        VUSD.mint(address(this), 100e18);

        // Try to burn when AMO supply is zero
        uint256 burnAmount = 100e18;
        vm.expectRevert(abi.encodeWithSignature("AmoBurnExceedsSupply(uint256,uint256)", burnAmount, 0));
        gateway.burnFromAMO(burnAmount);
    }

    // --- amoSupply <= totalSupply enforcement ---

    /// @dev bob mints 100, AMO mints 10 to alice (stand-in for a Morpho borrower), 10 collateral of
    ///      unharvested yield lands in the treasury, alice redeems her 10. Supply 100, amoSupply 10.
    function _setupAmoFloatRedeemed() internal {
        mockOracle.updatePrice(1e8);
        vm.prank(admin);
        gateway.updateAmoMintLimit(10e18);
        mintPeggedToken(bob, 100e18);
        gateway.mintToAMO(10e18, alice);
        deal(token, address(treasury), IERC20(token).balanceOf(address(treasury)) + 10e6);

        gateway.setWithdrawalDelayEnabled(false);
        vm.prank(alice);
        gateway.redeem(token, 10e18, 0, alice);
    }

    function test_redeem_revertIfBurnBelowAmoSupply() public {
        _setupAmoFloatRedeemed();
        assertEq(VUSD.totalSupply(), 100e18);
        assertEq(gateway.amoSupply(), 10e18);

        // Treasury holds 100 collateral, but the last 10 VUSD may only be retired via burnFromAMO
        uint256 _cap = gateway.previewRedeem(token, 90e18);
        uint256 _out = gateway.previewRedeem(token, 100e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Gateway.ExceededMaxWithdraw.selector, _out, _cap));
        gateway.redeem(token, 100e18, 0, bob);

        vm.prank(bob);
        gateway.redeem(token, 90e18, 0, bob);

        assertEq(VUSD.totalSupply(), gateway.amoSupply(), "supply should stop at amoSupply");
        assertEq(gateway.maxRedeem(bob), 0, "nothing redeemable at the boundary");
        assertEq(gateway.maxWithdraw(token), 0, "nothing withdrawable at the boundary");
        assertEq(gateway.maxMint(), type(uint256).max, "maxMint must not underflow");
        assertEq(
            gateway.harvest(address(0), address(this), type(uint256).max), 10e18, "unharvested yield stays harvestable"
        );
    }

    function test_withdraw_revertIfBurnBelowAmoSupply() public {
        _setupAmoFloatRedeemed();

        uint256 _cap = gateway.previewRedeem(token, 90e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Gateway.ExceededMaxWithdraw.selector, 100e6, _cap));
        gateway.withdraw(token, 100e6, 100e18, bob);
    }

    function test_maxWithdraw_cappedAtSupplyAboveAmoSupply() public {
        _setupAmoFloatRedeemed();

        // Treasury holds 100 collateral, but only 90 VUSD of supply sits above amoSupply
        assertEq(treasury.withdrawable(token), 100e6);
        uint256 _cap = gateway.previewRedeem(token, 90e18);
        assertEq(gateway.maxWithdraw(token), _cap, "capped at previewRedeem(totalSupply - amoSupply)");

        // Withdrawing exactly the cap succeeds and lands supply on amoSupply
        vm.prank(bob);
        gateway.withdraw(token, _cap, 90e18, bob);
        assertEq(VUSD.totalSupply(), gateway.amoSupply());
    }

    function test_redeem_afterRequest_revertIfBurnBelowAmoSupply() public {
        _setupAmoFloatRedeemed();
        gateway.setWithdrawalDelayEnabled(true);

        vm.startPrank(bob);
        VUSD.approve(address(gateway), 100e18);
        gateway.requestRedeem(100e18);
        vm.stopPrank();
        vm.warp(block.timestamp + gateway.withdrawalDelay());
        mockOracle.updatePrice(1e8); // refresh after warp

        uint256 _cap = gateway.previewRedeem(token, 90e18);
        uint256 _out = gateway.previewRedeem(token, 100e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Gateway.ExceededMaxWithdraw.selector, _out, _cap));
        gateway.redeem(token, 100e18, 0, bob);
    }

    /// @dev burnFromAMO lowers totalSupply and amoSupply equally, so it never frees redemption headroom:
    ///      at the boundary the remaining float exits by being bought back and retired by the AMO.
    function test_burnFromAMO_retiresFloatAtBoundary() public {
        _setupAmoFloatRedeemed();
        vm.prank(bob);
        gateway.redeem(token, 90e18, 0, bob);
        assertEq(gateway.maxRedeem(bob), 0);

        // AMO buys back bob's 10 VUSD (existing float, no new supply) and retires its debt
        vm.prank(bob);
        VUSD.transfer(address(this), 10e18);
        assertEq(gateway.maxWithdraw(token), 0, "acquiring float frees no headroom");

        gateway.burnFromAMO(10e18);
        assertEq(gateway.amoSupply(), 0);
        assertEq(VUSD.totalSupply(), 0);
        assertEq(gateway.maxWithdraw(token), 0, "burnFromAMO frees no headroom");
    }

    function test_redeem_unblockedByNewDeposit() public {
        _setupAmoFloatRedeemed();
        vm.prank(bob);
        gateway.redeem(token, 90e18, 0, bob);
        assertEq(gateway.maxRedeem(bob), 0);

        // New collateral-backed supply lifts totalSupply above amoSupply again
        mintPeggedToken(alice, 10e18);
        assertEq(gateway.maxRedeem(bob), 10e18);
        vm.prank(bob);
        gateway.redeem(token, 10e18, 0, bob);
        assertEq(VUSD.totalSupply(), gateway.amoSupply());
    }

    function test_maxRedeem_cappedAtSupplyAboveAmoSupply() public {
        mockOracle.updatePrice(1e8);
        vm.prank(admin);
        gateway.updateAmoMintLimit(10e18);
        mintPeggedToken(bob, 100e18);
        gateway.mintToAMO(10e18, alice);

        assertEq(gateway.maxRedeem(bob), 100e18, "balance is the binding limit");
        assertEq(gateway.maxRedeem(alice), 10e18, "balance is the binding limit");

        deal(token, address(treasury), IERC20(token).balanceOf(address(treasury)) + 10e6);
        gateway.setWithdrawalDelayEnabled(false);
        vm.prank(alice);
        gateway.redeem(token, 10e18, 0, alice);

        assertEq(gateway.maxRedeem(bob), 90e18, "capped at totalSupply - amoSupply");
    }

    // --- mint ---
    function testFuzz_mint(int256 price, uint256 mintFee, uint256 VUSDAmount) public {
        // Bound inputs
        price = bound(price, 0.998e8, 1.002e8);
        mintFee = bound(mintFee, 0, gateway.MAX_FEE_BPS());
        VUSDAmount = bound(VUSDAmount, 1, type(uint256).max / 1e18);

        // Setup test conditions
        mockOracle.updatePrice(price);
        gateway.updateMintFee(token, mintFee);

        uint256 tokenAmount = gateway.previewMint(token, VUSDAmount);
        deal(token, bob, tokenAmount);

        uint256 VUSDBalanceBefore = VUSD.balanceOf(bob);
        uint256 sharesBefore = mockVault.balanceOf(address(treasury));

        vm.startPrank(bob);
        IERC20(token).forceApprove(address(gateway), tokenAmount);
        gateway.mint(token, VUSDAmount, tokenAmount, bob);
        vm.stopPrank();

        // Verify PeggedToken minted
        assertEq(VUSD.balanceOf(bob), VUSDBalanceBefore + VUSDAmount, "Incorrect PeggedToken minted");

        // Verify tokens deposited in vault
        uint256 sharesAfter = mockVault.balanceOf(address(treasury));
        assertEq(sharesAfter, sharesBefore + mockVault.convertToShares(tokenAmount), "Incorrect shares in treasury");
    }

    function test_mint_revertIfAmountIsZero() public {
        vm.expectRevert(Gateway.AmountIsZero.selector);
        gateway.mint(token, 0, 0, alice);
    }

    function test_mint_revertIfTokenIsUnsupported() public {
        uint256 VUSDAmount = 1000e18;
        address token2 = address(new MockERC20());
        uint256 tokenAmount = gateway.previewMint(token, VUSDAmount);
        deal(token2, alice, tokenAmount);

        vm.startPrank(alice);
        IERC20(token2).forceApprove(address(gateway), tokenAmount);
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", token2));
        gateway.mint(token2, VUSDAmount, tokenAmount, alice);
        vm.stopPrank();
    }

    function test_mint_revertIfExcessiveInput() public {
        uint256 VUSDAmount = 1000e18;
        uint256 tokenAmount = gateway.previewMint(token, VUSDAmount);
        deal(token, alice, tokenAmount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), tokenAmount);
        vm.expectRevert(
            abi.encodeWithSignature("TokenAmountIsHigherThanMax(uint256,uint256)", tokenAmount, tokenAmount - 1)
        );
        gateway.mint(token, VUSDAmount, tokenAmount - 1, alice);
        vm.stopPrank();
    }

    function test_mint_revertIfMaxMintExceeded() public {
        // Set mint limit to 100 PeggedToken
        vm.prank(admin);
        gateway.updateMintLimit(100e18);

        uint256 VUSDAmount = 101e18; // Try to mint more than limit
        uint256 tokenAmount = gateway.previewMint(token, VUSDAmount);
        deal(token, alice, tokenAmount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), tokenAmount);
        vm.expectRevert(abi.encodeWithSignature("ExceededMaxMint(uint256,uint256)", VUSDAmount, 100e18));
        gateway.mint(token, VUSDAmount, tokenAmount, alice);
        vm.stopPrank();
    }

    // --- redeem ---
    function testFuzz_redeem(int256 price, uint256 redeemFee, uint256 VUSDAmount) public {
        // Bound inputs
        price = bound(price, 0.998e8, 1.002e8);
        redeemFee = bound(redeemFee, 0, gateway.MAX_FEE_BPS());
        VUSDAmount = bound(VUSDAmount, 1, type(uint256).max / 1e18);

        // Setup test conditions
        gateway.setWithdrawalDelayEnabled(false); // Disable withdrawal delay for instant redeem
        mockOracle.updatePrice(price);
        gateway.updateRedeemFee(token, redeemFee);

        // Mint PeggedToken for testing
        mintPeggedToken(alice, VUSDAmount);

        uint256 expectedToken = gateway.previewRedeem(token, VUSDAmount);
        uint256 tokenBalanceBefore = IERC20(token).balanceOf(alice);
        uint256 VUSDBalanceBefore = VUSD.balanceOf(alice);

        vm.prank(alice);
        gateway.redeem(token, VUSDAmount, expectedToken, alice);

        assertEq(VUSD.balanceOf(alice), VUSDBalanceBefore - VUSDAmount, "PeggedToken balance should decrease");
        assertEq(IERC20(token).balanceOf(alice) - tokenBalanceBefore, expectedToken, "Incorrect tokens received");
    }

    function test_redeem_revertIfTokenIsUnsupported() public {
        uint256 amount = 1000;
        address token2 = makeAddr("token2");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", token2));
        gateway.redeem(token2, amount, 1, alice);
    }

    function test_redeem_revertIfRedeemableIsNotEnough() public {
        uint256 VUSDAmount = mintPeggedToken(bob, 100e18);
        uint256 redeemable = gateway.previewRedeem(token, VUSDAmount);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSignature("RedeemableIsLessThanMinimum(uint256,uint256)", redeemable, redeemable + 1)
        );
        gateway.redeem(token, VUSDAmount, redeemable + 1, bob);
    }

    function test_redeem_revertIfMaxWithdrawExceeded() public {
        uint256 VUSDAmount = 100e18;
        // mint VUSD directly, it is not backed by collateral
        vm.prank(address(gateway));
        VUSD.mint(bob, VUSDAmount);

        // Whitelist bob to bypass withdrawal delay
        gateway.addToInstantRedeemWhitelist(bob);

        uint256 tokenAmount = gateway.previewRedeem(token, VUSDAmount);
        uint256 maxWithdraw = gateway.maxWithdraw(token);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("ExceededMaxWithdraw(uint256,uint256)", tokenAmount, maxWithdraw));
        gateway.redeem(token, VUSDAmount, tokenAmount, bob);
    }

    // --- withdraw ---
    function testFuzz_withdraw(int256 price, uint256 redeemFee, uint256 tokenAmount) public {
        // Bound inputs
        price = bound(price, 0.998e8, 1.002e8);
        redeemFee = bound(redeemFee, 0, gateway.MAX_FEE_BPS());
        tokenAmount = bound(tokenAmount, 1, type(uint128).max);

        // Setup test conditions
        gateway.setWithdrawalDelayEnabled(false); // Disable withdrawal delay for instant withdraw
        mockOracle.updatePrice(price);
        gateway.updateRedeemFee(token, redeemFee);

        // Mint PeggedToken for testing
        uint256 VUSDAmount = gateway.previewWithdraw(token, tokenAmount);
        mintPeggedToken(alice, VUSDAmount);

        uint256 tokenBalanceBefore = IERC20(token).balanceOf(alice);
        uint256 VUSDBalanceBefore = VUSD.balanceOf(alice);

        vm.prank(alice);
        gateway.withdraw(token, tokenAmount, VUSDAmount, alice);

        assertEq(VUSD.balanceOf(alice), VUSDBalanceBefore - VUSDAmount, "PeggedToken balance should decrease");
        assertEq(IERC20(token).balanceOf(alice) - tokenBalanceBefore, tokenAmount, "Incorrect tokens received");
    }

    function test_withdraw_revertIfTokenIsUnsupported() public {
        uint256 amount = 1000;
        address token2 = makeAddr("token2");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", token2));
        gateway.withdraw(token2, amount, 1, alice);
    }

    function test_withdraw_revertIfPeggedExcessiveInput() public {
        uint256 tokenAmount = 1000e6;
        uint256 VUSDAmount = gateway.previewWithdraw(token, tokenAmount);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSignature("PeggedTokenToBurnIsHigherThanMax(uint256,uint256)", VUSDAmount, VUSDAmount - 1)
        );
        gateway.withdraw(token, tokenAmount, VUSDAmount - 1, bob);
    }

    function test_withdraw_revertIfMaxWithdrawExceeded() public {
        uint256 tokenAmount = 1000e6;
        uint256 VUSDAmount = gateway.previewWithdraw(token, tokenAmount);
        uint256 maxWithdraw = gateway.maxWithdraw(token);

        // Whitelist bob to bypass withdrawal delay
        gateway.addToInstantRedeemWhitelist(bob);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("ExceededMaxWithdraw(uint256,uint256)", tokenAmount, maxWithdraw));
        gateway.withdraw(token, tokenAmount, VUSDAmount, bob);
    }

    // --- previewDeposit ---
    function testFuzz_previewDeposit(int256 price, uint256 mintFee, uint256 amount) public {
        // Bound inputs
        price = bound(price, 0.998e8, 1.002e8);
        mintFee = bound(mintFee, 0, gateway.MAX_FEE_BPS());
        amount = bound(amount, 0, type(uint256).max / 1e18);

        // Setup test conditions
        mockOracle.updatePrice(price);
        gateway.updateMintFee(token, mintFee);

        // Calculate expected PeggedToken amount
        (uint256 latestPrice, uint256 unitPrice) = treasury.getPrice(token);
        uint256 maxBps = gateway.MAX_BPS();
        uint256 amountAfterFee = amount.mulDiv((maxBps - gateway.mintFee(token)), maxBps);
        uint256 expectedPeggedToken = latestPrice >= unitPrice
            ? parseAmount(amountAfterFee, token, address(VUSD))
            : parseAmount(amountAfterFee.mulDiv(latestPrice, unitPrice), token, address(VUSD));

        uint256 actualPeggedToken = gateway.previewDeposit(token, amount);
        assertEq(actualPeggedToken, expectedPeggedToken, "Incorrect PeggedToken amount");
    }

    function test_previewDeposit_revertForUnsupportedToken() public {
        address token2 = makeAddr("token2");
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", token2));
        gateway.previewDeposit(token2, 100e18);
    }

    function test_previewDeposit_wbtcLikeCollateral_parityPrice_mints1to1() public {
        MockERC20 _wbtc = new MockERC20();
        _wbtc.setDecimals(8);
        MockYieldVault _wbtcVault = new MockYieldVault(address(_wbtc));
        MockChainlinkOracle _wbtcBtcOracle = new MockChainlinkOracle(1e8);

        vm.prank(admin);
        treasury.addToWhitelist(address(_wbtc), address(_wbtcVault), address(_wbtcBtcOracle), 1 hours);

        uint256 _amountIn = 1e8; // 1 WBTC (8 decimals)
        uint256 _peggedTokenOut = gateway.previewDeposit(address(_wbtc), _amountIn);
        assertEq(_peggedTokenOut, 1e18);
    }

    function test_previewDeposit_hemiBtcLikeCollateral_withinTolerance_mintsAtDiscount() public {
        MockERC20 _hemiBtc = new MockERC20();
        _hemiBtc.setDecimals(8);
        MockYieldVault _hemiBtcVault = new MockYieldVault(address(_hemiBtc));
        MockChainlinkOracle _hemiBtcBtcOracle = new MockChainlinkOracle(0.995e8);

        vm.prank(admin);
        treasury.addToWhitelist(address(_hemiBtc), address(_hemiBtcVault), address(_hemiBtcBtcOracle), 1 hours);

        uint256 _amountIn = 1e8; // 1 hemiBTC (8 decimals)
        uint256 _peggedTokenOut = gateway.previewDeposit(address(_hemiBtc), _amountIn);
        assertEq(_peggedTokenOut, 995e15); // 0.995 vetBTC (18 decimals)
    }

    // --- previewMint ---
    function testFuzz_previewMint(int256 price, uint256 mintFee, uint256 VUSDAmount) public {
        // Bound inputs
        price = bound(price, 0.998e8, 1.002e8);
        mintFee = bound(mintFee, 0, gateway.MAX_FEE_BPS());
        VUSDAmount = bound(VUSDAmount, 0, type(uint256).max / 1e18);

        // Setup test conditions
        mockOracle.updatePrice(price);
        gateway.updateMintFee(token, mintFee);

        uint256 actualToken = gateway.previewMint(token, VUSDAmount);
        assertGe(gateway.previewDeposit(token, actualToken), VUSDAmount, "Mints less than requested");
        if (actualToken > 0) {
            assertLt(gateway.previewDeposit(token, actualToken - 1), VUSDAmount, "Not the least input");
        }
    }

    function test_previewMint_revertForUnsupportedToken() public {
        address token2 = address(new MockERC20());
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", token2));
        gateway.previewMint(token2, 100e18);
    }

    // --- previewRedeem ---
    function testFuzz_previewRedeem(int256 price, uint256 redeemFee, uint256 VUSDAmount) public {
        // Bound inputs
        price = bound(price, 0.998e8, 1.002e8); // Price within 0.2% of $1
        redeemFee = bound(redeemFee, 0, gateway.MAX_FEE_BPS());
        VUSDAmount = bound(VUSDAmount, 0, type(uint256).max / 1e18);
        // Setup test conditions
        mockOracle.updatePrice(price);
        gateway.updateRedeemFee(token, redeemFee);

        // Calculate expected token amount
        (uint256 latestPrice, uint256 unitPrice) = treasury.getPrice(token);
        uint256 maxBps = gateway.MAX_BPS();
        uint256 VUSDAfterFee = VUSDAmount.mulDiv((maxBps - gateway.redeemFee(token)), maxBps);
        uint256 expectedToken = latestPrice <= unitPrice
            ? parseAmount(VUSDAfterFee, address(VUSD), token)
            : parseAmount(VUSDAfterFee.mulDiv(unitPrice, latestPrice), address(VUSD), token);

        uint256 actualToken = gateway.previewRedeem(token, VUSDAmount);
        assertEq(actualToken, expectedToken, "Incorrect token amount");
    }

    function test_previewRedeem_revertForUnsupportedToken() public {
        address token2 = makeAddr("token2");
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", token2));
        gateway.previewRedeem(token2, 100e18);
    }

    function test_previewRedeem_wbtcLikeCollateral_parityPrice_redeems1to1() public {
        MockERC20 _wbtc = new MockERC20();
        _wbtc.setDecimals(8);
        MockYieldVault _wbtcVault = new MockYieldVault(address(_wbtc));
        MockChainlinkOracle _wbtcBtcOracle = new MockChainlinkOracle(1e8);

        vm.prank(admin);
        treasury.addToWhitelist(address(_wbtc), address(_wbtcVault), address(_wbtcBtcOracle), 1 hours);

        uint256 _peggedTokenIn = 2e18;
        uint256 _tokenOut = gateway.previewRedeem(address(_wbtc), _peggedTokenIn);
        assertEq(_tokenOut, 2e8); // 2 WBTC (8 decimals)
    }

    // --- previewWithdraw ---
    function testFuzz_previewWithdraw(int256 price, uint256 redeemFee, uint256 tokenAmount) public {
        // Bound inputs
        price = bound(price, 0.998e8, 1.002e8);
        redeemFee = bound(redeemFee, 0, gateway.MAX_FEE_BPS());
        tokenAmount = bound(tokenAmount, 0, type(uint128).max);

        // Setup test conditions
        mockOracle.updatePrice(price);
        gateway.updateRedeemFee(token, redeemFee);

        uint256 actualPeggedToken = gateway.previewWithdraw(token, tokenAmount);
        assertGe(gateway.previewRedeem(token, actualPeggedToken), tokenAmount, "Redeems less than requested");
        if (actualPeggedToken > 0) {
            assertLt(gateway.previewRedeem(token, actualPeggedToken - 1), tokenAmount, "Not the least input");
        }
    }

    function test_previewWithdraw_revertForUnsupportedToken() public {
        address token2 = makeAddr("token2");
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", token2));
        gateway.previewWithdraw(token2, 100e6);
    }

    // --- update mint limit ---
    function test_updateMintLimit() public {
        uint256 newMintLimit = 1000 ether; // amount in PeggedToken decimal
        vm.prank(admin);
        gateway.updateMintLimit(newMintLimit);
        assertEq(gateway.mintLimit(), newMintLimit, "Mint limit should be updated");
    }

    function test_updateMintLimit_revertIfNotDefaultAdminRole() public {
        uint256 newMintLimit = 1000 ether; // amount in PeggedToken decimal
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", bob, 0x00));
        gateway.updateMintLimit(newMintLimit);
    }

    // --- update AMO mint limit ---
    function test_updateAmoMintLimit_success() public {
        uint256 newAmoMintLimit = 5000e18;
        vm.prank(admin);
        gateway.updateAmoMintLimit(newAmoMintLimit);
        assertEq(gateway.amoMintLimit(), newAmoMintLimit, "AMO mint limit should be updated");
    }

    function test_updateAmoMintLimit_revertIfNotDefaultAdminRole() public {
        uint256 newAmoMintLimit = 5000e18;
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", bob, 0x00));
        gateway.updateAmoMintLimit(newAmoMintLimit);
    }

    function test_updateAmoMintLimit_revertIfBelowCurrentAmoSupply() public {
        // Setup: mint some AMO tokens first
        deal(address(token), address(treasury), 1000e6);
        vm.prank(admin);
        gateway.updateAmoMintLimit(500e18);
        gateway.mintToAMO(300e18, bob);

        // Try to set limit below current AMO supply
        uint256 newAmoMintLimit = 200e18;
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSignature("InvalidAmoMintLimit(uint256,uint256)", newAmoMintLimit, 300e18));
        gateway.updateAmoMintLimit(newAmoMintLimit);
    }

    function test_updateAmoMintLimit_allowZeroWhenAmoSupplyIsZero() public {
        // Set limit to zero when AMO supply is zero should succeed
        vm.prank(admin);
        gateway.updateAmoMintLimit(0);
        assertEq(gateway.amoMintLimit(), 0, "AMO mint limit should be set to zero");
    }

    // --- updateMintFee (per-token) ---

    function test_updateMintFeePerToken_success() public {
        gateway.updateMintFee(token, 100);
        assertEq(gateway.mintFee(token), 100);
    }

    function test_updateMintFeePerToken_revertIfNotMaintainerRole() public {
        bytes32 _role = treasury.MAINTAINER_ROLE();
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", bob, _role));
        gateway.updateMintFee(token, 100);
    }

    function test_updateMintFeePerToken_revertIfFeeExceedsMax() public {
        uint256 newFee = 501;
        vm.expectRevert(abi.encodeWithSignature("InvalidMintFee(uint256)", newFee));
        gateway.updateMintFee(token, newFee);
    }

    function test_updateMintFeePerToken_revertIfTokenNotWhitelisted() public {
        address fakeToken = makeAddr("fakeToken");
        vm.expectRevert(abi.encodeWithSignature("TokenNotWhitelisted(address)", fakeToken));
        gateway.updateMintFee(fakeToken, 100);
    }

    function test_updateMintFeePerToken_emitsEvent() public {
        vm.expectEmit(true, false, false, true);
        emit Gateway.MintFeeUpdated(token, 0, 100);
        gateway.updateMintFee(token, 100);
    }

    function test_updateMintFeePerToken_defaultIsZero() public view {
        assertEq(gateway.mintFee(token), 0);
    }

    // --- updateRedeemFee (per-token) ---

    function test_updateRedeemFeePerToken_success() public {
        gateway.updateRedeemFee(token, 50);
        assertEq(gateway.redeemFee(token), 50);
    }

    function test_updateRedeemFeePerToken_revertIfNotMaintainerRole() public {
        bytes32 _role = treasury.MAINTAINER_ROLE();
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", bob, _role));
        gateway.updateRedeemFee(token, 50);
    }

    function test_updateRedeemFeePerToken_revertIfFeeExceedsMax() public {
        uint256 newFee = 501;
        vm.expectRevert(abi.encodeWithSignature("InvalidRedeemFee(uint256)", newFee));
        gateway.updateRedeemFee(token, newFee);
    }

    function test_updateRedeemFeePerToken_revertIfTokenNotWhitelisted() public {
        address fakeToken = makeAddr("fakeToken");
        vm.expectRevert(abi.encodeWithSignature("TokenNotWhitelisted(address)", fakeToken));
        gateway.updateRedeemFee(fakeToken, 50);
    }

    function test_updateRedeemFeePerToken_emitsEvent() public {
        vm.expectEmit(true, false, false, true);
        emit Gateway.RedeemFeeUpdated(token, 0, 50);
        gateway.updateRedeemFee(token, 50);
    }

    function test_updateRedeemFeePerToken_defaultIsZero() public view {
        assertEq(gateway.redeemFee(token), 0);
    }

    // --- per-token fee takes priority over global ---

    function test_deposit_usesPerTokenMintFeeOverGlobal() public {
        mockOracle.updatePrice(1e8);
        // Set per-token mint fee to 200 BPS (2%)
        gateway.updateMintFee(token, 200);

        uint256 depositAmount = 1000 * 10 ** MockERC20(token).decimals();
        deal(token, alice, depositAmount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), depositAmount);
        uint256 peggedTokenOut = gateway.previewDeposit(token, depositAmount);
        gateway.deposit(token, depositAmount, peggedTokenOut, alice);
        vm.stopPrank();

        // Per-token fee of 200 BPS (2%) should apply: 1000 * 0.98 = 980 VUSD
        assertEq(VUSD.balanceOf(alice), 980e18);
    }

    function test_redeem_usesPerTokenRedeemFeeOverGlobal() public {
        gateway.setWithdrawalDelayEnabled(false);
        mockOracle.updatePrice(1e8);
        // Set per-token redeem fee to 100 BPS (1%)
        gateway.updateRedeemFee(token, 100);

        mintPeggedToken(alice, 1000e18);

        uint256 redeemAmount = 1000e18;
        uint256 expectedTokenOut = gateway.previewRedeem(token, redeemAmount);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), redeemAmount);
        gateway.redeem(token, redeemAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // Per-token fee of 100 BPS (1%): 1000 * 0.99 = 990 after fee
        uint256 afterFee = redeemAmount * (10_000 - 100) / 10_000;
        uint256 expected = afterFee / 10 ** (18 - MockERC20(token).decimals());
        assertEq(IERC20(token).balanceOf(alice), expected);
    }

    // --- peg band affects deposit (mint) pricing ---

    function test_deposit_withinPegBand_mints1to1() public {
        // Set peg band to 50 BPS (0.5%)
        vm.prank(admin);
        treasury.updatePegBand(token, 50);

        // Price = 0.996 (0.4% below peg, within 0.5% peg band)
        mockOracle.updatePrice(0.996e8);

        uint256 depositAmount = 1000 * 10 ** MockERC20(token).decimals();
        deal(token, alice, depositAmount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), depositAmount);
        uint256 peggedTokenOut = gateway.previewDeposit(token, depositAmount);
        gateway.deposit(token, depositAmount, peggedTokenOut, alice);
        vm.stopPrank();

        // Should mint 1:1 (1000 VUSD) since price is within peg band
        assertEq(VUSD.balanceOf(alice), 1000e18);
    }

    function test_deposit_belowPegBand_mintsAtDiscount() public {
        // Set peg band to 50 BPS (0.5%)
        vm.prank(admin);
        treasury.updatePegBand(token, 50);

        // Price = 0.990 (1% below peg, outside 0.5% peg band)
        mockOracle.updatePrice(0.99e8);

        uint256 depositAmount = 1000 * 10 ** MockERC20(token).decimals();
        deal(token, alice, depositAmount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), depositAmount);
        uint256 peggedTokenOut = gateway.previewDeposit(token, depositAmount);
        gateway.deposit(token, depositAmount, peggedTokenOut, alice);
        vm.stopPrank();

        // Should mint discounted: 1000 * 0.990 = 990 VUSD
        assertEq(VUSD.balanceOf(alice), 990e18);
    }

    function test_deposit_zeroPegBand_mintsAtDiscount() public {
        // Default peg band = 0, any price below unitPrice triggers discount
        mockOracle.updatePrice(0.999e8);

        uint256 depositAmount = 1000 * 10 ** MockERC20(token).decimals();
        deal(token, alice, depositAmount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), depositAmount);
        uint256 peggedTokenOut = gateway.previewDeposit(token, depositAmount);
        gateway.deposit(token, depositAmount, peggedTokenOut, alice);
        vm.stopPrank();

        // With pegBand=0, price 0.999 < unitPrice 1.0, so discount applies
        // 1000 * 0.999 = 999 VUSD
        assertEq(VUSD.balanceOf(alice), 999e18);
    }

    // --- peg band affects redeem (withdraw) pricing ---

    function test_redeem_withinPegBand_redeems1to1() public {
        // Disable withdrawal delay for instant redeem
        gateway.setWithdrawalDelayEnabled(false);

        // First mint some VUSD at price=1.0
        mockOracle.updatePrice(1e8);
        mintPeggedToken(alice, 1000e18);

        // Set peg band to 50 BPS (0.5%) and per-token redeem fee to 30 BPS
        vm.prank(admin);
        treasury.updatePegBand(token, 50);
        gateway.updateRedeemFee(token, 30);

        // Price = 1.004 (0.4% above peg, within 0.5% peg band)
        mockOracle.updatePrice(1.004e8);

        uint256 redeemAmount = 100e18;
        uint256 expectedTokenOut = gateway.previewRedeem(token, redeemAmount);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), redeemAmount);
        gateway.redeem(token, redeemAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // Within peg band → no price discount (1:1 on price), but 30 BPS per-token redeem fee applies
        // 100e18 * (10000-30)/10000 = 99.7e18, converted to 6 decimals = 99_700_000
        uint256 redeemFee = gateway.redeemFee(token);
        uint256 expectedAfterFee = redeemAmount * (10_000 - redeemFee) / 10_000;
        uint256 expectedTokens = expectedAfterFee / 10 ** (18 - MockERC20(token).decimals());
        assertEq(IERC20(token).balanceOf(alice), expectedTokens);
    }

    function test_redeem_abovePegBand_redeemsAtDiscount() public {
        // Disable withdrawal delay for instant redeem
        gateway.setWithdrawalDelayEnabled(false);

        // First mint some VUSD at price=1.0
        mockOracle.updatePrice(1e8);
        mintPeggedToken(alice, 1000e18);

        // Set peg band to 50 BPS (0.5%) and per-token redeem fee to 30 BPS
        vm.prank(admin);
        treasury.updatePegBand(token, 50);
        gateway.updateRedeemFee(token, 30);

        // Price = 1.008 (0.8% above peg, outside 0.5% peg band)
        mockOracle.updatePrice(1.008e8);

        uint256 redeemAmount = 1000e18;
        uint256 expectedTokenOut = gateway.previewRedeem(token, redeemAmount);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), redeemAmount);
        gateway.redeem(token, redeemAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // Outside peg band → price discount applied, plus 30 BPS per-token redeem fee
        // 1000e18 * (10000-30)/10000 = 997e18 (after fee)
        // 997e18 * 1e8 / 1.008e8 (discount) → converted to 6 decimals
        uint256 redeemFee = gateway.redeemFee(token);
        uint256 afterFee = redeemAmount * (10_000 - redeemFee) / 10_000;
        uint256 discounted = afterFee * 1e8 / 1.008e8;
        uint256 expected = discounted / 10 ** (18 - MockERC20(token).decimals());
        assertApproxEqAbs(IERC20(token).balanceOf(alice), expected, 1);
    }

    function test_redeem_zeroPegBand_redeemsAtDiscount() public {
        // Disable withdrawal delay for instant redeem
        gateway.setWithdrawalDelayEnabled(false);

        // First mint some VUSD at price=1.0
        mockOracle.updatePrice(1e8);
        mintPeggedToken(alice, 1000e18);

        // Default peg band = 0, pegCeiling = unitPrice = 1.0
        // Set per-token redeem fee to 30 BPS
        gateway.updateRedeemFee(token, 30);

        // Price = 1.001 (above unitPrice, outside zero band)
        mockOracle.updatePrice(1.001e8);

        uint256 redeemAmount = 1000e18;
        uint256 expectedTokenOut = gateway.previewRedeem(token, redeemAmount);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), redeemAmount);
        gateway.redeem(token, redeemAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // With pegBand=0, pegCeiling = 1.0, price 1.001 > 1.0 → discount path
        // afterFee = 1000e18 * (10000-30)/10000 = 997e18
        // discounted = 997e18 * 1e8 / 1.001e8
        uint256 redeemFee = gateway.redeemFee(token);
        uint256 afterFee = redeemAmount * (10_000 - redeemFee) / 10_000;
        uint256 discounted = afterFee * 1e8 / 1.001e8;
        uint256 expected = discounted / 10 ** (18 - MockERC20(token).decimals());
        assertApproxEqAbs(IERC20(token).balanceOf(alice), expected, 1);
    }

    function test_deposit_zeroPegBand_mints1to1_atExactPeg() public {
        // Default peg band = 0, pegFloor = unitPrice = 1.0
        // Price = exactly 1.0 → should mint 1:1
        mockOracle.updatePrice(1e8);

        uint256 depositAmount = 1000 * 10 ** MockERC20(token).decimals();
        deal(token, alice, depositAmount);

        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), depositAmount);
        uint256 peggedTokenOut = gateway.previewDeposit(token, depositAmount);
        gateway.deposit(token, depositAmount, peggedTokenOut, alice);
        vm.stopPrank();

        // With pegBand=0, price == unitPrice (1.0 >= 1.0) → 1:1 path
        assertEq(VUSD.balanceOf(alice), 1000e18);
    }

    function test_redeem_zeroPegBand_redeems1to1_atExactPeg() public {
        // Disable withdrawal delay for instant redeem
        gateway.setWithdrawalDelayEnabled(false);

        // First mint some VUSD at price=1.0
        mockOracle.updatePrice(1e8);
        mintPeggedToken(alice, 1000e18);

        // Default peg band = 0, pegCeiling = unitPrice = 1.0
        // Set per-token redeem fee to 30 BPS
        gateway.updateRedeemFee(token, 30);

        // Price = exactly 1.0 → should redeem 1:1 (minus fee)
        uint256 redeemAmount = 100e18;
        uint256 expectedTokenOut = gateway.previewRedeem(token, redeemAmount);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), redeemAmount);
        gateway.redeem(token, redeemAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // With pegBand=0, price == unitPrice (1.0 <= 1.0) → 1:1 path, only per-token redeem fee applies
        uint256 redeemFee = gateway.redeemFee(token);
        uint256 expectedAfterFee = redeemAmount * (10_000 - redeemFee) / 10_000;
        uint256 expectedTokens = expectedAfterFee / 10 ** (18 - MockERC20(token).decimals());
        assertEq(IERC20(token).balanceOf(alice), expectedTokens);
    }

    function test_maxDeposit() public {
        mockOracle.updatePrice(1e8);
        assertEq(gateway.maxDeposit(token), type(uint256).max);
        treasury.updateDepositCap(token, 100e6);
        mintPeggedToken(alice, 30e18);
        assertEq(gateway.maxDeposit(token), 70e6);
    }

    function test_maxDeposit_returnZeroIfDepositPaused() public {
        treasury.setDepositActive(token, false);
        assertEq(gateway.maxDeposit(token), 0);
    }

    function test_maxDeposit_returnZeroIfNotWhitelisted() public {
        assertEq(gateway.maxDeposit(address(new MockERC20())), 0);
    }

    function test_maxDeposit_capBelowNetDeposited() public {
        mockOracle.updatePrice(1e8);
        mintPeggedToken(alice, 100e18);

        // A cap below net deposits stops deposits, not redemptions
        treasury.updateDepositCap(token, 50e6);
        assertEq(gateway.maxDeposit(token), 0);
        gateway.setWithdrawalDelayEnabled(false);
        vm.prank(alice);
        gateway.redeem(token, 10e18, 0, alice);
        assertEq(IERC20(token).balanceOf(alice), 10e6);
        assertEq(treasury.netDeposited(token), 90e6);
        assertEq(gateway.maxDeposit(token), 0, "90 net deposited is still past the cap");
    }

    function test_maxDeposit_cappedByMintLimit() public {
        mockOracle.updatePrice(1e8);
        vm.prank(admin);
        gateway.updateMintLimit(100e18);
        mintPeggedToken(alice, 70e18);
        assertEq(gateway.maxDeposit(token), 30e6);

        deal(token, bob, 30e6);
        vm.startPrank(bob);
        IERC20(token).forceApprove(address(gateway), 30e6);
        gateway.deposit(token, 30e6, 0, bob);
        vm.stopPrank();
        assertEq(gateway.maxDeposit(token), 0);
    }

    function testFuzz_maxDeposit_depositAtMaxSucceeds(int256 price, uint256 mintFee, uint256 mintLimit) public {
        mockOracle.updatePrice(bound(price, 0.99e8, 1.01e8));
        gateway.updateMintFee(token, bound(mintFee, 0, gateway.MAX_FEE_BPS()));
        vm.prank(admin);
        gateway.updateMintLimit(bound(mintLimit, 1e18, 1e30));

        uint256 _max = gateway.maxDeposit(token);
        deal(token, bob, _max);
        vm.startPrank(bob);
        IERC20(token).forceApprove(address(gateway), _max);
        gateway.deposit(token, _max, 0, bob);
        vm.stopPrank();
        assertLe(VUSD.totalSupply(), gateway.mintLimit());
        assertLt(gateway.maxMint(), 1e13, "maxDeposit is tight");
    }

    function test_maxDeposit_returnZeroIfPriceStale() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        assertEq(gateway.maxDeposit(token), 0);
    }

    function test_maxDeposit_returnZeroIfPriceOutOfTolerance() public {
        mockOracle.updatePrice(0.98e8);
        assertEq(gateway.maxDeposit(token), 0);
    }

    function test_maxWithdraw_returnZeroIfWithdrawPaused() public {
        mockOracle.updatePrice(1e8);
        mintPeggedToken(bob, 100e18);
        treasury.setWithdrawActive(token, false);
        assertEq(gateway.maxWithdraw(token), 0);
    }

    function test_maxWithdraw_returnZeroIfPriceStale() public {
        mockOracle.updatePrice(1e8);
        mintPeggedToken(bob, 100e18);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        assertEq(gateway.maxWithdraw(token), 0);
    }

    function test_maxWithdraw_returnZeroIfPriceOutOfTolerance() public {
        mockOracle.updatePrice(1e8);
        mintPeggedToken(bob, 100e18);
        mockOracle.updatePrice(1.02e8);
        assertEq(gateway.maxWithdraw(token), 0);
    }

    function test_maxWithdraw_returnZeroIfNotWhitelisted() public {
        mockOracle.updatePrice(1e8);
        mintPeggedToken(bob, 100e18);
        assertEq(gateway.maxWithdraw(address(new MockERC20())), 0);
    }

    function test_maxWithdraw_withdrawAtMaxSucceeds() public {
        mockOracle.updatePrice(1e8);
        mintPeggedToken(bob, 100e18);
        gateway.setWithdrawalDelayEnabled(false);

        uint256 _max = gateway.maxWithdraw(token);
        assertEq(_max, 100e6);
        vm.prank(bob);
        gateway.withdraw(token, _max, type(uint256).max, bob);
        assertEq(IERC20(token).balanceOf(bob), _max);
        assertEq(gateway.maxWithdraw(token), 0);
    }

    function test_maxWithdraw_withdrawAtMaxSucceeds_offParWithFee() public {
        mockOracle.updatePrice(1.00777e8);
        gateway.updateRedeemFee(token, 30);
        mintPeggedToken(bob, 1_000_000e18);
        gateway.setWithdrawalDelayEnabled(false);

        uint256 _max = gateway.maxWithdraw(token);
        assertLe(gateway.previewWithdraw(token, _max), VUSD.totalSupply());
        vm.prank(bob);
        gateway.withdraw(token, _max, type(uint256).max, bob);
        assertEq(IERC20(token).balanceOf(bob), _max);
    }

    function test_maxMint() public {
        // With zero supply
        vm.prank(admin);
        gateway.updateMintLimit(100e18);
        assertEq(gateway.maxMint(), 100e18);
        // Increase total supply via owner mint
        vm.prank(address(gateway));
        VUSD.mint(address(this), 60e18);
        assertEq(gateway.maxMint(), 40e18);
        // Set limit below current supply → zero
        vm.prank(admin);
        gateway.updateMintLimit(10e18);
        assertEq(gateway.maxMint(), 0);
    }

    function test_maxRedeem() public {
        // With zero balance
        assertEq(gateway.maxRedeem(alice), 0);
        // mint 50 PeggedToken to alice
        vm.prank(address(gateway));
        VUSD.mint(alice, 50e18);
        assertEq(gateway.maxRedeem(alice), 50e18);
    }

    function test_maxWithdraw() public {
        assertEq(gateway.maxWithdraw(token), 0);

        // Treasury liquidity alone is not withdrawable: there is no supply to redeem
        deal(address(token), address(treasury), 50e18);
        assertEq(gateway.maxWithdraw(token), 0);

        // With supply, the redeemable supply is the binding limit
        mockOracle.updatePrice(1e8);
        mintPeggedToken(bob, 100e18);
        assertEq(gateway.maxWithdraw(token), gateway.previewRedeem(token, 100e18));
    }

    function test_owner_and_treasury_views() public view {
        assertEq(gateway.owner(), admin);
        assertEq(gateway.treasury(), address(treasury));
    }

    // --- Withdrawal Delay & Request Redeem Tests ---

    function test_requestRedeem() public {
        uint256 VUSDAmount = 100e18;

        // Mint VUSD to alice
        mintPeggedToken(alice, VUSDAmount);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);

        uint256 claimableAt = block.timestamp + 7 days;

        vm.expectEmit(true, false, false, true);
        emit Gateway.RedeemRequested(alice, VUSDAmount, claimableAt);

        gateway.requestRedeem(VUSDAmount);
        vm.stopPrank();

        // Verify request was created
        (uint256 locked, uint256 claimable) = gateway.getRedeemRequest(alice);
        assertEq(locked, VUSDAmount, "Incorrect locked amount");
        assertEq(claimable, claimableAt, "Incorrect claimable time");

        // Verify VUSD was transferred to gateway
        assertEq(VUSD.balanceOf(alice), 0, "Alice should have 0 VUSD");
        assertEq(VUSD.balanceOf(address(gateway)), VUSDAmount, "Gateway should have locked VUSD");
    }

    function test_requestRedeem_mergingRequests() public {
        uint256 firstAmount = 50e18;
        uint256 secondAmount = 30e18;

        // Mint VUSD to alice
        mintPeggedToken(alice, firstAmount + secondAmount);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), firstAmount + secondAmount);

        // First request
        gateway.requestRedeem(firstAmount);
        uint256 firstClaimableAt = block.timestamp + 7 days;

        (uint256 locked1, uint256 claimable1) = gateway.getRedeemRequest(alice);
        assertEq(locked1, firstAmount, "First request amount incorrect");
        assertEq(claimable1, firstClaimableAt, "First claimable time incorrect");

        // Advance time by 3 days
        vm.warp(block.timestamp + 3 days);

        // Second request - should merge and reset timer
        gateway.requestRedeem(secondAmount);
        uint256 secondClaimableAt = block.timestamp + 7 days;

        (uint256 locked2, uint256 claimable2) = gateway.getRedeemRequest(alice);
        assertEq(locked2, firstAmount + secondAmount, "Merged amount incorrect");
        assertEq(claimable2, secondClaimableAt, "Timer should be reset");

        vm.stopPrank();
    }

    function test_requestRedeem_revertIfZeroAmount() public {
        vm.prank(alice);
        vm.expectRevert(Gateway.AmountIsZero.selector);
        gateway.requestRedeem(0);
    }

    function test_requestRedeem_revertIfWithdrawalDelayDisabled() public {
        // Disable withdrawal delay
        gateway.setWithdrawalDelayEnabled(false);

        uint256 VUSDAmount = 100e18;
        mintPeggedToken(alice, VUSDAmount);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);

        vm.expectRevert(Gateway.WithdrawalDelayFeatureNotEnabled.selector);
        gateway.requestRedeem(VUSDAmount);
        vm.stopPrank();
    }

    function test_cancelRedeemRequest() public {
        uint256 VUSDAmount = 100e18;

        // Setup: Create a redeem request
        mintPeggedToken(alice, VUSDAmount);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);
        gateway.requestRedeem(VUSDAmount);

        assertEq(VUSD.balanceOf(alice), 0, "Alice should have 0 VUSD after request");

        // Cancel the request
        vm.expectEmit(true, false, false, true);
        emit Gateway.RedeemRequestCancelled(alice, VUSDAmount);

        gateway.cancelRedeemRequest();
        vm.stopPrank();

        // Verify request was deleted
        (uint256 locked, uint256 claimable) = gateway.getRedeemRequest(alice);
        assertEq(locked, 0, "Locked amount should be 0");
        assertEq(claimable, 0, "Claimable time should be 0");

        // Verify VUSD was returned to alice
        assertEq(VUSD.balanceOf(alice), VUSDAmount, "Alice should have VUSD back");
        assertEq(VUSD.balanceOf(address(gateway)), 0, "Gateway should have 0 VUSD");
    }

    function test_cancelRedeemRequest_revertIfNoRequest() public {
        vm.prank(alice);
        vm.expectRevert(Gateway.NoActiveWithdrawalRequest.selector);
        gateway.cancelRedeemRequest();
    }

    function test_redeem_afterRequest_fullAmount() public {
        uint256 VUSDAmount = 100e18;

        // Setup: Create and wait for redeem request
        mintPeggedToken(alice, VUSDAmount);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);
        gateway.requestRedeem(VUSDAmount);

        // Fast forward past the delay
        vm.warp(block.timestamp + 7 days + 1);

        // Update oracle to prevent stale price error
        mockOracle.updatePrice(0.999e8);

        // Redeem the full locked amount
        uint256 expectedTokenOut = gateway.previewRedeem(token, VUSDAmount);
        uint256 tokenBalanceBefore = IERC20(token).balanceOf(alice);

        gateway.redeem(token, VUSDAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // Verify tokens received
        assertEq(
            IERC20(token).balanceOf(alice) - tokenBalanceBefore, expectedTokenOut, "Should receive correct token amount"
        );

        // Verify request was deleted
        (uint256 locked,) = gateway.getRedeemRequest(alice);
        assertEq(locked, 0, "Request should be deleted");

        // Verify VUSD was burned from gateway
        assertEq(VUSD.balanceOf(address(gateway)), 0, "Gateway should have 0 VUSD");
    }

    function test_redeem_afterRequest_revertIfBlacklisted() public {
        uint256 VUSDAmount = 100e18;

        mintPeggedToken(alice, VUSDAmount);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);
        gateway.requestRedeem(VUSDAmount);
        vm.stopPrank();

        vm.warp(block.timestamp + 7 days + 1);
        mockOracle.updatePrice(0.999e8);

        VUSD.addToBlacklist(alice);

        uint256 _tokenAmount = gateway.previewRedeem(token, VUSDAmount);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.redeem(token, VUSDAmount, 0, bob);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.withdraw(token, _tokenAmount, type(uint256).max, bob);
        vm.stopPrank();

        (uint256 _locked,) = gateway.getRedeemRequest(alice);
        assertEq(_locked, VUSDAmount, "Request should remain locked");
        assertEq(VUSD.balanceOf(address(gateway)), VUSDAmount, "Gateway should still hold locked VUSD");
    }

    function test_redeem_afterRequest_partialAmount() public {
        uint256 VUSDAmount = 100e18;
        uint256 redeemAmount = 60e18;

        // Setup: Create and wait for redeem request
        mintPeggedToken(alice, VUSDAmount);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);
        gateway.requestRedeem(VUSDAmount);

        // Fast forward past the delay
        vm.warp(block.timestamp + 7 days + 1);

        // Update oracle to prevent stale price error
        mockOracle.updatePrice(0.999e8);

        // Redeem partial amount
        uint256 expectedTokenOut = gateway.previewRedeem(token, redeemAmount);
        gateway.redeem(token, redeemAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // Verify partial request remains
        (uint256 locked,) = gateway.getRedeemRequest(alice);
        assertEq(locked, VUSDAmount - redeemAmount, "Should have remaining locked amount");

        // Verify VUSD balance in gateway
        assertEq(VUSD.balanceOf(address(gateway)), VUSDAmount - redeemAmount, "Gateway should have remaining VUSD");
    }

    function test_redeem_afterRequest_excessAmount_whitelisted() public {
        uint256 amountLocked = 100e18;
        uint256 VUSDExtra = 50e18;
        uint256 totalRedeem = amountLocked + VUSDExtra;

        // Whitelist alice for instant redeem
        gateway.addToInstantRedeemWhitelist(alice);

        // Setup: Create request and also keep some VUSD in wallet
        mintPeggedToken(alice, totalRedeem);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), amountLocked);
        gateway.requestRedeem(amountLocked);

        // alice still has VUSDExtra in wallet
        assertEq(VUSD.balanceOf(alice), VUSDExtra, "Alice should have extra VUSD");

        // Fast forward past the delay
        vm.warp(block.timestamp + 7 days + 1);

        // Update oracle to prevent stale price error
        mockOracle.updatePrice(0.999e8);

        // Redeem more than locked amount (should use locked + wallet)
        uint256 expectedTokenOut = gateway.previewRedeem(token, totalRedeem);
        gateway.redeem(token, totalRedeem, expectedTokenOut, alice);
        vm.stopPrank();

        // Verify request was deleted
        (uint256 locked,) = gateway.getRedeemRequest(alice);
        assertEq(locked, 0, "Request should be deleted");

        // Verify all VUSD was burned
        assertEq(VUSD.balanceOf(alice), 0, "Alice should have 0 VUSD");
        assertEq(VUSD.balanceOf(address(gateway)), 0, "Gateway should have 0 VUSD");
    }

    function test_redeem_afterRequest_excessAmount_notWhitelisted_reverts() public {
        uint256 amountLocked = 100e18;
        uint256 VUSDExtra = 50e18;
        uint256 totalRedeem = amountLocked + VUSDExtra;

        // Setup: Create request and also keep some VUSD in wallet
        mintPeggedToken(alice, totalRedeem);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), amountLocked);
        gateway.requestRedeem(amountLocked);

        // Fast forward past the delay
        vm.warp(block.timestamp + 7 days + 1);

        // Update oracle to prevent stale price error
        mockOracle.updatePrice(0.999e8);

        // Try to redeem more than locked amount without being whitelisted
        uint256 expectedTokenOut = gateway.previewRedeem(token, totalRedeem);
        vm.expectRevert(abi.encodeWithSignature("CallerNotWhitelisted(address)", alice));
        gateway.redeem(token, totalRedeem, expectedTokenOut, alice);
        vm.stopPrank();
    }

    function test_withdraw_afterRequest_fullAmount() public {
        uint256 VUSDAmount = 100e18;

        // Setup: Create and wait for redeem request
        mintPeggedToken(alice, VUSDAmount);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);
        gateway.requestRedeem(VUSDAmount);

        // Fast forward past the delay
        vm.warp(block.timestamp + 7 days + 1);

        // Update oracle to prevent stale price error
        mockOracle.updatePrice(0.999e8);

        // Withdraw using exact token amount
        uint256 tokenAmount = gateway.previewRedeem(token, VUSDAmount);
        uint256 tokenBalanceBefore = IERC20(token).balanceOf(alice);

        gateway.withdraw(token, tokenAmount, VUSDAmount, alice);
        vm.stopPrank();

        // Verify tokens received
        assertEq(
            IERC20(token).balanceOf(alice) - tokenBalanceBefore, tokenAmount, "Should receive correct token amount"
        );

        // Verify request was deleted
        (uint256 locked,) = gateway.getRedeemRequest(alice);
        assertEq(locked, 0, "Request should be deleted");
    }

    function test_withdraw_afterRequest_partialAmount() public {
        uint256 VUSDAmount = 100e18;
        uint256 withdrawTokenAmount = gateway.previewRedeem(token, 40e18);

        // Setup: Create and wait for redeem request
        mintPeggedToken(alice, VUSDAmount);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);
        gateway.requestRedeem(VUSDAmount);

        // Fast forward past the delay
        vm.warp(block.timestamp + 7 days + 1);

        // Update oracle to prevent stale price error
        mockOracle.updatePrice(0.999e8);

        // Withdraw partial amount
        uint256 VUSDToBurn = gateway.previewWithdraw(token, withdrawTokenAmount);
        gateway.withdraw(token, withdrawTokenAmount, VUSDToBurn, alice);
        vm.stopPrank();

        // Verify partial request remains
        (uint256 locked,) = gateway.getRedeemRequest(alice);
        assertEq(locked, VUSDAmount - VUSDToBurn, "Should have remaining locked amount");
    }

    function test_redeem_instantWithWhitelist() public {
        uint256 VUSDAmount = 100e18;

        // Whitelist alice
        gateway.addToInstantRedeemWhitelist(alice);

        // Mint VUSD to alice
        mintPeggedToken(alice, VUSDAmount);

        vm.startPrank(alice);
        // Should be able to redeem instantly without requesting
        uint256 expectedTokenOut = gateway.previewRedeem(token, VUSDAmount);
        gateway.redeem(token, VUSDAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // Verify redeem was successful
        assertEq(VUSD.balanceOf(alice), 0, "Alice should have 0 VUSD");
    }

    function test_redeem_revertIfNotWhitelisted_delayEnabled() public {
        uint256 VUSDAmount = 100e18;

        // Mint VUSD to alice (not whitelisted)
        mintPeggedToken(alice, VUSDAmount);

        vm.prank(alice);
        // Should revert because alice is not whitelisted and has no claimable request
        vm.expectRevert(abi.encodeWithSignature("CallerNotWhitelisted(address)", alice));
        gateway.redeem(token, VUSDAmount, 0, alice);
    }

    function test_withdraw_revertIfNotWhitelisted_delayEnabled() public {
        uint256 tokenAmount = 100e6;
        uint256 VUSDAmount = gateway.previewWithdraw(token, tokenAmount);

        // Mint VUSD to alice (not whitelisted)
        mintPeggedToken(alice, VUSDAmount);

        vm.prank(alice);
        // Should revert because alice is not whitelisted and has no claimable request
        vm.expectRevert(abi.encodeWithSignature("CallerNotWhitelisted(address)", alice));
        gateway.withdraw(token, tokenAmount, VUSDAmount, alice);
    }

    function test_redeem_instantWhenDelayDisabled() public {
        uint256 VUSDAmount = 100e18;

        // Disable withdrawal delay
        gateway.setWithdrawalDelayEnabled(false);

        // Mint VUSD to alice
        mintPeggedToken(alice, VUSDAmount);

        vm.startPrank(alice);
        // Should be able to redeem instantly when delay is disabled
        uint256 expectedTokenOut = gateway.previewRedeem(token, VUSDAmount);
        gateway.redeem(token, VUSDAmount, expectedTokenOut, alice);
        vm.stopPrank();

        // Verify redeem was successful
        assertEq(VUSD.balanceOf(alice), 0, "Alice should have 0 VUSD");
    }

    function test_setWithdrawalDelayEnabled() public {
        // Initial state is enabled
        assertTrue(gateway.withdrawalDelayEnabled(), "Should be enabled initially");

        vm.expectEmit(false, false, false, true);
        emit Gateway.WithdrawalDelayEnabled(false);
        gateway.setWithdrawalDelayEnabled(false);

        assertFalse(gateway.withdrawalDelayEnabled(), "Should be disabled after setting false");

        vm.expectEmit(false, false, false, true);
        emit Gateway.WithdrawalDelayEnabled(true);
        gateway.setWithdrawalDelayEnabled(true);

        assertTrue(gateway.withdrawalDelayEnabled(), "Should be enabled after setting true");
    }

    function test_setWithdrawalDelayEnabled_idempotent() public {
        // Setting to same value should not change state
        assertTrue(gateway.withdrawalDelayEnabled(), "Should be enabled initially");
        gateway.setWithdrawalDelayEnabled(true);
        assertTrue(gateway.withdrawalDelayEnabled(), "Should still be enabled");
    }

    function test_setWithdrawalDelayEnabled_revertIfNotMaintainerRole() public {
        bytes32 _role = treasury.MAINTAINER_ROLE();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, _role));
        gateway.setWithdrawalDelayEnabled(false);
    }

    function test_updateWithdrawalDelay() public {
        uint256 newDelay = 14 days;

        vm.expectEmit(false, false, false, true);
        emit Gateway.WithdrawalDelayUpdated(7 days, newDelay);
        gateway.updateWithdrawalDelay(newDelay);

        assertEq(gateway.withdrawalDelay(), newDelay, "Delay should be updated");
    }

    function test_updateWithdrawalDelay_revertIfZero() public {
        vm.expectRevert(Gateway.InvalidWithdrawalDelay.selector);
        gateway.updateWithdrawalDelay(0);
    }

    function test_updateWithdrawalDelay_revertIfNotMaintainerRole() public {
        bytes32 _role = treasury.MAINTAINER_ROLE();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, _role));
        gateway.updateWithdrawalDelay(14 days);
    }

    function test_addToInstantRedeemWhitelist() public {
        assertFalse(gateway.isInstantRedeemWhitelisted(alice), "Alice should not be whitelisted");

        vm.expectEmit(true, false, false, false);
        emit Gateway.AddedToInstantRedeemWhitelist(alice);
        gateway.addToInstantRedeemWhitelist(alice);

        assertTrue(gateway.isInstantRedeemWhitelisted(alice), "Alice should be whitelisted");

        address[] memory whitelist = gateway.getInstantRedeemWhitelist();
        assertEq(whitelist.length, 1, "Whitelist should have 1 address");
        assertEq(whitelist[0], alice, "Alice should be in whitelist");
    }

    function test_addToInstantRedeemWhitelist_revertIfZeroAddress() public {
        vm.expectRevert(Gateway.AddressIsZero.selector);
        gateway.addToInstantRedeemWhitelist(address(0));
    }

    function test_addToInstantRedeemWhitelist_revertIfAlreadyWhitelisted() public {
        gateway.addToInstantRedeemWhitelist(alice);

        vm.expectRevert(abi.encodeWithSignature("AccountAlreadyWhitelisted(address)", alice));
        gateway.addToInstantRedeemWhitelist(alice);
    }

    function test_addToInstantRedeemWhitelist_revertIfNotMaintainerRole() public {
        bytes32 _role = treasury.MAINTAINER_ROLE();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, _role));
        gateway.addToInstantRedeemWhitelist(bob);
    }

    function test_removeFromInstantRedeemWhitelist() public {
        // First add alice
        gateway.addToInstantRedeemWhitelist(alice);
        assertTrue(gateway.isInstantRedeemWhitelisted(alice), "Alice should be whitelisted");

        // Remove alice
        vm.expectEmit(true, false, false, false);
        emit Gateway.RemovedFromInstantRedeemWhitelist(alice);
        gateway.removeFromInstantRedeemWhitelist(alice);

        assertFalse(gateway.isInstantRedeemWhitelisted(alice), "Alice should not be whitelisted");

        address[] memory whitelist = gateway.getInstantRedeemWhitelist();
        assertEq(whitelist.length, 0, "Whitelist should be empty");
    }

    function test_removeFromInstantRedeemWhitelist_revertIfNotInWhitelist() public {
        vm.expectRevert(abi.encodeWithSignature("AccountNotWhitelisted(address)", alice));
        gateway.removeFromInstantRedeemWhitelist(alice);
    }

    function test_removeFromInstantRedeemWhitelist_revertIfNotMaintainerRole() public {
        gateway.addToInstantRedeemWhitelist(alice);

        bytes32 _role = treasury.MAINTAINER_ROLE();
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", bob, _role));
        gateway.removeFromInstantRedeemWhitelist(alice);
    }

    function test_getRedeemRequest() public {
        uint256 VUSDAmount = 100e18;

        // Initially no request
        (uint256 locked0, uint256 claimable0) = gateway.getRedeemRequest(alice);
        assertEq(locked0, 0, "Should have no locked amount");
        assertEq(claimable0, 0, "Should have no claimable time");

        // Create request
        mintPeggedToken(alice, VUSDAmount);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), VUSDAmount);
        gateway.requestRedeem(VUSDAmount);
        vm.stopPrank();

        // Verify request
        (uint256 locked1, uint256 claimable1) = gateway.getRedeemRequest(alice);
        assertEq(locked1, VUSDAmount, "Should have locked amount");
        assertEq(claimable1, block.timestamp + 7 days, "Should have claimable time");
    }

    // --- sanctions list (on the Treasury) ---
    function _setMockSanctionsList() internal returns (MockSanctionsList sanctions) {
        sanctions = new MockSanctionsList();
        vm.prank(admin);
        treasury.updateSanctionsList(address(sanctions));
    }

    function test_deposit_revertIfCallerOrReceiverSanctioned() public {
        MockSanctionsList _sanctions = _setMockSanctionsList();
        uint256 _amount = 100e18;
        deal(token, alice, 2 * _amount);
        vm.prank(alice);
        IERC20(token).forceApprove(address(gateway), type(uint256).max);

        _sanctions.setSanctioned(bob, true);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, bob));
        gateway.deposit(token, _amount, 0, bob);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, bob));
        gateway.mint(token, 1e18, type(uint256).max, bob);
        vm.stopPrank();

        _sanctions.setSanctioned(bob, false);
        _sanctions.setSanctioned(alice, true);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.deposit(token, _amount, 0, bob);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.mint(token, 1e18, type(uint256).max, alice);
        vm.stopPrank();

        // Disabling the oracle lifts the gate
        vm.prank(admin);
        treasury.updateSanctionsList(address(0));
        vm.prank(alice);
        gateway.deposit(token, _amount, 0, alice);
        assertGt(VUSD.balanceOf(alice), 0);
    }

    function test_redeem_revertIfCallerOrReceiverSanctioned() public {
        uint256 _vusd = 100e18;
        mintPeggedToken(alice, _vusd);
        gateway.setWithdrawalDelayEnabled(false);
        MockSanctionsList _sanctions = _setMockSanctionsList();
        uint256 _tokenOut = gateway.previewRedeem(token, 1e18);

        _sanctions.setSanctioned(bob, true);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, bob));
        gateway.redeem(token, 1e18, 0, bob);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, bob));
        gateway.withdraw(token, _tokenOut, type(uint256).max, bob);
        vm.stopPrank();

        _sanctions.setSanctioned(alice, true);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.redeem(token, 1e18, 0, alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.withdraw(token, _tokenOut, type(uint256).max, alice);
        vm.stopPrank();

        _sanctions.setSanctioned(alice, false);
        vm.prank(alice);
        gateway.redeem(token, 1e18, 0, alice);
        assertEq(VUSD.balanceOf(alice), _vusd - 1e18);
    }

    function test_mintToAMO_revertIfCallerOrReceiverSanctioned() public {
        MockSanctionsList _sanctions = _setMockSanctionsList();
        vm.prank(admin);
        gateway.updateAmoMintLimit(100e18);

        _sanctions.setSanctioned(bob, true);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, bob));
        gateway.mintToAMO(10e18, bob);

        _sanctions.setSanctioned(address(this), true);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, address(this)));
        gateway.mintToAMO(10e18, alice);
    }

    function test_burnFromAMO_allowedIfCallerSanctioned() public {
        MockSanctionsList _sanctions = _setMockSanctionsList();
        vm.prank(admin);
        gateway.updateAmoMintLimit(100e18);
        gateway.mintToAMO(10e18, address(this));

        _sanctions.setSanctioned(address(this), true);
        gateway.burnFromAMO(10e18);
        assertEq(gateway.amoSupply(), 0);
        assertEq(VUSD.balanceOf(address(this)), 0);
    }

    function test_requestRedeem_revertIfSanctioned() public {
        uint256 _vusd = 100e18;
        mintPeggedToken(alice, _vusd);
        MockSanctionsList _sanctions = _setMockSanctionsList();
        _sanctions.setSanctioned(alice, true);

        vm.startPrank(alice);
        VUSD.approve(address(gateway), _vusd);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.requestRedeem(_vusd);
        vm.stopPrank();
    }

    function test_lockedRedeem_frozenIfSanctionedAfterRequest() public {
        uint256 _vusd = 100e18;
        mintPeggedToken(alice, _vusd);
        vm.startPrank(alice);
        VUSD.approve(address(gateway), _vusd);
        gateway.requestRedeem(_vusd);
        vm.stopPrank();

        MockSanctionsList _sanctions = _setMockSanctionsList();
        _sanctions.setSanctioned(alice, true);
        vm.warp(block.timestamp + 7 days + 1);
        mockOracle.updatePrice(0.999e8);

        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.redeem(token, _vusd, 0, bob);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        gateway.cancelRedeemRequest();
        vm.stopPrank();

        assertEq(VUSD.balanceOf(address(gateway)), _vusd, "Locked VUSD should stay in Gateway");
    }

    function test_sanctions_brokenOracleDoesNotBlockFlows() public {
        address _broken = makeAddr("brokenOracle");
        vm.etch(_broken, hex"fe"); // INVALID
        address _list = address(new SanctionsList(address(VUSD), _broken));
        vm.prank(admin);
        treasury.updateSanctionsList(_list);

        deal(token, alice, 2e18);
        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), 2e18);
        gateway.deposit(token, 1e18, 0, alice);
        assertGt(VUSD.balanceOf(alice), 0);
        vm.stopPrank();

        VUSD.addToBlacklist(bob);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, bob));
        gateway.deposit(token, 1e18, 0, bob);
    }
}
