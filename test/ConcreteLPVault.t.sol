// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {ConcreteLPVault} from "src/ConcreteLPVault.sol";
import {Treasury} from "src/Treasury.sol";
import {YieldDistributor} from "src/YieldDistributor.sol";
import {ConcreteSpokeBase} from "test/ConcreteSpoke.t.sol";

abstract contract ConcreteLPVaultBase is ConcreteSpokeBase {
    ConcreteLPVault vault;
    address vetroSafe = makeAddr("vetroSafe");
    uint64 constant VAULT_ROLE = 5;

    function setUp() public virtual override {
        super.setUp();
        bytes memory _init =
            abi.encodeCall(ConcreteLPVault.initialize, (address(manager), address(spoke), "Concrete sVUSD", "CsVUSD"));
        vault = ConcreteLPVault(address(new ERC1967Proxy(address(new ConcreteLPVault()), _init)));
        _whitelist(spoke, address(vault));

        bytes4[] memory _selectors = new bytes4[](2);
        _selectors[0] = ConcreteLPVault.setWhitelisted.selector;
        _selectors[1] = ConcreteLPVault.releaseSurplus.selector;
        vm.startPrank(admin);
        manager.setTargetFunctionRole(address(vault), _selectors, VAULT_ROLE);
        manager.grantRole(VAULT_ROLE, vetroSafe, 0);
        bytes4[] memory _concreteSelectors = new bytes4[](1);
        _concreteSelectors[0] = ConcreteLPVault.forceRedeem.selector;
        manager.setTargetFunctionRole(address(vault), _concreteSelectors, CONCRETE_ROLE);
        vm.stopPrank();

        // The vault unstakes the extra itself
        svusd.updateInstantWithdrawWhitelist(address(vault), true);

        vm.startPrank(vetroSafe);
        vault.setWhitelisted(lp1, true);
        vault.setWhitelisted(lp2, true);
        vm.stopPrank();
    }

    /*/////////////////////////////////////////////////////////////
                            HELPERS
    /////////////////////////////////////////////////////////////*/

    function _depositCt(address lp_, uint256 ct_) internal returns (uint256 _shares) {
        ct.mint(lp_, ct_);
        vm.startPrank(lp_);
        ct.approve(address(vault), ct_);
        _shares = vault.deposit(ct_, lp_);
        vm.stopPrank();
    }

    function _redeemAllToCt(address lp_) internal returns (uint256) {
        uint256 _shares = vault.balanceOf(lp_);
        vm.prank(lp_);
        return vault.redeem(_shares, lp_, lp_);
    }

    /// @dev UMM harvests the spoke's surplus (keeps spoke supply level with its reserve so exits aren't capped)
    function _harvestSpoke() internal returns (uint256) {
        return _harvest(address(spoke));
    }

    /// @dev Vetro stakes the vault's shortfall to it (VUSD sourced from a core deposit here)
    function _topUp() internal returns (uint256 _vusd) {
        uint256 _short = vault.deficitSVusd();
        if (_short == 0) return 0;
        _vusd = svusd.previewMint(_short);
        _coreDeposit(address(this), _vusd / 1e12 + 1);
        vusd.approve(address(svusd), _vusd);
        svusd.deposit(_vusd, address(vault));
    }

    /// @dev Vetro stakes `vusd_` VUSD to the vault (a top-up or a buffer)
    function _stakeToVault(uint256 vusd_) internal {
        _coreDeposit(address(this), vusd_ / 1e12);
        vusd.approve(address(svusd), vusd_);
        svusd.deposit(vusd_, address(vault));
    }

    /// @dev sVUSD yield: VUSD minted through the core and dripped over the full duration
    function _drip(uint256 amount_) internal {
        amount_ = amount_ / 1e12 * 1e12; // whole USDT units
        _coreDeposit(address(this), amount_ / 1e12);
        YieldDistributor _distributor = YieldDistributor(svusd.yieldDistributor());
        vm.startPrank(admin);
        _distributor.grantRole(_distributor.DISTRIBUTOR_ROLE(), address(this));
        vm.stopPrank();
        vusd.approve(address(_distributor), amount_);
        _distributor.distribute(amount_);
        _skip(_distributor.DEFAULT_YIELD_DURATION());
    }
}

contract ConcreteLPVaultTest is ConcreteLPVaultBase {
    /*/////////////////////////////////////////////////////////////
                            ENTRY
    /////////////////////////////////////////////////////////////*/

    function test_depositCt_oneSharePerCt() public {
        assertEq(vault.decimals(), 6, "shares carry ct decimals");
        assertEq(_depositCt(lp1, 1_000e6), 1_000e6);
        assertEq(svusd.balanceOf(address(vault)), 1_000e18, "vault holds sVUSD");
        assertEq(vault.asset(), address(ct));
        assertEq(vault.totalAssets(), 1_000e6);
        assertEq(ct.balanceOf(address(spoke)), 1_000e6);
        assertEq(vault.deficitSVusd(), 0);
        assertEq(vault.surplusSVusd(), 0);
    }

    function test_depositCt_atSharePrice() public {
        ct.setRate(1.05e18);
        assertEq(_depositCt(lp1, 100e6), 100e6, "1 share per ct, at any share price");
        assertEq(svusd.balanceOf(address(vault)), 105e18);
    }

    function test_previewDepositMatchesDeposit() public {
        ct.setRate(1.25e18);
        uint256 _preview = vault.previewDeposit(100e6);
        assertEq(_depositCt(lp1, 100e6), _preview);
        assertEq(_preview, 100e6);
        assertEq(svusd.balanceOf(address(vault)), 125e18);
    }

    function test_donation_doesNotMoveSharePrice() public {
        _coreDeposit(address(this), 1_000e6);
        vusd.approve(address(svusd), 1_000e18);
        svusd.deposit(1_000e18, address(vault));
        assertEq(_depositCt(lp1, 100e6), 100e6);
        assertApproxEqAbs(vault.surplusSVusd(), 1_000e18, 1e12, "donation is only extra");
        assertEq(_redeemAllToCt(lp1), 100e6);
    }

    function _emergencyWithdrawAll(address lp_) internal returns (uint256) {
        uint256 _shares = vault.balanceOf(lp_);
        vm.prank(lp_);
        return vault.emergencyWithdraw(_shares, lp_, lp_);
    }
    /*/////////////////////////////////////////////////////////////
                    CASE A: CT EARNS MORE -> TOP UP
    /////////////////////////////////////////////////////////////*/

    function test_caseA_topUpThenExitOneToOne() public {
        _depositCt(lp1, 1_000e6);
        ct.setRate(1.1e18);
        assertApproxEqAbs(vault.deficitSVusd(), 100e18, 1e12, "owed 1100 VUSD of sVUSD, holds 1000");
        assertEq(_harvestSpoke(), 100e18);

        _topUp();
        assertEq(vault.deficitSVusd(), 0);
        assertEq(vault.previewRedeem(1_000e6), 1_000e6);
        assertEq(_redeemAllToCt(lp1), 1_000e6, "exactly the ct deposited");
    }

    /// @dev While short no one exits at 1 ct per share; the emergency exit stays open, pro rata
    function test_caseA_exitRevertsWhileShort() public {
        _depositCt(lp1, 500e6);
        _depositCt(lp2, 500e6);
        ct.setRate(1.1e18);
        _harvestSpoke();

        assertEq(vault.maxRedeem(lp1), 0);
        assertEq(vault.maxWithdraw(lp1), 0);
        vm.startPrank(lp1);
        vm.expectRevert();
        vault.redeem(500e6, lp1, lp1);
        vm.expectRevert();
        vault.withdraw(1e6, lp1, lp1);
        vm.stopPrank();

        assertEq(_emergencyWithdrawAll(lp1), 454_545454, "pro rata: half of 1000 sVUSD, 500 VUSD at 1.1 a ct");
        _topUp();
        assertEq(_redeemAllToCt(lp2), 500e6, "whole once topped up");
    }

    /// @dev A newcomer doesn't join a pending gap
    function test_caseA_depositRefusedWhileShort() public {
        _depositCt(lp1, 1_000e6);
        ct.setRate(1.1e18);
        _harvestSpoke();
        assertEq(vault.maxDeposit(lp2), 0);
        ct.mint(lp2, 1_000e6);
        vm.startPrank(lp2);
        ct.approve(address(vault), 1_000e6);
        vm.expectRevert();
        vault.deposit(1_000e6, lp2);
        vm.stopPrank();

        _topUp();
        assertGt(vault.maxDeposit(lp2), 0);
        assertEq(_depositCt(lp2, 1_000e6), 1_000e6);
        assertEq(_redeemAllToCt(lp1), 1_000e6);
        assertEq(_redeemAllToCt(lp2), 1_000e6);
    }

    /// @dev The exact top-up includes a rounding margin, so many partial exits never leave the rest short
    function test_caseA_exactTopUpCoversManyExits() public {
        _depositCt(lp1, 500e6);
        _depositCt(lp2, 500e6);
        ct.setRate(1.1e18 + 7);
        _harvestSpoke();
        _topUp();
        vm.startPrank(lp1);
        for (uint256 i; i < 50; ++i) {
            vault.redeem(9_999_999, lp1, lp1);
        }
        vm.stopPrank();
        assertEq(_redeemAllToCt(lp2), 500e6);
        assertEq(_redeemAllToCt(lp1), 500e6 - 50 * 9_999_999);
    }

    /*/////////////////////////////////////////////////////////////
                CASE B: SVUSD EARNS MORE -> CLAW BACK
    /////////////////////////////////////////////////////////////*/

    function test_caseB_harvestExtraThenExitOneToOne() public {
        _depositCt(lp1, 1_000e6);
        ct.setRate(1.04e18);
        _drip(80e18); // vault is the only staker: +80
        _harvestSpoke();

        uint256 _extra = vault.surplusSVusd();
        assertApproxEqRel(svusd.previewRedeem(_extra), 40e18, 0.001e18, "1080 held - 1040 owed");
        vm.prank(vetroSafe);
        (uint256 _sVusdIn, uint256 _vusdOut) = vault.releaseSurplus(type(uint256).max, vetroSafe);
        assertEq(_sVusdIn, _extra);
        assertApproxEqRel(_vusdOut, 40e18, 0.001e18, "unstaked to VUSD, ready to drip again");
        assertEq(vusd.balanceOf(vetroSafe), _vusdOut);
        assertEq(svusd.balanceOf(vetroSafe), 0);
        assertEq(vault.deficitSVusd(), 0);
        assertEq(_redeemAllToCt(lp1), 1_000e6, "never overpaid");
    }

    /// @dev Without a release the share is still capped at 1 ct: the extra stays in the vault
    function test_caseB_shareCappedAtOneCt() public {
        _depositCt(lp1, 1_000e6);
        ct.setRate(1.04e18);
        _drip(80e18);
        _harvestSpoke();
        assertEq(vault.previewRedeem(1_000e6), 1_000e6);
        assertEq(_redeemAllToCt(lp1), 1_000e6);
        assertGt(svusd.balanceOf(address(vault)), 0, "extra left behind for Vetro");
    }

    /*/////////////////////////////////////////////////////////////
                    BUFFER: A WEEK AHEAD IN THE VAULT
    /////////////////////////////////////////////////////////////*/

    /// @dev A buffer above the need keeps exits open as the gap grows; the harvest sweeps only above the buffer
    function test_buffer_keptAndExitsOpen() public {
        _depositCt(lp1, 500e6);
        _depositCt(lp2, 500e6);
        _stakeToVault(20e18); // ~2 weeks of a 10 VUSD/week gap

        ct.setRate(1.01e18); // a week: 10 VUSD of gap
        _harvestSpoke();
        assertEq(vault.deficitSVusd(), 0, "the buffer absorbs it");
        assertApproxEqAbs(vault.surplusSVusd(), 10e18, 1e12, "buffer left");

        vm.prank(vetroSafe);
        (uint256 _swept,) = vault.releaseSurplus(0, vetroSafe);
        assertEq(_swept, 0, "max 0 keeps the buffer");

        assertEq(_redeemAllToCt(lp1), 500e6, "exit at 1 ct, no top-up this week");
        assertApproxEqAbs(vault.surplusSVusd(), 10e18, 1e12, "buffer untouched by the exit");
    }

    function test_buffer_partialHarvest() public {
        _depositCt(lp1, 1_000e6);
        _stakeToVault(30e18);
        vm.prank(vetroSafe);
        (uint256 _swept, uint256 _vusdOut) = vault.releaseSurplus(10e18, vetroSafe);
        assertEq(_swept, 10e18);
        assertEq(_vusdOut, 10e18);
        assertApproxEqAbs(vault.surplusSVusd(), 20e18, 1e12);
    }

    /// @dev The emergency exit stops at one ctDefiUSDT per share, so the buffer stays in the vault
    function test_buffer_emergencyKeepsBuffer() public {
        _depositCt(lp1, 1_000e6);
        _stakeToVault(50e18);
        assertEq(_emergencyWithdrawAll(lp1), 1_000e6, "1000 ct, not 1050");
        assertEq(svusd.balanceOf(address(vault)), 50e18, "buffer left for Vetro");
    }

    /// @dev Shut down, the spoke's rate is not trusted: no surplus leaves while shares are out
    function test_releaseSurplus_refusedWhileSpokeShutDown() public {
        _depositCt(lp1, 1_000e6);
        _stakeToVault(50e18);
        vm.prank(concrete);
        spoke.setShutdown(true);
        vm.prank(vetroSafe);
        vm.expectRevert(ConcreteLPVault.SpokeIsShutdown.selector);
        vault.releaseSurplus(type(uint256).max, vetroSafe);
    }

    function test_deposit_returnsSharesMinted() public {
        ct.mint(lp1, 1_000e6);
        vm.startPrank(lp1);
        ct.approve(address(vault), 1_000e6);
        uint256 _shares = vault.deposit(1_000e6, lp1);
        vm.stopPrank();
        assertEq(_shares, 1_000e6);
        assertEq(vault.balanceOf(lp1), _shares);
    }

    /// @dev After a loss only Vetro's buffer is released, shares out or not: what covers the spoke's deficit stays
    function test_buffer_releasedAfterLossKeepsSpokeDeficit() public {
        _depositCt(lp1, 1_000e6);
        _stakeToVault(50e18);
        ct.setRate(0.9e18);
        assertEq(gateway.spokeSupply(address(spoke)) - spoke.reserve(), 100e18, "the spoke's deficit");
        vm.prank(vetroSafe);
        (uint256 _released,) = vault.releaseSurplus(type(uint256).max, vetroSafe);
        assertEq(_released, 50e18 - 1e12, "Vetro's buffer less the rounding margin");
        assertEq(svusd.balanceOf(address(vault)), 1_000e18 + 1e12, "900 the shares require, 100 the deficit");

        assertEq(_redeemAllToCt(lp1), 1_000e6);
        vm.prank(vetroSafe);
        (_released,) = vault.releaseSurplus(type(uint256).max, vetroSafe);
        assertEq(_released, 1e12, "the rounding margin, once no shares are left");
        assertEq(svusd.balanceOf(address(vault)), 100e18, "the deficit stays");
    }

    /// @dev The spoke's deficit is in VUSD and the stake in sVUSD: with sVUSD above 1 the release still leaves the
    /// shares' requirement plus the deficit, in VUSD, and the LP exits one to one once ctDefiUSDT recovers
    function test_buffer_releasedAfterLossKeepsSpokeDeficitAtSVusdPrice() public {
        _coreDeposit(alice, 1_000e6);
        vm.startPrank(alice);
        vusd.approve(address(svusd), type(uint256).max);
        svusd.deposit(1_000e18, alice);
        vm.stopPrank();
        _depositCt(lp1, 1_000e6);
        _drip(100e18);
        assertApproxEqAbs(svusd.previewRedeem(1e18), 1.05e18, 1, "2,000 staked, 100 dripped");

        ct.setRate(0.9e18);
        uint256 _spokeDeficit = gateway.spokeSupply(address(spoke)) - spoke.reserve();
        assertEq(_spokeDeficit, 100e18);
        vm.prank(vetroSafe);
        (, uint256 _vusdOut) = vault.releaseSurplus(type(uint256).max, vetroSafe);
        assertApproxEqAbs(_vusdOut, 50e18, 2e12, "the drip above the 1,000 the spoke needs");
        assertGe(svusd.previewRedeem(svusd.balanceOf(address(vault))), 900e18 + _spokeDeficit, "shares and deficit");

        ct.setRate(1e18);
        assertEq(_redeemAllToCt(lp1), 1_000e6);
    }

    /// @dev Headroom is the stake above what the shares require plus the margin: the surplus while the spoke is
    /// healthy, the surplus plus what covers the spoke's deficit after a loss, and 0 while short
    function test_headroom_relatesToSurplusAndDeficit() public {
        _depositCt(lp1, 1_000e6);
        _stakeToVault(50e18);
        assertEq(vault.headroomSVusd(), 50e18 - 1e12, "above the shares' 1,000, less the margin");
        assertEq(vault.headroomSVusd(), vault.surplusSVusd());

        ct.setRate(0.9e18);
        uint256 _cover = svusd.previewWithdraw(gateway.spokeSupply(address(spoke)) - spoke.reserve());
        assertEq(_cover, 100e18);
        assertEq(vault.headroomSVusd(), 150e18 - 1e12, "above the shares' 900");
        assertEq(vault.headroomSVusd(), vault.surplusSVusd() + _cover, "the deficit's cover counts as headroom");

        ct.setRate(1.2e18); // ctDefiUSDT earned more than the stake holds
        assertEq(vault.headroomSVusd(), 0);
        assertGt(vault.deficitSVusd(), 0);
    }

    /*/////////////////////////////////////////////////////////////
                EMERGENCY EXIT: PRO RATA, PAID IN CTDEFIUSDT
    /////////////////////////////////////////////////////////////*/

    /// @dev While short, each LP leaves with the ctDefiUSDT its pro rata sVUSD redeems to
    function test_emergency_proRataCtWhileShort() public {
        _depositCt(lp1, 500e6);
        _depositCt(lp2, 500e6);
        ct.setRate(1.1e18);
        _harvestSpoke();

        uint256 _ctBefore = ct.balanceOf(lp1);
        assertEq(_emergencyWithdrawAll(lp1), 454_545454, "half the vault's 1000 sVUSD: 500 VUSD at 1.1");
        assertEq(ct.balanceOf(lp1) - _ctBefore, 454_545454, "paid in ctDefiUSDT");
        assertEq(svusd.balanceOf(lp1), 0, "no sVUSD to the LP");
        assertEq(_emergencyWithdrawAll(lp2), 454_545454);
        assertEq(vault.totalSupply(), 0);
        assertEq(svusd.balanceOf(address(vault)), 0);
    }

    /// @dev With an extra, the payout stops at 1 ct per share and the extra stays for Vetro
    function test_emergency_cappedAtOneCtPerShare() public {
        _depositCt(lp1, 1_000e6);
        ct.setRate(1.04e18);
        _drip(80e18);
        _harvestSpoke();
        assertEq(_emergencyWithdrawAll(lp1), 1_000e6, "one ct per share");
        assertApproxEqRel(svusd.previewRedeem(svusd.balanceOf(address(vault))), 40e18, 0.001e18, "extra left");
    }

    /// @dev Capped by what the spoke can pay (its supply, after the ctDefiUSDT rate rose without a harvest, while
    /// the vault holds more sVUSD than the spoke's VUSD backs): the exit pays exactly its preview and never asks the
    /// spoke for more than it can burn or pay
    function testFuzz_emergency_cappedBySpokePaysPreview(
        uint256 deposit_,
        uint256 rateRiseBps_,
        uint256 extra_,
        uint256 drip_,
        uint256 elapsed_
    ) public {
        deposit_ = bound(deposit_, 1e6, 5_000_000e6);
        rateRiseBps_ = bound(rateRiseBps_, 1, 5_000);
        extra_ = bound(extra_, 1e18, 1_000_000e18) / 1e12 * 1e12;
        drip_ = bound(drip_, 0, 100_000e18);
        elapsed_ = bound(elapsed_, 0, 30 days);

        _depositCt(lp1, deposit_);
        _stakeToVault(extra_);
        if (drip_ >= 1e12) _drip(drip_);
        _skip(elapsed_);
        ct.setRate(1e18 + 1e18 * rateRiseBps_ / 10_000);

        uint256 _shares = vault.balanceOf(lp1);
        uint256 _preview = vault.previewEmergencyWithdraw(_shares);
        uint256 _ctBefore = ct.balanceOf(lp1);
        vm.prank(lp1);
        uint256 _out = vault.emergencyWithdraw(_shares, lp1, lp1);
        assertEq(_out, _preview, "pays the preview");
        assertEq(ct.balanceOf(lp1) - _ctBefore, _out, "receiver gets what is returned");
        assertLe(_out, _shares, "at most one ct per share");
    }

    /// @dev Same state, through the max and preview functions: `redeem` and `withdraw` at their max fit what the
    /// spoke can burn and pay too
    function testFuzz_reads_matchWhenSpokeCapsExits(
        uint256 deposit_,
        uint256 rateRiseBps_,
        uint256 extra_,
        uint256 drip_,
        uint256 elapsed_
    ) public {
        // Up to the spoke's whole mint limit, so the deposit check also meets too little left to mint a share
        deposit_ = bound(deposit_, 1e6, 10_000_000e6);
        rateRiseBps_ = bound(rateRiseBps_, 1, 5_000);
        extra_ = bound(extra_, 1e18, 1_000_000e18) / 1e12 * 1e12;
        drip_ = bound(drip_, 0, 100_000e18);
        elapsed_ = bound(elapsed_, 0, 30 days);

        _depositCt(lp1, deposit_);
        _stakeToVault(extra_);
        if (drip_ >= 1e12) _drip(drip_);
        _skip(elapsed_);
        ct.setRate(1e18 + 1e18 * rateRiseBps_ / 10_000);
        _assertReadsMatch(lp1);
    }

    /// @dev Shut down, Concrete handles its LPs' exit: the emergency exit waits too
    function test_emergency_refusedWhileSpokeShutDown() public {
        _depositCt(lp1, 1_000e6);
        vm.prank(concrete);
        spoke.setShutdown(true);
        assertEq(vault.maxRedeem(lp1), 0);
        vm.expectRevert(ConcreteLPVault.SpokeIsShutdown.selector);
        vault.previewEmergencyWithdraw(1_000e6);
        vm.prank(lp1);
        vm.expectRevert(ConcreteLPVault.SpokeIsShutdown.selector);
        vault.emergencyWithdraw(1_000e6, lp1, lp1);
    }

    /// @dev Concrete's share price unreadable: nothing is valued or paid until it is readable again
    function test_emergency_refusedWhilePriceUnreadable() public {
        _depositCt(lp1, 1_000e6);
        vm.mockCallRevert(address(ct), abi.encodeWithSelector(ct.previewRedeem.selector), "paused");
        vm.expectRevert(bytes("paused"));
        vault.totalAssets();
        vm.expectRevert(bytes("paused"));
        vault.previewRedeem(1_000e6);
        assertEq(vault.maxRedeem(lp1), 0, "normal exits wait for a price");
        vm.expectRevert(bytes("paused"));
        vault.previewEmergencyWithdraw(1_000e6);
        vm.prank(lp1);
        vm.expectRevert(bytes("paused"));
        vault.emergencyWithdraw(1_000e6, lp1, lp1);
    }

    function test_emergency_partialAndOnBehalf() public {
        _depositCt(lp1, 1_000e6);
        vm.prank(lp1);
        vault.approve(lp2, 400e6);
        uint256 _ctBefore = ct.balanceOf(lp2);
        vm.prank(lp2);
        assertEq(vault.emergencyWithdraw(400e6, lp2, lp1), 400e6);
        assertEq(ct.balanceOf(lp2) - _ctBefore, 400e6);
        assertEq(vault.balanceOf(lp1), 600e6);
        assertEq(vault.allowance(lp1, lp2), 0);

        vm.prank(stranger);
        vm.expectRevert();
        vault.emergencyWithdraw(1e6, stranger, lp1);
    }

    /// @dev Off the spoke's whitelist the unstake can't run: the preview reverts where the exit does
    function test_emergency_refusedWhileVaultNotOnSpokeWhitelist() public {
        _depositCt(lp1, 1_000e6);
        bytes memory _data = abi.encodeCall(spoke.setWhitelisted, (address(vault), false));
        vm.prank(vetro);
        manager.schedule(address(spoke), _data, 0);
        _skip(DELAY);
        vm.prank(vetro);
        manager.execute(address(spoke), _data);

        assertEq(vault.maxRedeem(lp1), 0);
        bytes memory _err = abi.encodeWithSelector(ConcreteLPVault.NotWhitelisted.selector, address(vault));
        vm.expectRevert(_err);
        vault.previewEmergencyWithdraw(1_000e6);
        vm.prank(lp1);
        vm.expectRevert(_err);
        vault.emergencyWithdraw(1_000e6, lp1, lp1);
    }

    function test_emergency_sanctionedReceiverRefused() public {
        _depositCt(lp1, 1_000e6);
        _sanction(stranger);
        vm.prank(lp1);
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, stranger));
        vault.emergencyWithdraw(1_000e6, stranger, lp1);
    }

    function test_emergency_zeroRefused() public {
        _depositCt(lp1, 1_000e6);
        vm.startPrank(lp1);
        vm.expectRevert(ConcreteLPVault.AmountIsZero.selector);
        vault.emergencyWithdraw(0, lp1, lp1);
        vm.expectRevert(ConcreteLPVault.AddressIsZero.selector);
        vault.emergencyWithdraw(1e6, address(0), lp1);
        vm.stopPrank();
    }

    /*/////////////////////////////////////////////////////////////
            READS: MAX AND PREVIEW MATCH WHAT THE CALL DOES
    /////////////////////////////////////////////////////////////*/

    /// @dev Each max is callable as is and each preview is exactly what the call returns (state restored after each)
    function _assertReadsMatch(address lp_) internal {
        _assertRedeemRead(lp_);
        _assertWithdrawRead(lp_);
        _assertEmergencyRead(lp_);
        _assertDepositRead(lp_);
    }

    function _assertRedeemRead(address lp_) internal {
        uint256 _maxRedeem = vault.maxRedeem(lp_);
        if (_maxRedeem == 0) return;
        uint256 _snap = vm.snapshotState();
        uint256 _preview = vault.previewRedeem(_maxRedeem);
        uint256 _ctBefore = ct.balanceOf(lp_);
        vm.prank(lp_);
        assertEq(vault.redeem(_maxRedeem, lp_, lp_), _preview, "previewRedeem");
        assertGe(ct.balanceOf(lp_) - _ctBefore, _preview, "redeem pays at least the preview");
        vm.revertToState(_snap);
    }

    function _assertWithdrawRead(address lp_) internal {
        uint256 _maxWithdraw = vault.maxWithdraw(lp_);
        if (_maxWithdraw == 0) return;
        uint256 _snap = vm.snapshotState();
        uint256 _preview = vault.previewWithdraw(_maxWithdraw);
        assertLe(_preview, vault.balanceOf(lp_), "maxWithdraw within the owner's shares");
        uint256 _ctBefore = ct.balanceOf(lp_);
        vm.prank(lp_);
        assertEq(vault.withdraw(_maxWithdraw, lp_, lp_), _preview, "previewWithdraw");
        assertGe(ct.balanceOf(lp_) - _ctBefore, _maxWithdraw, "withdraw pays at least the assets");
        vm.revertToState(_snap);
    }

    /// @dev Reverts where the call does (spoke shut down, price unreadable)
    function _assertEmergencyRead(address lp_) internal {
        uint256 _shares = vault.balanceOf(lp_);
        uint256 _snap = vm.snapshotState();
        try vault.previewEmergencyWithdraw(_shares) returns (uint256 _preview) {
            if (_preview == 0) return;
            uint256 _ctBefore = ct.balanceOf(lp_);
            vm.prank(lp_);
            assertEq(vault.emergencyWithdraw(_shares, lp_, lp_), _preview, "previewEmergencyWithdraw");
            assertEq(ct.balanceOf(lp_) - _ctBefore, _preview, "emergency pays the preview in ctDefiUSDT");
        } catch {
            vm.prank(lp_);
            vm.expectRevert();
            vault.emergencyWithdraw(_shares, lp_, lp_);
        }
        vm.revertToState(_snap);
    }

    function _assertDepositRead(address lp_) internal {
        uint256 _maxDeposit = vault.maxDeposit(lp_);
        if (_maxDeposit == 0) return;
        uint256 _snap = vm.snapshotState();
        uint256 _assets = Math.min(_maxDeposit, 1_000e6);
        uint256 _preview = vault.previewDeposit(_assets);
        assertEq(_depositCt(lp_, _assets), _preview, "previewDeposit");
        vm.revertToState(_snap);
    }

    function test_reads_covered() public {
        _depositCt(lp1, 1_000e6);
        ct.setRate(1.04e18);
        _drip(80e18);
        _harvestSpoke();
        assertEq(vault.maxRedeem(lp1), 1_000e6);
        assertEq(vault.maxWithdraw(lp1), 1_000e6);
        _assertReadsMatch(lp1);
    }

    function test_reads_shortMaxZero() public {
        _depositCt(lp1, 600e6);
        _depositCt(lp2, 400e6);
        ct.setRate(1.1e18);
        _harvestSpoke();
        assertEq(vault.maxRedeem(lp1), 0);
        assertEq(vault.maxWithdraw(lp1), 0);
        assertEq(vault.maxDeposit(lp1), 0);
        _assertReadsMatch(lp1);
        _assertReadsMatch(lp2);
    }

    function test_reads_withBuffer() public {
        _depositCt(lp1, 600e6);
        _depositCt(lp2, 400e6);
        _stakeToVault(150e18);
        ct.setRate(1.1e18);
        _harvestSpoke();
        assertEq(vault.maxRedeem(lp1), 600e6);
        assertEq(vault.maxWithdraw(lp1), 600e6);
        assertEq(vault.previewWithdraw(600e6), 600e6);
        _assertReadsMatch(lp1);
        _assertReadsMatch(lp2);
    }

    function test_reads_shutdownMaxZero() public {
        _depositCt(lp1, 1_000e6);
        vm.prank(concrete);
        spoke.setShutdown(true);
        assertEq(vault.maxRedeem(lp1), 0);
        assertEq(vault.maxWithdraw(lp1), 0);
        assertEq(vault.maxDeposit(lp1), 0);
        _assertReadsMatch(lp1);
    }

    /// @dev Concrete's share price unreadable: the max functions return 0 instead of reverting
    function test_reads_priceUnreadableMaxZero() public {
        _depositCt(lp1, 1_000e6);
        vm.mockCallRevert(address(ct), abi.encodeWithSelector(ct.previewRedeem.selector), "paused");
        assertEq(vault.maxRedeem(lp1), 0);
        assertEq(vault.maxWithdraw(lp1), 0);
        assertEq(vault.maxDeposit(lp1), 0);
        assertEq(vault.maxMint(lp1), 0);
        vm.expectRevert(bytes("paused"));
        vault.previewEmergencyWithdraw(1_000e6);
        _assertReadsMatch(lp1);
    }

    function test_reads_sanctionedMaxZero() public {
        _depositCt(lp1, 1_000e6);
        _sanction(lp1);
        assertEq(vault.maxRedeem(lp1), 0);
        assertEq(vault.maxWithdraw(lp1), 0);
        assertEq(vault.maxDeposit(lp1), 0);
    }

    function test_reads_vaultOffSpokeWhitelistMaxZero() public {
        _depositCt(lp1, 1_000e6);
        bytes memory _data = abi.encodeCall(spoke.setWhitelisted, (address(vault), false));
        vm.prank(vetro);
        manager.schedule(address(spoke), _data, 0);
        _skip(DELAY);
        vm.prank(vetro);
        manager.execute(address(spoke), _data);
        assertEq(vault.maxRedeem(lp1), 0);
        assertEq(vault.maxWithdraw(lp1), 0);
        assertEq(vault.maxDeposit(lp1), 0);
    }

    /// @dev After a loss a direct spoke holder exits first: the spoke holds less ct than the vault's shares are worth,
    /// and the max functions stop at what the spoke still holds
    function test_reads_lossCappedBySpokeCt() public {
        _depositCt(lp1, 1_000e6);
        _whitelist(spoke, lp2);
        ct.mint(lp2, 1_000e6);
        vm.startPrank(lp2);
        ct.approve(address(spoke), 1_000e6);
        spoke.mint(1_000e6, 0, lp2);
        vm.stopPrank();

        ct.setRate(0.9e18);
        vm.prank(lp2);
        spoke.redeem(1_000e18, 0, lp2);

        uint256 _held = ct.balanceOf(address(spoke));
        assertLt(_held, vault.totalAssets(), "spoke holds less than the shares are worth");
        assertEq(vault.maxWithdraw(lp1), _held);
        assertLe(vault.previewRedeem(vault.maxRedeem(lp1)), _held);
        _assertReadsMatch(lp1);
    }

    function test_withdraw_exactCt() public {
        _depositCt(lp1, 1_000e6);
        ct.setRate(1.04e18);
        _drip(80e18);
        _harvestSpoke();
        assertEq(vault.maxWithdraw(lp1), 1_000e6);
        vm.prank(lp1);
        assertEq(vault.withdraw(400e6, lp1, lp1), 400e6, "400 shares for 400 ct");
        assertEq(ct.balanceOf(lp1), 400e6);
        assertEq(vault.balanceOf(lp1), 600e6);
    }

    /*/////////////////////////////////////////////////////////////
                            LOSS
    /////////////////////////////////////////////////////////////*/

    function test_loss_depositsRefusedAndLossNotReleased() public {
        _depositCt(lp1, 1_000e6);
        ct.setRate(0.9e18);
        assertEq(vault.maxDeposit(lp2), 0);

        ct.mint(lp2, 1e6);
        vm.startPrank(lp2);
        ct.approve(address(vault), 1e6);
        vm.expectRevert();
        vault.deposit(1e6, lp2);
        vm.stopPrank();

        // The shares now need 900, but the other 100 covers the spoke's deficit
        assertEq(vault.surplusSVusd(), 0);
        vm.prank(vetroSafe);
        (uint256 _released,) = vault.releaseSurplus(type(uint256).max, vetroSafe);
        assertEq(_released, 0);

        assertEq(_redeemAllToCt(lp1), 1_000e6, "the vault's own sVUSD still buys its ct back");
    }

    /*/////////////////////////////////////////////////////////////
                            FORCE EXIT
    /////////////////////////////////////////////////////////////*/

    function test_forceRedeem_paysLpOwnWalletWithoutApproval() public {
        _depositCt(lp1, 1_000e6);

        vm.expectEmit(address(vault));
        emit ConcreteLPVault.ForceRedeemed(concrete, lp1, 400e6, 400e6);
        vm.prank(concrete);
        assertEq(vault.forceRedeem(lp1, 400e6, 400e6), 400e6);

        assertEq(ct.balanceOf(lp1), 400e6, "paid to the LP");
        assertEq(ct.balanceOf(concrete), 0);
        assertEq(vault.balanceOf(lp1), 600e6);
        assertEq(vault.allowance(lp1, concrete), 0);
    }

    function test_forceRedeem_removedFromWhitelist() public {
        _depositCt(lp1, 100e6);
        vm.prank(vetroSafe);
        vault.setWhitelisted(lp1, false);
        vm.prank(concrete);
        assertEq(vault.forceRedeem(lp1, 100e6, 0), 100e6);
        assertEq(ct.balanceOf(lp1), 100e6);
    }

    function test_forceRedeem_revertIfBelowMinimum() public {
        _depositCt(lp1, 100e6);
        vm.prank(concrete);
        vm.expectRevert(abi.encodeWithSelector(ConcreteLPVault.RedeemableIsLessThanMinimum.selector, 100e6, 100e6 + 1));
        vault.forceRedeem(lp1, 100e6, 100e6 + 1);
    }

    /// @dev No haircut forced on an LP: closed where `redeem` is (short, shut down, sanctioned)
    function test_forceRedeem_revertWhereRedeemIsClosed() public {
        _depositCt(lp1, 500e6);
        _depositCt(lp2, 500e6);
        ct.setRate(1.1e18);
        _harvestSpoke();
        vm.prank(concrete);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxRedeem.selector, lp1, 500e6, 0));
        vault.forceRedeem(lp1, 500e6, 0);

        _topUp();
        vm.prank(concrete);
        assertEq(vault.forceRedeem(lp1, 100e6, 0), 100e6, "open again once covered");

        vm.prank(concrete);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxRedeem.selector, lp1, 401e6, 400e6));
        vault.forceRedeem(lp1, 401e6, 0);

        _sanction(lp2);
        vm.prank(concrete);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxRedeem.selector, lp2, 1e6, 0));
        vault.forceRedeem(lp2, 1e6, 0);

        vm.startPrank(concrete);
        spoke.setShutdown(true);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxRedeem.selector, lp1, 1e6, 0));
        vault.forceRedeem(lp1, 1e6, 0);
        vm.stopPrank();
    }

    /*/////////////////////////////////////////////////////////////
                            WHITELIST
    /////////////////////////////////////////////////////////////*/

    function test_whitelist_gatesDepositsAndTransfers() public {
        ct.mint(stranger, 1e6);
        vm.startPrank(stranger);
        ct.approve(address(vault), 1e6);
        vm.expectRevert();
        vault.deposit(1e6, stranger);
        vm.stopPrank();

        _depositCt(lp1, 100e6);
        vm.prank(lp1);
        vm.expectRevert(abi.encodeWithSelector(ConcreteLPVault.NotWhitelisted.selector, stranger));
        vault.transfer(stranger, 1e6);

        vm.prank(lp1);
        vault.transfer(lp2, 10e6);
        assertEq(vault.balanceOf(lp2), 10e6);
    }

    function test_whitelist_removedHolderCanStillExit() public {
        _depositCt(lp1, 100e6);
        vm.prank(vetroSafe);
        vault.setWhitelisted(lp1, false);
        assertEq(_redeemAllToCt(lp1), 100e6);
    }

    function test_releaseSurplus_refusesZeroReceiver() public {
        vm.prank(vetroSafe);
        vm.expectRevert(ConcreteLPVault.AddressIsZero.selector);
        vault.releaseSurplus(type(uint256).max, address(0));
    }

    function test_restricted() public {
        vm.startPrank(stranger);
        vm.expectRevert();
        vault.setWhitelisted(stranger, true);
        vm.expectRevert();
        vault.releaseSurplus(type(uint256).max, vetroSafe);
        vm.stopPrank();
        // Only Concrete force exits
        vm.prank(vetroSafe);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, vetroSafe));
        vault.forceRedeem(lp1, 1, 0);
    }

    function test_sanctionedLpRefused() public {
        _sanction(lp1);
        ct.mint(lp1, 1e6);
        vm.startPrank(lp1);
        ct.approve(address(vault), 1e6);
        // As receiver, maxDeposit is 0
        vm.expectRevert(abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, lp1, 1e6, 0));
        vault.deposit(1e6, lp1);
        // As caller, screened in the deposit
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, lp1));
        vault.deposit(1e6, lp2);
        vm.stopPrank();
    }

    function test_mintUnsupported() public {
        _depositCt(lp1, 100e6);
        assertEq(vault.maxMint(lp1), 0);
        vm.expectRevert(ConcreteLPVault.NotSupported.selector);
        vault.previewMint(1);
    }

    /// @dev Concrete paused ctDefiUSDT: deposits wait (the spoke refuses mints), exits stay open
    function test_ctPaused_depositsWaitExitsOpen() public {
        _depositCt(lp1, 1_000e6);
        ct.setPaused(true);
        assertEq(vault.maxDeposit(lp1), 0);
        assertEq(vault.maxRedeem(lp1), 1_000e6);
        _assertReadsMatch(lp1);

        ct.mint(lp1, 1e6);
        vm.startPrank(lp1);
        ct.approve(address(vault), 1e6);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, lp1, 1e6, 0));
        vault.deposit(1e6, lp1);
        vm.stopPrank();
        assertEq(_redeemAllToCt(lp1), 1_000e6);
    }

    function test_shutdown_blocksExits() public {
        _depositCt(lp1, 100e6);
        vm.prank(concrete);
        spoke.setShutdown(true);
        assertEq(vault.maxRedeem(lp1), 0);
        assertEq(vault.maxWithdraw(lp1), 0);
    }

    /*/////////////////////////////////////////////////////////////
        DRIP EVERYTHING, LPS REDEEM AT CTDEFIUSDT VALUE
    /////////////////////////////////////////////////////////////*/

    /// @dev Core earns 20%, ctDefiUSDT 10%, 1M each. All harvested yield (core + spoke) is dripped to sVUSD; the vault
    /// redeems at ctDefiUSDT value and its extra is released and dripped again. Concrete LPs end at exactly 10%,
    /// core stakers converge to their 20%.
    function test_dripAll_coreTwentyCtTen() public {
        _coreDeposit(alice, 1_000_000e6);
        vm.startPrank(alice);
        vusd.approve(address(svusd), type(uint256).max);
        svusd.deposit(1_000_000e18, alice);
        vm.stopPrank();
        _depositCt(lp1, 1_000_000e6);

        YieldDistributor _distributor = YieldDistributor(svusd.yieldDistributor());
        bytes32 _distributorRole = _distributor.DISTRIBUTOR_ROLE();
        vm.startPrank(admin);
        _distributor.grantRole(_distributorRole, address(this));
        manager.grantRole(VAULT_ROLE, address(this), 0);
        vm.stopPrank();

        uint256 _coreTvl = 1_000_000e18;
        uint256 _coreWeekly = _coreTvl * 2_000 / 10_000 / 52; // 3,846.15
        uint256 _aliceLast;
        for (uint256 w; w < 12; ++w) {
            uint256 _aliceBefore = svusd.previewRedeem(svusd.balanceOf(alice));
            ct.setRate(ct.rateWad() + ct.rateWad() * 1_000 / 10_000 / 52);
            deal(address(usdt), address(treasury), usdt.balanceOf(address(treasury)) + _coreWeekly / 1e12);
            _skip(7 days);
            _aliceLast = svusd.previewRedeem(svusd.balanceOf(alice)) - _aliceBefore;

            // Weekly batch: harvest every source to Vetro
            vm.startPrank(umm);
            gateway.harvest(address(0), address(this), type(uint256).max);
            gateway.harvest(address(spoke), address(this), type(uint256).max);
            vm.stopPrank();
            // Rebalance the vault: top up a shortfall, or release the extra as VUSD
            uint256 _short = vault.deficitSVusd();
            if (_short > 0) {
                uint256 _vusd = svusd.previewMint(_short) + 1;
                vusd.approve(address(svusd), _vusd);
                svusd.deposit(_vusd, address(vault));
            } else {
                vault.releaseSurplus(type(uint256).max, address(this));
            }
            // Drip everything left, the released extra included
            uint256 _r = vusd.balanceOf(address(this));
            vusd.approve(address(_distributor), _r);
            _distributor.distribute(_r);

            assertEq(vault.previewRedeem(1_000_000e6), 1_000_000e6, "Concrete LPs: 1 ct per share every week");
        }
        assertApproxEqRel(_aliceLast, _coreWeekly, 0.01e18, "core stakers back at 20% (3,846/week)");

        uint256 _ctOut = _redeemAllToCt(lp1);
        assertEq(_ctOut, 1_000_000e6, "LP gets its ct back 1:1...");
        // ...worth (1 + 10%/52)^12 ≈ 1.0233 USDT each: 10% a year, nothing more
        assertApproxEqRel(_ctOut * ct.rateWad() / 1e18, 1_023_300e6, 0.0005e18, "ct yield only");
    }

    /*/////////////////////////////////////////////////////////////
        1M CORE AT 8%, 30M CONCRETE AT 6%: DRIP AT THE LOWEST RATE
    /////////////////////////////////////////////////////////////*/

    /// @dev The drip runs at the lowest source's rate (Concrete's 6%), so once primed the vault's stake earns what its
    /// shares need and the rebalance is about nothing. Core stakers earn 6%; the core yield above it stays with Vetro.
    /// The first week's spoke yield goes to the vault's top-up (no drip has reached it yet), so the treasury funds the
    /// first drip once: a float of about the vault's weekly yield, returned when the vault leaves sVUSD.
    /// @dev Rebalances the vault from this contract's VUSD: stakes the deficit, or releases the surplus here
    function _rebalanceFromThis() internal returns (uint256 _moved) {
        uint256 _deficit = vault.deficitSVusd();
        if (_deficit > 0) {
            _moved = svusd.previewMint(_deficit) + 1;
            vusd.approve(address(svusd), _moved);
            svusd.deposit(_moved, address(vault));
        } else {
            (, _moved) = vault.releaseSurplus(type(uint256).max, address(this));
        }
    }

    function test_lowestRateDrip_oneMillionCoreThirtyMillionCt() public {
        vm.prank(admin);
        gateway.increaseSpokeMintLimit(address(spoke), 31_000_000e18);
        _coreDeposit(alice, 1_000_000e6);
        vm.startPrank(alice);
        vusd.approve(address(svusd), type(uint256).max);
        svusd.deposit(1_000_000e18, alice);
        vm.stopPrank();
        _depositCt(lp1, 30_000_000e6);

        YieldDistributor _distributor = YieldDistributor(svusd.yieldDistributor());
        bytes32 _distributorRole = _distributor.DISTRIBUTOR_ROLE();
        vm.startPrank(admin);
        _distributor.grantRole(_distributorRole, address(this));
        manager.grantRole(VAULT_ROLE, address(this), 0);
        vm.stopPrank();

        uint256 _coreTvl = 1_000_000e18;
        uint256 _coreWeekly = _coreTvl * 800 / 10_000 / 52; // 1,538.46
        uint256 _aliceWeekly = _coreTvl * 600 / 10_000 / 52; // 1,153.85
        uint256 _leftBefore;
        uint256 _floatUsed;
        uint256 _floatAfterWeekOne;
        for (uint256 w; w < 6; ++w) {
            uint256 _aliceBefore = svusd.previewRedeem(svusd.balanceOf(alice));
            ct.setRate(ct.rateWad() + ct.rateWad() * 600 / 10_000 / 52);
            deal(address(usdt), address(treasury), usdt.balanceOf(address(treasury)) + _coreWeekly / 1e12);
            _skip(7 days);
            uint256 _aliceGot = svusd.previewRedeem(svusd.balanceOf(alice)) - _aliceBefore;

            // Weekly batch: harvest core and spoke, rebalance the vault, drip at the lowest rate
            vm.startPrank(umm);
            gateway.harvest(address(0), address(this), type(uint256).max);
            gateway.harvest(address(spoke), address(this), type(uint256).max);
            vm.stopPrank();
            uint256 _moved = _rebalanceFromThis();
            uint256 _drip = svusd.totalAssets() * 600 / 10_000 / 52;
            uint256 _held = vusd.balanceOf(address(this));
            if (_held < _drip) {
                // The treasury adds the float
                uint256 _add = _drip - _held;
                _coreDeposit(address(this), _add / 1e12 + 1);
                _floatUsed += _add;
            }
            vusd.approve(address(_distributor), _drip);
            _distributor.distribute(_drip);
            uint256 _left = vusd.balanceOf(address(this));

            if (w == 0) {
                _floatAfterWeekOne = _floatUsed;
                assertApproxEqRel(_floatUsed, 34_615e18, 0.02e18, "one-time float ~ the vault's first week at 6%");
            } else {
                assertEq(_floatUsed, _floatAfterWeekOne, "no new treasury money after week 1");
                assertApproxEqRel(_aliceGot, _aliceWeekly, 0.01e18, "core stakers earn the lowest rate, 6%");
                assertLe(_moved, 100e18, "the vault's stake earned what its shares need");
                // Part of the core yield above 6% stays with Vetro (a drip sized on totalAssets pays a bit above 6%)
                assertGt(_left, _leftBefore, "core yield above 6% stays");
                assertLe(_left - _leftBefore, _coreWeekly - _aliceWeekly);
            }
            _leftBefore = _left;
            assertEq(vault.previewRedeem(30_000_000e6), 30_000_000e6, "ct LPs: 1 ct per share every week");
        }
        assertEq(_redeemAllToCt(lp1), 30_000_000e6);
    }
}

/// @dev Weekly Safe flow with rates changing every week: the vault always rebalances to 1 ct per share
contract ConcreteLPVaultFlowTest is ConcreteLPVaultTest {
    uint256[6] ctAprBps = [uint256(1_000), 400, 800, 200, 1_200, 600];
    uint256[6] dripBps = [uint256(700), 700, 500, 900, 300, 700];

    function test_flow_weeklyRebalance() public {
        _depositCt(lp1, 1_000_000e6);
        for (uint256 w; w < 6; ++w) {
            ct.setRate(ct.rateWad() + ct.rateWad() * ctAprBps[w] / 10_000 / 52);
            _drip(svusd.totalAssets() * dripBps[w] / 10_000 / 52);
            _harvestSpoke();
            if (vault.deficitSVusd() > 0) {
                _topUp();
            } else {
                vm.prank(vetroSafe);
                vault.releaseSurplus(type(uint256).max, address(this));
            }
            assertEq(vault.deficitSVusd(), 0, "rebalanced");
            assertEq(vault.previewRedeem(1_000_000e6), 1_000_000e6, "1 ct per share");
        }
        assertEq(_redeemAllToCt(lp1), 1_000_000e6);
    }
}
