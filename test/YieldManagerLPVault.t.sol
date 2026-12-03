// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IConcreteLPVault} from "src/interfaces/IConcreteLPVault.sol";
import {YieldManager} from "src/YieldManager.sol";
import {ConcreteLPVaultBase} from "test/ConcreteLPVault.t.sol";

/// @dev The YieldManager rebalances the Concrete LP vault from its buffer: harvest, rebalance, then drip at the lowest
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
        returns (uint256 _aliceGot, int256 _lpVaultDelta)
    {
        uint256 _aliceBefore = svusd.previewRedeem(svusd.balanceOf(alice));
        ct.setRate(ct.rateWad() + ct.rateWad() * ctAprBps_ / 10_000 / 52);
        uint256 _coreWeekly = CORE_TVL * coreAprBps_ / 10_000 / 52;
        deal(address(usdt), address(treasury), usdt.balanceOf(address(treasury)) + _coreWeekly / 1e12);
        _skip(7 days);
        _aliceGot = svusd.previewRedeem(svusd.balanceOf(alice)) - _aliceBefore;

        uint256 _amount = _dripAt(dripAprBps_);
        vm.prank(keeper);
        (, _lpVaultDelta,) = yieldManager.harvestRebalanceAndDistribute(sources, amounts, _amount);
    }

    /// @dev The one LpVaultRebalanced event in the recorded logs
    function _rebalancedLog() internal returns (int256 _sVusdDelta, int256 _peggedTokenDelta) {
        Vm.Log[] memory _logs = vm.getRecordedLogs();
        uint256 _found;
        for (uint256 i; i < _logs.length; ++i) {
            if (_logs[i].emitter != address(yieldManager)) continue;
            if (_logs[i].topics[0] != YieldManager.LpVaultRebalanced.selector) continue;
            (_sVusdDelta, _peggedTokenDelta) = abi.decode(_logs[i].data, (int256, int256));
            ++_found;
        }
        assertEq(_found, 1, "one LpVaultRebalanced");
    }

    function _bufferTarget() internal view returns (uint256) {
        return vault.requiredSVusd() * BUFFER_BPS / 10_000;
    }

    /*/////////////////////////////////////////////////////////////
            CASE A: CORE 5%, CT 9% -> THE CT EXTRA GOES TO THE VAULT
    /////////////////////////////////////////////////////////////*/

    function test_caseA_coreFiveCtNine_extraToVault() public {
        for (uint256 w; w < 8; ++w) {
            (uint256 _aliceGot, int256 _lpVaultDelta) = _week(500, 900, 500);
            if (w > 0) {
                // ~(9% - 5%) x 10M / 52 = 7,692 VUSD a week
                assertLt(_lpVaultDelta, 0, "a top-up");
                assertApproxEqRel(uint256(-_lpVaultDelta), 7_692e18, 0.05e18, "the ct extra staked to the vault");
                assertApproxEqRel(_aliceGot, CORE_TVL * 500 / 10_000 / 52, 0.02e18, "core stakers earn 5%");
            }
            assertEq(vault.deficitSVusd(), 0, "never short");
            assertApproxEqRel(vault.surplusSVusd(), _bufferTarget(), 0.001e18, "a week's buffer kept ahead");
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
            (uint256 _aliceGot, int256 _lpVaultDelta) = _week(900, 500, 500);
            // The 5% drip pays the vault ctDefiUSDT's 5%: nothing to move
            assertLt(_lpVaultDelta, 100e18);
            assertGt(_lpVaultDelta, -100e18);
            assertApproxEqRel(_aliceGot, CORE_TVL * 500 / 10_000 / 52, 0.02e18, "sVUSD at the lowest rate");
            assertEq(vault.deficitSVusd(), 0);
        }
        // (9% - 5%) x 1M / 52 = 769 a week, kept for Vetro
        assertApproxEqRel(yieldManager.buffer() - _bufferBefore, 6 * 769e18, 0.1e18, "core extra builds up");
        assertEq(_redeemAllToCt(lp1), LP_TVL / 2);
    }

    /// @dev Dripping above the vault's rate leaves a surplus in the vault: it is released into the buffer
    function test_caseB_dripAboveCtRate_surplusReleased() public {
        _week(900, 500, 500);
        uint256 _releasedTotal;
        for (uint256 w; w < 4; ++w) {
            (, int256 _lpVaultDelta) = _week(900, 500, 900);
            // Week 0 still tops up: the first 9% drip has not reached the vault yet
            if (w > 0) assertGt(_lpVaultDelta, 0, "a release");
            if (_lpVaultDelta > 0) _releasedTotal += uint256(_lpVaultDelta);
            assertApproxEqRel(vault.surplusSVusd(), _bufferTarget(), 0.001e18, "back to the buffer target");
        }
        // ~(9% - 5%) x 10M / 52 = 7,692 a week; the first week drips at 9% over a week that started at 5%
        assertGt(_releasedTotal, 3 * 7_000e18);
    }

    /*/////////////////////////////////////////////////////////////
                            REBALANCE
    /////////////////////////////////////////////////////////////*/

    function test_rebalance_releasesDonatedSurplus() public {
        _week(500, 500, 500);
        _stakeToVault(50_000e18);
        uint256 _bufferBefore = yieldManager.buffer();
        int256 _preview = yieldManager.previewRebalanceLpVault();
        assertGt(_preview, 0);
        assertApproxEqRel(uint256(_preview), 50_000e18, 0.001e18);

        vm.prank(keeper);
        vm.recordLogs();
        int256 _delta = yieldManager.rebalanceLpVault();
        assertGt(_delta, 0);
        uint256 _released = uint256(_delta);
        (int256 _sVusdLogged, int256 _vusdLogged) = _rebalancedLog();
        assertEq(_vusdLogged, _delta, "event VUSD matches the return");
        assertApproxEqRel(uint256(_sVusdLogged), 50_000e18, 0.001e18, "sVUSD released");
        assertApproxEqRel(_released, 50_000e18, 0.001e18);
        assertEq(yieldManager.buffer(), _bufferBefore + _released);
        assertApproxEqRel(vault.surplusSVusd(), _bufferTarget(), 0.001e18);
    }

    /// @dev A top-up is limited by the buffer; an empty buffer moves nothing
    function test_rebalance_topUpLimitedByBuffer() public {
        vm.prank(admin);
        yieldManager.sweep(address(vusd), admin);
        ct.setRate(1.01e18);
        _harvestSpoke();
        assertGt(vault.deficitSVusd(), 0);
        assertEq(yieldManager.buffer(), 0);
        vm.prank(keeper);
        int256 _delta = yieldManager.rebalanceLpVault();
        assertEq(_delta, 0);

        _coreDeposit(address(yieldManager), 50_000e6); // short of the ~110k gap + target
        vm.prank(keeper);
        vm.recordLogs();
        _delta = yieldManager.rebalanceLpVault();
        assertEq(_delta, -50_000e18, "all the buffer had");
        (int256 _sVusdLogged, int256 _vusdLogged) = _rebalancedLog();
        assertEq(_vusdLogged, _delta, "event VUSD matches the return");
        assertLt(_sVusdLogged, 0, "sVUSD minted to the vault");
        assertGt(vault.deficitSVusd(), 0, "still short");

        _coreDeposit(address(yieldManager), 100_000e6);
        vm.prank(keeper);
        _delta = yieldManager.rebalanceLpVault();
        assertLt(_delta, 0);
        assertEq(vault.deficitSVusd(), 0);
    }

    /// @dev After a loss only Vetro's buffer above the target is released; what covers the spoke's deficit stays, and
    /// the weekly batch still runs
    function test_rebalance_lossReleasesOnlyBuffer() public {
        _stakeToVault(50_000e18);
        ct.setRate(0.99e18);
        uint256 _spokeDeficit = gateway.spokeSupply(address(spoke)) - spoke.reserve();
        assertEq(_spokeDeficit, 100_000e18);
        assertGt(yieldManager.previewRebalanceLpVault(), 0);

        vm.prank(keeper);
        (, int256 _lpVaultDelta,) = yieldManager.harvestRebalanceAndDistribute(sources, amounts, 1e18);
        assertGt(_lpVaultDelta, 0);
        uint256 _kept = vault.requiredSVusd() + svusd.previewWithdraw(_spokeDeficit);
        assertApproxEqAbs(svusd.balanceOf(address(vault)), _kept + _bufferTarget(), 1e12, "required, deficit, target");
    }

    /// @dev A loss while the vault was short leaves its stake above what the shares now require but below that plus the
    /// spoke's deficit: nothing moves, call after call, and the recovery is topped up in one go
    function test_rebalance_lossWhileShortStakesNothingForSpokeDeficit() public {
        vm.prank(admin);
        yieldManager.sweep(address(vusd), admin);
        ct.setRate(1.005e18);
        _harvestSpoke();
        assertGt(vault.deficitSVusd(), 0, "short, the buffer empty");
        ct.setRate(0.995e18);
        _coreDeposit(address(yieldManager), 200_000e6);

        uint256 _stake = svusd.balanceOf(address(vault));
        uint256 _spokeDeficit = gateway.spokeSupply(address(spoke)) - spoke.reserve();
        assertGt(_stake, vault.requiredSVusd() + _bufferTarget(), "covered with the target");
        assertLt(_stake, vault.requiredSVusd() + svusd.previewWithdraw(_spokeDeficit), "below the deficit's cover");
        assertEq(yieldManager.previewRebalanceLpVault(), 0);
        for (uint256 i; i < 2; i++) {
            vm.prank(keeper);
            assertEq(yieldManager.rebalanceLpVault(), 0, "no top-up for the spoke's deficit");
        }
        assertEq(svusd.balanceOf(address(vault)), _stake);
        assertEq(vault.maxRedeem(lp1), LP_TVL / 2, "exits open");

        ct.setRate(1.005e18);
        assertLt(yieldManager.previewRebalanceLpVault(), 0, "the recovery needs a top-up");
        vm.prank(keeper);
        yieldManager.rebalanceLpVault();
        assertEq(yieldManager.previewRebalanceLpVault(), 0, "one call");
        assertEq(vault.maxRedeem(lp1), LP_TVL / 2);
    }

    /// @dev While the spoke is shut down the vault's exits and release are closed: nothing moves either way, and the
    /// weekly batch still runs
    function test_rebalance_spokeShutdownMovesNothing() public {
        ct.setRate(1.01e18);
        _harvestSpoke();
        assertLt(yieldManager.previewRebalanceLpVault(), 0, "a top-up is due");
        vm.prank(concrete);
        spoke.setShutdown(true);
        assertEq(yieldManager.previewRebalanceLpVault(), 0);
        uint256 _bufferBefore = yieldManager.buffer();
        vm.prank(keeper);
        assertEq(yieldManager.rebalanceLpVault(), 0);
        assertEq(yieldManager.buffer(), _bufferBefore, "nothing staked");

        // A surplus is not released either, so the batch does not revert on it
        _stakeToVault(100_000e18);
        assertEq(yieldManager.previewRebalanceLpVault(), 0);
        vm.prank(keeper);
        (, int256 _lpVaultDelta,) = yieldManager.harvestRebalanceAndDistribute(sources, amounts, 1e18);
        assertEq(_lpVaultDelta, 0);
    }

    /// @dev Once every LP has left, the vault's stake is released even while the spoke is shut down
    function test_rebalance_emptyVaultReleasedWhileShutDown() public {
        _stakeToVault(50_000e18);
        _redeemAllToCt(lp1);
        _redeemAllToCt(lp2);
        uint256 _stake = svusd.balanceOf(address(vault));
        assertEq(_stake, 50_000e18, "Vetro's buffer");

        vm.prank(concrete);
        spoke.setShutdown(true);
        assertEq(yieldManager.previewRebalanceLpVault(), int256(_stake));
        uint256 _bufferBefore = yieldManager.buffer();
        uint256 _vusd = svusd.previewRedeem(_stake);
        vm.prank(keeper);
        assertEq(yieldManager.rebalanceLpVault(), int256(_vusd));
        assertEq(svusd.balanceOf(address(vault)), 0);
        assertEq(yieldManager.buffer(), _bufferBefore + _vusd);
    }

    /// @dev After a Concrete loss the empty vault keeps the sVUSD covering the spoke's deficit (it backs nothing) and
    /// releases only the rest, shut down or not
    function test_rebalance_emptyVaultAfterLossKeepsSpokeDeficit() public {
        _stakeToVault(50_000e18);
        ct.setRate(0.99e18);
        _redeemAllToCt(lp1);
        _redeemAllToCt(lp2);
        uint256 _spokeDeficit = gateway.spokeSupply(address(spoke)) - spoke.reserve();
        assertEq(_spokeDeficit, 100_000e18, "1% of 10M minted, no ct left");
        uint256 _kept = svusd.previewWithdraw(_spokeDeficit);
        uint256 _stake = svusd.balanceOf(address(vault));
        assertEq(_stake, 150_000e18, "the deficit plus Vetro's buffer");
        int256 _preview = yieldManager.previewRebalanceLpVault();
        assertEq(_preview, int256(_stake - _kept));

        vm.prank(concrete);
        spoke.setShutdown(true);
        assertEq(yieldManager.previewRebalanceLpVault(), _preview);
        uint256 _vusd = svusd.previewRedeem(_stake - _kept);
        vm.prank(keeper);
        assertEq(yieldManager.rebalanceLpVault(), int256(_vusd));
        assertEq(svusd.balanceOf(address(vault)), _kept, "the deficit stays");
    }

    /// @dev Without a price the deficit is unknown, so an empty vault releases nothing until it reads again
    function test_rebalance_emptyVaultRevertsWhilePriceUnreadable() public {
        _stakeToVault(50_000e18);
        _redeemAllToCt(lp1);
        _redeemAllToCt(lp2);
        vm.mockCallRevert(address(ct), abi.encodeWithSelector(ct.previewRedeem.selector), "paused");
        vm.expectRevert("paused");
        yieldManager.previewRebalanceLpVault();
        vm.prank(keeper);
        vm.expectRevert("paused");
        yieldManager.rebalanceLpVault();

        vm.clearMockedCalls();
        vm.prank(keeper);
        assertGt(yieldManager.rebalanceLpVault(), 0);
    }

    function test_rebalance_unsetIsNoOpInBatchAndRevertsAlone() public {
        vm.prank(admin);
        yieldManager.setLpVault(IConcreteLPVault(address(0)), 0);
        assertEq(yieldManager.previewRebalanceLpVault(), 0);
        vm.prank(keeper);
        vm.expectRevert(YieldManager.LpVaultNotSet.selector);
        yieldManager.rebalanceLpVault();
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

    function test_rebalanceLpVault_keeperOnly() public {
        vm.prank(stranger);
        vm.expectRevert();
        yieldManager.rebalanceLpVault();
    }
}
