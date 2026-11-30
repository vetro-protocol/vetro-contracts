// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IConcreteLPVault} from "src/interfaces/IConcreteLPVault.sol";
import {YieldManager} from "src/YieldManager.sol";
import {ConcreteLPVaultBase} from "test/ConcreteLPVault.t.sol";

/// @dev The YieldManager squares the Concrete LP vault up from its buffer: harvest, square, then drip at the lowest
/// source's rate
contract YieldManagerLPVaultTest is ConcreteLPVaultBase {
    uint256 constant CORE_TVL = 1_000_000e18;
    uint256 constant LP_TVL = 10_000_000e6;
    uint256 constant BUFFER_BPS = 10; // ~a week of a 4% gap: 4% / 52 = 7.7 bps

    address[] sources;
    uint256[] amounts;

    function setUp() public override {
        super.setUp();
        vm.startPrank(admin);
        gateway.increaseSpokeMintLimit(address(spoke), 20_000_000e18);
        manager.grantRole(VAULT_ROLE, address(yieldManager), 0);
        yieldManager.setLpVault(IConcreteLPVault(address(vault)), BUFFER_BPS);
        vm.stopPrank();
        vm.prank(vetroSafe);
        vault.setSurplusReceiver(address(yieldManager));

        _coreDeposit(alice, CORE_TVL / 1e12);
        vm.startPrank(alice);
        vusd.approve(address(svusd), type(uint256).max);
        svusd.deposit(CORE_TVL, alice);
        vm.stopPrank();
        _depositCt(lp1, LP_TVL / 2);
        _depositCt(lp2, LP_TVL / 2);

        // The one-time float that funds the first week: the vault's sVUSD earns nothing until the first drip runs
        _coreDeposit(address(yieldManager), 50_000e6);

        sources.push(address(0));
        sources.push(address(spoke));
        amounts.push(type(uint256).max);
        amounts.push(type(uint256).max);
    }

    /// @dev Drip that runs sVUSD at `aprBps_` for one period, net of what is still dripping (the keeper's sizing)
    function _dripAt(uint256 aprBps_) internal view returns (uint256) {
        uint256 _target = Math.mulDiv(svusd.totalAssets(), aprBps_ * 7 days, 10_000 * 365 days);
        uint256 _undistributed = yieldManager.undistributed();
        return _target > _undistributed ? _target - _undistributed : 1;
    }

    /// @dev One week at the given rates, then the keeper's batch
    function _week(uint256 coreAprBps_, uint256 ctAprBps_, uint256 dripAprBps_)
        internal
        returns (uint256 _aliceGot, uint256 _toppedUp, uint256 _clawedBack)
    {
        uint256 _aliceBefore = svusd.previewRedeem(svusd.balanceOf(alice));
        ct.setRate(ct.rateWad() + ct.rateWad() * ctAprBps_ / 10_000 / 52);
        uint256 _coreWeekly = CORE_TVL * coreAprBps_ / 10_000 / 52;
        deal(address(usdt), address(treasury), usdt.balanceOf(address(treasury)) + _coreWeekly / 1e12);
        _skip(7 days);
        _aliceGot = svusd.previewRedeem(svusd.balanceOf(alice)) - _aliceBefore;

        uint256 _amount = _dripAt(dripAprBps_);
        vm.prank(keeper);
        (, _toppedUp, _clawedBack,) = yieldManager.harvestSquareAndDistribute(sources, amounts, _amount);
    }

    function _target() internal view returns (uint256) {
        return vault.requiredSVusd() * BUFFER_BPS / 10_000;
    }

    /*/////////////////////////////////////////////////////////////
            CASE A: CORE 5%, CT 9% -> THE CT EXTRA GOES TO THE VAULT
    /////////////////////////////////////////////////////////////*/

    function test_caseA_coreFiveCtNine_extraToVault() public {
        for (uint256 w; w < 8; ++w) {
            (uint256 _aliceGot, uint256 _toppedUp,) = _week(500, 900, 500);
            if (w > 0) {
                // ~(9% - 5%) x 10M / 52 = 7,692 VUSD a week
                assertApproxEqRel(_toppedUp, 7_692e18, 0.05e18, "the ct extra staked to the vault");
                assertApproxEqRel(_aliceGot, CORE_TVL * 500 / 10_000 / 52, 0.02e18, "core stakers earn 5%");
            }
            assertEq(vault.deficitSVusd(), 0, "never short");
            assertApproxEqRel(vault.surplusSVusd(), _target(), 0.001e18, "a week's buffer kept ahead");
            assertEq(vault.maxRedeem(lp1), LP_TVL / 2, "exits open at 1 ct per share");
        }

        uint256 _rate = ct.rateWad();
        assertEq(_redeemAllToCt(lp1), LP_TVL / 2);
        assertEq(_redeemAllToCt(lp2), LP_TVL / 2);
        // 1 ct per share, each ct worth (1 + 9%/52)^8
        assertApproxEqRel(_rate, 1.01394e18, 0.0002e18, "LPs earn ctDefiUSDT's 9%");
    }

    /// @dev Self-funding: the spoke's 9% pays the 5% drip on the vault's sVUSD plus the 4% top-up
    function test_caseA_bufferSelfFunding() public {
        _week(500, 900, 500); // week one also funds the vault's buffer target
        uint256 _bufferAfterFirst = yieldManager.buffer();
        for (uint256 w; w < 6; ++w) {
            _week(500, 900, 500);
        }
        assertApproxEqAbs(yieldManager.buffer(), _bufferAfterFirst, 3_000e18, "no drift: inflows cover drip + top-up");
    }

    /*/////////////////////////////////////////////////////////////
        CASE B: CORE 9%, CT 5% -> DRIP AT 5%, THE CORE EXTRA STAYS
    /////////////////////////////////////////////////////////////*/

    function test_caseB_coreNineCtFive_coreExtraStaysInBuffer() public {
        _week(900, 500, 500);
        uint256 _bufferBefore = yieldManager.buffer();
        for (uint256 w; w < 6; ++w) {
            (uint256 _aliceGot, uint256 _toppedUp, uint256 _clawedBack) = _week(900, 500, 500);
            assertLt(_toppedUp + _clawedBack, 100e18, "the 5% drip pays the vault ctDefiUSDT's 5%: nothing to move");
            assertApproxEqRel(_aliceGot, CORE_TVL * 500 / 10_000 / 52, 0.02e18, "sVUSD at the lowest rate");
            assertEq(vault.deficitSVusd(), 0);
        }
        // (9% - 5%) x 1M / 52 = 769 a week, kept for Vetro
        assertApproxEqRel(yieldManager.buffer() - _bufferBefore, 6 * 769e18, 0.1e18, "core extra builds up");
        assertEq(_redeemAllToCt(lp1), LP_TVL / 2);
    }

    /// @dev Dripping above the vault's rate leaves a surplus in the vault: it is clawed back into the buffer
    function test_caseB_dripAboveCtRate_surplusClawedBack() public {
        _week(900, 500, 500);
        uint256 _clawedTotal;
        for (uint256 w; w < 4; ++w) {
            (,, uint256 _clawedBack) = _week(900, 500, 900);
            _clawedTotal += _clawedBack;
            assertApproxEqRel(vault.surplusSVusd(), _target(), 0.001e18, "back to the buffer target");
        }
        // ~(9% - 5%) x 10M / 52 = 7,692 a week; the first week drips at 9% over a week that started at 5%
        assertGt(_clawedTotal, 3 * 7_000e18);
    }

    /*/////////////////////////////////////////////////////////////
                            SQUARE
    /////////////////////////////////////////////////////////////*/

    function test_square_clawsBackDonatedSurplus() public {
        _week(500, 500, 500);
        _stakeToVault(50_000e18);
        uint256 _bufferBefore = yieldManager.buffer();
        (uint256 _topUp, uint256 _clawBack) = yieldManager.previewSquareLpVault();
        assertEq(_topUp, 0);
        assertApproxEqRel(_clawBack, 50_000e18, 0.001e18);

        vm.prank(keeper);
        (uint256 _toppedUp, uint256 _clawedBack) = yieldManager.squareLpVault();
        assertEq(_toppedUp, 0);
        assertApproxEqRel(_clawedBack, 50_000e18, 0.001e18);
        assertEq(yieldManager.buffer(), _bufferBefore + _clawedBack);
        assertApproxEqRel(vault.surplusSVusd(), _target(), 0.001e18);
    }

    /// @dev A top-up is limited by the buffer; an empty buffer moves nothing
    function test_square_topUpLimitedByBuffer() public {
        vm.prank(admin);
        yieldManager.sweep(address(vusd), admin);
        ct.setRate(1.01e18);
        _harvestSpoke();
        assertGt(vault.deficitSVusd(), 0);
        assertEq(yieldManager.buffer(), 0);
        vm.prank(keeper);
        (uint256 _toppedUp,) = yieldManager.squareLpVault();
        assertEq(_toppedUp, 0);

        _coreDeposit(address(yieldManager), 50_000e6); // short of the ~110k gap + target
        vm.prank(keeper);
        (_toppedUp,) = yieldManager.squareLpVault();
        assertEq(_toppedUp, 50_000e18, "all the buffer had");
        assertGt(vault.deficitSVusd(), 0, "still short");

        _coreDeposit(address(yieldManager), 100_000e6);
        vm.prank(keeper);
        (_toppedUp,) = yieldManager.squareLpVault();
        assertGt(_toppedUp, 0);
        assertEq(vault.deficitSVusd(), 0);
    }

    function test_square_clawBackNeedsThisAsVetroTreasury() public {
        _stakeToVault(50_000e18);
        vm.prank(vetroSafe);
        vault.setSurplusReceiver(vetroSafe);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YieldManager.LpVaultTreasuryMismatch.selector, vetroSafe));
        yieldManager.squareLpVault();
    }

    /// @dev After a loss the vault refuses the claw-back, so the batch reverts: the keeper falls back to
    /// harvestAndDistribute
    function test_square_lossRevertsClawBack() public {
        _stakeToVault(50_000e18);
        ct.setRate(0.99e18);
        vm.prank(keeper);
        vm.expectRevert();
        yieldManager.squareLpVault();
    }

    function test_square_unsetIsNoOpInBatchAndRevertsAlone() public {
        vm.prank(admin);
        yieldManager.setLpVault(IConcreteLPVault(address(0)), 0);
        (uint256 _topUp, uint256 _clawBack) = yieldManager.previewSquareLpVault();
        assertEq(_topUp + _clawBack, 0);
        vm.prank(keeper);
        vm.expectRevert(YieldManager.LpVaultNotSet.selector);
        yieldManager.squareLpVault();
    }

    /*/////////////////////////////////////////////////////////////
                            ADMIN
    /////////////////////////////////////////////////////////////*/

    function test_setLpVault_restrictedAndChecked() public {
        vm.prank(stranger);
        vm.expectRevert();
        yieldManager.setLpVault(IConcreteLPVault(address(vault)), 10);

        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(YieldManager.LpVaultBufferTooHigh.selector, 1_001, 1_000));
        yieldManager.setLpVault(IConcreteLPVault(address(vault)), 1_001);

        vm.mockCall(address(vault), abi.encodeCall(vault.stakingVault, ()), abi.encode(stranger));
        vm.expectRevert(YieldManager.LpVaultStakingVaultMismatch.selector);
        yieldManager.setLpVault(IConcreteLPVault(address(vault)), 10);
        vm.stopPrank();
    }

    function test_squareLpVault_keeperOnly() public {
        vm.prank(stranger);
        vm.expectRevert();
        yieldManager.squareLpVault();
    }
}
