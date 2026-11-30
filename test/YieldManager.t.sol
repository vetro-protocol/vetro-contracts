// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Gateway} from "src/Gateway.sol";
import {Treasury} from "src/Treasury.sol";
import {deployTreasury} from "test/helpers/Deploy.sol";
import {PeggedToken} from "src/PeggedToken.sol";
import {StakingVault} from "src/StakingVault.sol";
import {YieldDistributor} from "src/YieldDistributor.sol";
import {YieldManager} from "src/YieldManager.sol";
import {IPeggedToken} from "src/interfaces/IPeggedToken.sol";
import {IYieldDistributor} from "src/interfaces/IYieldDistributor.sol";
import {MockChainlinkOracle} from "test/mocks/MockChainlinkOracle.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {MockYieldVault} from "test/mocks/MockYieldVault.sol";
import {MockNonPullingYieldDistributor} from "test/mocks/MockNonPullingYieldDistributor.sol";

/// @dev A spoke whose reserve the test sets
contract MockReserveSpoke {
    address public immutable peggedToken;
    uint256 public reserve;
    bool public shutdown;

    constructor(address peggedToken_) {
        peggedToken = peggedToken_;
    }

    function setReserve(uint256 reserve_) external {
        reserve = reserve_;
    }
}

contract YieldManagerTest is Test {
    using SafeERC20 for IERC20;

    PeggedToken peggedToken;
    Gateway gateway;
    Treasury treasury;
    StakingVault stakingVault;
    YieldDistributor distributor;
    YieldManager yieldManager;
    address owner;
    address admin = makeAddr("admin");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address token;
    MockChainlinkOracle mockOracle;
    MockYieldVault mockVault;

    uint256 constant INITIAL_DEPOSIT = 100_000e6; // 6-decimals collateral
    // 36_500 staked at 10% APR over a 7-day period => exactly 70 per period
    uint256 constant STAKED = 36_500e18;
    uint256 constant MAX_APR_BPS = 1_500;
    uint256 constant APR_BPS = 1_000;
    uint256 constant TARGET_PER_PERIOD = 70e18;
    uint256 constant MAX_PER_PERIOD = 105e18;
    uint256 constant ABSOLUTE_CAP = 1_000e18;
    uint256 constant PERIOD = 7 days;
    address constant CORE = address(0);
    uint256 constant ALL = type(uint256).max;

    event AbsoluteCapUpdated(uint256 previousCap, uint256 newCap);
    event Distributed(address indexed caller, uint256 amount, uint256 bufferLeft);
    event Harvested(address indexed source, uint256 amount);
    event MaxAprUpdated(uint256 previousAprBps, uint256 newAprBps);
    event Swept(address indexed token, uint256 amount, address indexed receiver);

    function setUp() public {
        owner = address(this);
        peggedToken = new PeggedToken("VUSD", "VUSD", owner);
        treasury = deployTreasury(address(peggedToken), admin);
        peggedToken.updateTreasury(address(treasury));
        // The tests act as keeper and maintainer
        vm.startPrank(admin);
        treasury.grantRole(treasury.KEEPER_ROLE(), address(this));
        treasury.grantRole(treasury.MAINTAINER_ROLE(), address(this));
        vm.stopPrank();

        Gateway gatewayImpl = new Gateway();
        bytes memory gatewayInit =
            abi.encodeWithSelector(Gateway.initialize.selector, address(peggedToken), type(uint256).max, 7 days);
        gateway = Gateway(address(new ERC1967Proxy(address(gatewayImpl), gatewayInit)));
        peggedToken.updateGateway(address(gateway));

        StakingVault vaultImpl = new StakingVault();
        stakingVault = StakingVault(
            address(
                new ERC1967Proxy(
                    address(vaultImpl),
                    abi.encodeCall(StakingVault.initialize, (address(peggedToken), "Staked VUSD", "sVUSD", owner))
                )
            )
        );

        YieldDistributor distributorImpl = new YieldDistributor();
        bytes memory distributorInit = abi.encodeWithSelector(
            YieldDistributor.initialize.selector, address(peggedToken), address(stakingVault), admin
        );
        distributor = YieldDistributor(address(new ERC1967Proxy(address(distributorImpl), distributorInit)));
        stakingVault.updateYieldDistributor(address(distributor));

        yieldManager = new YieldManager(
            IPeggedToken(address(peggedToken)), IYieldDistributor(address(distributor)), MAX_APR_BPS, ABSOLUTE_CAP
        );

        token = address(new MockERC20());
        mockVault = new MockYieldVault(token);
        mockOracle = new MockChainlinkOracle(1e8);

        vm.startPrank(admin);
        treasury.addToWhitelist(token, address(mockVault), address(mockOracle), 1 hours);
        treasury.grantRole(treasury.UMM_ROLE(), address(yieldManager));
        treasury.grantRole(treasury.KEEPER_ROLE(), keeper);
        distributor.grantRole(distributor.DISTRIBUTOR_ROLE(), address(yieldManager));
        vm.stopPrank();

        // Seed backed supply: alice mints pegged tokens by depositing collateral
        deal(token, alice, INITIAL_DEPOSIT);
        vm.startPrank(alice);
        IERC20(token).forceApprove(address(gateway), INITIAL_DEPOSIT);
        gateway.deposit(token, INITIAL_DEPOSIT, 0, alice);
        IERC20(address(peggedToken)).forceApprove(address(stakingVault), STAKED);
        stakingVault.deposit(STAKED, alice);
        vm.stopPrank();
    }

    /// @dev Simulates yield by donating collateral to the treasury (loose balance counts in reserve)
    function createExcess(uint256 tokenAmount) internal {
        deal(token, address(this), tokenAmount);
        IERC20(token).safeTransfer(address(treasury), tokenAmount);
    }

    function fillBuffer(uint256 tokenAmount) internal {
        createExcess(tokenAmount);
        vm.prank(keeper);
        yieldManager.harvest(CORE, ALL);
    }

    function distributeAt(uint256 aprBps) internal returns (uint256 amount) {
        amount = yieldManager.amountForApr(aprBps);
        if (amount > 0) yieldManager.distribute(amount);
    }

    function dripLeft() internal view returns (uint256) {
        uint256 _finish = distributor.periodFinish();
        if (block.timestamp >= _finish) return 0;
        return ((_finish - block.timestamp) * distributor.rewardRate()) / 1e18;
    }

    function assertBackingInvariant() internal view {
        assertGe(
            treasury.reserve(), peggedToken.totalSupply() - gateway.amoSupply(), "reserve must cover backed supply"
        );
    }

    // --- constructor ---

    function test_constructor() public view {
        assertEq(address(yieldManager.PEGGED_TOKEN()), address(peggedToken), "pegged token mismatch");
        assertEq(address(yieldManager.YIELD_DISTRIBUTOR()), address(distributor), "distributor mismatch");
        assertEq(yieldManager.maxAprBps(), MAX_APR_BPS, "max apr mismatch");
        assertEq(yieldManager.absoluteCap(), ABSOLUTE_CAP, "cap mismatch");
    }

    function test_constructor_revertIfAddressIsZero() public {
        vm.expectRevert(YieldManager.AddressIsZero.selector);
        new YieldManager(IPeggedToken(address(0)), IYieldDistributor(address(distributor)), 0, 1);

        vm.expectRevert(YieldManager.AddressIsZero.selector);
        new YieldManager(IPeggedToken(address(peggedToken)), IYieldDistributor(address(0)), 0, 1);
    }

    function test_constructor_revertIfAssetMismatch() public {
        YieldDistributor otherImpl = new YieldDistributor();
        bytes memory otherInit =
            abi.encodeWithSelector(YieldDistributor.initialize.selector, token, address(stakingVault), admin);
        YieldDistributor otherDistributor = YieldDistributor(address(new ERC1967Proxy(address(otherImpl), otherInit)));

        vm.expectRevert(YieldManager.AssetMismatch.selector);
        new YieldManager(IPeggedToken(address(peggedToken)), IYieldDistributor(address(otherDistributor)), 0, 1);
    }

    function test_constructor_revertIfMaxAprTooHigh() public {
        vm.expectRevert(abi.encodeWithSelector(YieldManager.MaxAprTooHigh.selector, 5_001, 5_000));
        new YieldManager(IPeggedToken(address(peggedToken)), IYieldDistributor(address(distributor)), 5_001, 1);
    }

    function test_constructor_revertIfAbsoluteCapIsZero() public {
        vm.expectRevert(YieldManager.AbsoluteCapIsZero.selector);
        new YieldManager(IPeggedToken(address(peggedToken)), IYieldDistributor(address(distributor)), 0, 0);
    }

    // --- distribute ---

    function test_distribute() public {
        fillBuffer(1_000e6);
        assertEq(yieldManager.amountForApr(APR_BPS), TARGET_PER_PERIOD, "preview mismatch");

        vm.expectEmit();
        emit Distributed(keeper, TARGET_PER_PERIOD, 1_000e18 - TARGET_PER_PERIOD);
        vm.prank(keeper);
        yieldManager.distribute(TARGET_PER_PERIOD);

        assertEq(yieldManager.buffer(), 1_000e18 - TARGET_PER_PERIOD, "rest stays buffered");
        assertEq(peggedToken.balanceOf(address(distributor)), TARGET_PER_PERIOD, "distributor funded");
        assertApproxEqAbs(dripLeft(), TARGET_PER_PERIOD, 2, "distributor drips the amount over the period");
        assertApproxEqAbs(yieldManager.currentAprBps(), APR_BPS, 1, "drips at the target APR");
    }

    function test_distribute_upToMaxApr() public {
        fillBuffer(1_000e6);
        assertEq(yieldManager.maxDistribute(), MAX_PER_PERIOD, "headroom is one period at max APR");

        yieldManager.distribute(MAX_PER_PERIOD);

        assertEq(yieldManager.maxDistribute(), 0, "no headroom left");
    }

    function test_distribute_upToAbsoluteCap() public {
        fillBuffer(1_000e6);
        vm.prank(admin);
        yieldManager.setAbsoluteCap(20e18);
        assertEq(yieldManager.maxDistribute(), 20e18, "cap should bind the headroom");

        assertEq(yieldManager.distribute(21e18), 20e18, "clamped to the cap");
        assertApproxEqAbs(dripLeft(), 20e18, 2, "drip at the cap");
    }

    function test_distribute_clampsToMaxApr() public {
        fillBuffer(1_000e6);

        vm.expectEmit();
        emit Distributed(keeper, MAX_PER_PERIOD, 1_000e18 - MAX_PER_PERIOD);
        vm.prank(keeper);
        assertEq(yieldManager.distribute(MAX_PER_PERIOD + 1e18), MAX_PER_PERIOD, "clamped to the max APR");
    }

    function test_distribute_emptyBufferIsNoop() public {
        assertEq(yieldManager.buffer(), 0, "empty buffer with the caps open");
        vm.recordLogs();
        assertEq(yieldManager.distribute(1e18), 0, "nothing to send");
        assertEq(vm.getRecordedLogs().length, 0, "no-op must not emit");
        assertEq(distributor.periodFinish(), 0, "distributor untouched");
    }

    function test_distribute_clampsToBuffer() public {
        fillBuffer(5e6);
        assertEq(yieldManager.amountForApr(APR_BPS), 5e18, "preview limited by the buffer");
        assertEq(yieldManager.distribute(5e18 + 1), 5e18, "clamped to the buffer");
        assertEq(yieldManager.buffer(), 0, "buffer drained");
    }

    function test_distribute_staleAmountClampedAfterExit() public {
        fillBuffer(1_000e6);
        uint256 simulated = yieldManager.maxDistribute();

        // A staker leaves between the keeper's simulation and inclusion, lowering the cap
        uint256 shares = stakingVault.balanceOf(alice);
        vm.prank(alice);
        stakingVault.requestRedeem(shares / 2, alice);

        uint256 sent = yieldManager.distribute(simulated);
        assertLt(sent, simulated, "stale amount clamped, not reverted");
        assertApproxEqAbs(sent, MAX_PER_PERIOD / 2, 2, "sends the lowered cap");
    }

    function test_distribute_emptyVaultIsNoop() public {
        fillBuffer(1_000e6);
        uint256 shares = stakingVault.balanceOf(alice);
        vm.prank(alice);
        stakingVault.requestRedeem(shares, alice);
        assertEq(stakingVault.totalAssets(), 0, "no assets earning");

        assertEq(yieldManager.amountForApr(APR_BPS), 0, "no stakers, no yield");
        vm.recordLogs();
        assertEq(yieldManager.distribute(1e18), 0, "nothing sent");
        assertEq(vm.getRecordedLogs().length, 0, "no-op must not emit");
    }

    function test_distribute_noSharesWithAssetsIsNoop() public {
        fillBuffer(1_000e6);
        uint256 shares = stakingVault.balanceOf(alice);
        vm.prank(alice);
        stakingVault.requestRedeem(shares, alice);
        // A donation leaves assets in a vault with no shares to earn them
        vm.prank(alice);
        IERC20(address(peggedToken)).safeTransfer(address(stakingVault), 10_000e18);
        assertGt(stakingVault.totalAssets(), 0, "assets without shares");

        assertEq(yieldManager.maxDistribute(), 0, "must not feed a drip nobody earns");
        assertEq(yieldManager.distribute(1e18), 0, "nothing sent");
    }

    function test_distribute_maxAprZeroIsNoop() public {
        fillBuffer(1_000e6);
        vm.prank(admin);
        yieldManager.setMaxApr(0);

        assertEq(yieldManager.maxDistribute(), 0, "zero max APR pauses distribution");
        assertEq(yieldManager.distribute(1e18), 0, "nothing sent");
    }

    function test_distribute_repeatCallsCannotStackPastCap() public {
        fillBuffer(1_000e6);
        yieldManager.distribute(MAX_PER_PERIOD);

        assertLe(yieldManager.distribute(1e18), 1, "repeat call sends nothing past the cap");

        skip(1 days);
        uint256 topUp = yieldManager.maxDistribute();
        // ~1 day of drip consumed; accrued yield nudges the cap up slightly
        assertApproxEqRel(topUp, MAX_PER_PERIOD / 7, 0.01e18, "headroom is ~one day of drip");
        yieldManager.distribute(topUp);
    }

    function test_distribute_keeperDepositCannotPassAbsoluteCap() public {
        fillBuffer(10_000e6);
        vm.prank(admin);
        yieldManager.setAbsoluteCap(150e18);
        // A keeper-timed deposit doubles spot totalAssets right before the call
        deal(address(peggedToken), bob, STAKED);
        vm.startPrank(bob);
        IERC20(address(peggedToken)).forceApprove(address(stakingVault), STAKED);
        stakingVault.deposit(STAKED, bob);
        vm.stopPrank();
        assertEq(yieldManager.maxDistribute(), 150e18, "cap binds the inflated APR headroom");

        assertEq(yieldManager.distribute(2 * MAX_PER_PERIOD), 150e18, "clamped to the absolute cap");
    }

    function test_distribute_lateKeeperNoCatchUp() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);

        skip(3 * PERIOD);
        uint256 topUp = distributeAt(APR_BPS);

        assertApproxEqRel(topUp, TARGET_PER_PERIOD, 0.01e18, "no catch-up for missed periods");
        assertApproxEqAbs(dripLeft(), topUp, 2, "drip equals one period of target");
    }

    function test_distribute_followsTvl() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);

        vm.startPrank(alice);
        IERC20(address(peggedToken)).safeTransfer(bob, STAKED);
        vm.stopPrank();
        vm.startPrank(bob);
        IERC20(address(peggedToken)).forceApprove(address(stakingVault), STAKED);
        stakingVault.deposit(STAKED, bob);
        vm.stopPrank();
        assertApproxEqAbs(yieldManager.currentAprBps(), APR_BPS / 2, 1, "deposit dilutes the APR");

        uint256 topUp = distributeAt(APR_BPS);

        assertApproxEqAbs(topUp, TARGET_PER_PERIOD, 1e6, "doubled TVL doubles the target");
        assertApproxEqAbs(dripLeft(), 2 * TARGET_PER_PERIOD, 1e6, "drip at the doubled target");
    }

    function test_distribute_loweredMaxAprBlocksUntilDripFalls() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);

        vm.prank(admin);
        yieldManager.setMaxApr(APR_BPS / 2);

        skip(1 days);
        assertEq(yieldManager.maxDistribute(), 0, "drip still above the lowered cap");

        skip(3 days); // remaining drip ~30 < new cap ~35
        assertGt(yieldManager.maxDistribute(), 0, "headroom once the drip falls under the cap");
    }

    function test_distribute_matchesDistributorRollover() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);
        skip(2 days);

        uint256 rolled = yieldManager.undistributed();
        uint256 topUp = distributeAt(APR_BPS);
        assertApproxEqAbs(dripLeft(), rolled + topUp, 2, "distributor rolled over undistributed + top-up");
    }

    function test_distribute_absoluteCapIsWeeklyWhateverDuration() public {
        fillBuffer(1_000e6);
        vm.prank(admin);
        yieldManager.setAbsoluteCap(70e18);
        vm.prank(admin);
        distributor.updateYieldDuration(1 days);

        // 70/week scales to 10/day, under the 15/day the max APR allows
        assertEq(yieldManager.maxDistribute(), 10e18, "cap scaled to the 1-day period");
        assertEq(yieldManager.distribute(11e18), 10e18, "clamped to the scaled cap");
    }

    function test_distribute_maxAprIsDurationInvariant() public {
        fillBuffer(1_000e6);
        vm.prank(admin);
        distributor.updateYieldDuration(1 days);

        assertEq(yieldManager.maxDistribute(), MAX_PER_PERIOD / 7, "one day at the max APR");
    }

    function test_distribute_weeklyOutflowBoundedWithShortDuration() public {
        fillBuffer(10_000e6);
        vm.prank(admin);
        yieldManager.setAbsoluteCap(70e18);
        vm.prank(admin);
        distributor.updateYieldDuration(1 days);

        uint256 bufferBefore = yieldManager.buffer();
        for (uint256 i; i < 7 * 24; ++i) {
            uint256 amount = yieldManager.maxDistribute();
            if (amount > 0) yieldManager.distribute(amount);
            skip(1 hours);
        }

        // Pays at most the weekly cap, plus at most one 1-day period pre-funded
        assertLe(bufferBefore - yieldManager.buffer(), 70e18 + 10e18 + 1e6, "weekly outflow above the cap");
    }

    function test_distribute_revertIfZeroAmount() public {
        fillBuffer(1_000e6);
        vm.expectRevert(YieldManager.AmountIsZero.selector);
        yieldManager.distribute(0);
    }

    function test_distribute_exitsRaiseAprAboveMaxUntilDripFalls() public {
        fillBuffer(1_000e6);
        yieldManager.distribute(MAX_PER_PERIOD);

        // Half the stake exits: the fixed drip now pays the rest double the max APR
        uint256 shares = stakingVault.balanceOf(alice);
        vm.prank(alice);
        stakingVault.requestRedeem(shares / 2, alice);
        assertApproxEqAbs(yieldManager.currentAprBps(), 2 * MAX_APR_BPS, 2, "exit raises the APR");
        assertEq(yieldManager.maxDistribute(), 0, "no top-up while above the cap");

        skip(4 days); // remaining drip ~45 < new cap ~52.5
        assertGt(yieldManager.maxDistribute(), 0, "headroom once the drip falls under the cap");
    }

    function test_distribute_shortAmountLowersCurrentApr() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);
        skip(6 days);

        // Stretching the last day of drip plus a small amount over a fresh period lowers the rate
        yieldManager.distribute(1e18);
        assertLt(yieldManager.currentAprBps(), APR_BPS / 2, "short amount lowers the current APR");
    }

    function test_distribute_donationCountsAsBuffer() public {
        deal(address(peggedToken), address(this), 50e18);
        IERC20(address(peggedToken)).safeTransfer(address(yieldManager), 50e18);

        assertEq(yieldManager.buffer(), 50e18, "donation is buffer");
        yieldManager.distribute(50e18);
        assertEq(yieldManager.buffer(), 0, "donation distributed");
    }

    function test_distribute_revertIfNotKeeper() public {
        fillBuffer(1_000e6);
        bytes32 keeperRole = yieldManager.KEEPER_ROLE();
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(YieldManager.AccessControlUnauthorizedAccount.selector, bob, keeperRole));
        yieldManager.distribute(1e18);
    }

    function test_distribute_revertIfDistributorOvershoots() public {
        // Without pulling first, accrued yield is re-dripped on top of the top-up
        MockNonPullingYieldDistributor legacyImpl = new MockNonPullingYieldDistributor();
        MockNonPullingYieldDistributor legacy = MockNonPullingYieldDistributor(
            address(
                new ERC1967Proxy(
                    address(legacyImpl),
                    abi.encodeCall(
                        MockNonPullingYieldDistributor.initialize, (address(peggedToken), address(stakingVault), admin)
                    )
                )
            )
        );
        stakingVault.updateYieldDistributor(address(legacy));
        YieldManager legacyManager = new YieldManager(
            IPeggedToken(address(peggedToken)), IYieldDistributor(address(legacy)), MAX_APR_BPS, ABSOLUTE_CAP
        );
        vm.startPrank(admin);
        treasury.grantRole(treasury.UMM_ROLE(), address(legacyManager));
        legacy.grantRole(legacy.DISTRIBUTOR_ROLE(), address(legacyManager));
        vm.stopPrank();

        createExcess(1_000e6);
        vm.prank(keeper);
        legacyManager.harvestAndDistribute(_coreSources(), _allAmounts(), MAX_PER_PERIOD);

        skip(3 days); // accrued yield sits unpulled in the distributor
        uint256 headroom = legacyManager.maxDistribute();
        vm.prank(keeper);
        vm.expectPartialRevert(YieldManager.DripExceedsCap.selector);
        legacyManager.distribute(headroom);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_distribute_dripNeverExceedsCap(uint32[5] memory gaps_, uint96[5] memory amounts_) public {
        fillBuffer(10_000e6);
        for (uint256 i; i < gaps_.length; ++i) {
            skip(bound(gaps_[i], 0, 2 * PERIOD));
            uint256 headroom = yieldManager.maxDistribute();
            uint256 cap = stakingVault.totalAssets() * MAX_APR_BPS * PERIOD / (10_000 * 365 days);
            uint256 amount = bound(amounts_[i], 1, 2 * MAX_PER_PERIOD);
            uint256 sent = yieldManager.distribute(amount);
            assertEq(sent, amount < headroom ? amount : headroom, "sends min(amount, maxDistribute)");
            assertLe(dripLeft(), cap, "drip must not exceed one period at max APR");
        }
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_distribute_amountForAprHitsTarget(uint32[5] memory gaps_, uint16[5] memory aprs_) public {
        fillBuffer(10_000e6);
        for (uint256 i; i < gaps_.length; ++i) {
            skip(bound(gaps_[i], 0, 2 * PERIOD));
            uint256 aprBps = bound(aprs_[i], 1, MAX_APR_BPS);
            if (distributeAt(aprBps) > 0) {
                assertLe(yieldManager.currentAprBps(), aprBps, "drip must not exceed the target");
                assertApproxEqAbs(yieldManager.currentAprBps(), aprBps, 1, "drip must sit at target");
            }
        }
    }

    // --- harvest ---

    function test_harvest() public {
        createExcess(1_000e6);
        assertEq(yieldManager.harvestable(CORE), 1_000e18, "harvestable should equal donated excess");
        uint256 reserveBefore = treasury.reserve();

        vm.expectEmit();
        emit Harvested(CORE, 1_000e18);
        vm.prank(keeper);
        uint256 minted = yieldManager.harvest(CORE, ALL);

        assertEq(minted, 1_000e18, "minted amount mismatch");
        assertEq(yieldManager.buffer(), 1_000e18, "harvest should fill the buffer");
        assertEq(peggedToken.balanceOf(address(distributor)), 0, "harvest must not distribute");
        assertEq(treasury.reserve(), reserveBefore, "no collateral moves");
        assertEq(yieldManager.harvestable(CORE), 0, "excess should be fully harvested");
        assertBackingInvariant();
    }

    function test_harvest_upToAmount() public {
        createExcess(1_000e6);

        vm.prank(keeper);
        assertEq(yieldManager.harvest(CORE, 400e18), 400e18);
        assertEq(yieldManager.harvestable(CORE), 600e18, "the rest stays harvestable");
        assertBackingInvariant();
    }

    function test_harvest_nothingToHarvest() public {
        vm.recordLogs();
        vm.prank(keeper);
        uint256 minted = yieldManager.harvest(CORE, ALL);

        assertEq(minted, 0, "nothing to harvest");
        assertEq(vm.getRecordedLogs().length, 0, "no-op harvest must not emit");
    }

    function test_harvest_excessInVault() public {
        // Yield in the vault counts like loose collateral, and nothing is withdrawn
        createExcess(1_000e6);
        treasury.push(token, 1_000e6);
        assertEq(IERC20(token).balanceOf(address(treasury)), 0, "excess should sit in the vault");

        vm.prank(keeper);
        uint256 minted = yieldManager.harvest(CORE, ALL);

        assertEq(minted, 1_000e18, "minted amount mismatch");
        assertBackingInvariant();
    }

    function test_harvest_leavesDepositRoom() public {
        // No collateral moves, so net deposits and the room under the cap are untouched
        treasury.updateDepositCap(token, INITIAL_DEPOSIT + 1_000e6);
        createExcess(1_000e6);

        vm.prank(keeper);
        yieldManager.harvest(CORE, ALL);
        assertEq(treasury.netDeposited(token), INITIAL_DEPOSIT);
        assertEq(treasury.maxDeposit(token), 1_000e6);
        assertBackingInvariant();
    }

    function test_harvest_notBlockedByDepositCap() public {
        treasury.updateDepositCap(token, INITIAL_DEPOSIT);
        createExcess(1_000e6);

        vm.prank(keeper);
        assertEq(yieldManager.harvest(CORE, ALL), 1_000e18);
    }

    function test_harvest_noMintFee() public {
        gateway.updateMintFee(token, 50); // 0.5%, charged on deposits only
        createExcess(1_000e6);

        vm.prank(keeper);
        assertEq(yieldManager.harvest(CORE, ALL), 1_000e18, "harvest pays no mint fee");
        assertEq(yieldManager.harvestable(CORE), 0);
        assertBackingInvariant();
    }

    function test_harvest_priceBelowParWithinTolerance() public {
        mockOracle.updatePrice(0.995e8); // 0.5% below par, within the treasury's 1% priceTolerance
        createExcess(1_000e6);

        // Repricing shrinks the whole reserve: excess = 101_000 * 0.995 - 100_000 = 495 pegged
        vm.prank(keeper);
        assertEq(yieldManager.harvest(CORE, ALL), 495e18, "minted at the oracle price");
        assertBackingInvariant();
    }

    function test_harvest_priceAboveParWithinTolerance_nothingWithoutYield() public {
        mockOracle.updatePrice(1.005e8);
        assertEq(yieldManager.harvestable(CORE), 0, "an above-par tick is not yield");

        vm.prank(keeper);
        uint256 minted = yieldManager.harvest(CORE, ALL);

        assertEq(minted, 0, "nothing to harvest");
        mockOracle.updatePrice(1e8);
        assertBackingInvariant();
    }

    function test_harvest_priceAboveParWithinTolerance() public {
        mockOracle.updatePrice(1.005e8);
        createExcess(1_000e6);
        assertEq(yieldManager.harvestable(CORE), 1_000e18, "only the donated excess is harvestable");

        vm.prank(keeper);
        uint256 minted = yieldManager.harvest(CORE, ALL);

        assertEq(minted, 1_000e18, "minted should equal the real excess");
        assertEq(yieldManager.harvestable(CORE), 0, "excess should be fully harvested");
        mockOracle.updatePrice(1e8);
        assertBackingInvariant();
    }

    /// @dev Beyond the tolerance a mint would revert, but the reserve still values the token, capped at par
    function test_harvest_priceAboveTolerance_harvestsAtPar() public {
        mockOracle.updatePrice(1.02e8);
        createExcess(1_000e6);

        vm.prank(keeper);
        assertEq(yieldManager.harvest(CORE, ALL), 1_000e18, "only the real excess, valued at par");
        mockOracle.updatePrice(1e8);
        assertBackingInvariant();
    }

    function test_harvest_priceBelowTolerance_nothingWhenDiscountExceedsExcess() public {
        createExcess(1_000e6);
        mockOracle.updatePrice(0.98e8); // 2% below par, beyond the treasury's 1% priceTolerance

        // Reserve is 101_000 * 0.98 = 98_980 against 100_000 backed, so there is nothing to harvest
        assertEq(yieldManager.harvestable(CORE), 0);
        vm.prank(keeper);
        assertEq(yieldManager.harvest(CORE, ALL), 0);
    }

    function test_harvest_priceBeyondToleranceValuedAtOracle() public {
        createExcess(5_000e6);
        mockOracle.updatePrice(0.98e8); // 2% below par, beyond the treasury's 1% priceTolerance

        // The reserve still values the token, at its lower oracle price: 105_000 * 0.98 - 100_000 = 2_900
        vm.prank(keeper);
        assertEq(yieldManager.harvest(CORE, ALL), 2_900e18);
    }

    function test_harvest_revertIfStale() public {
        createExcess(1_000e6);
        skip(2 hours); // past the 1 hour stale period

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Treasury.StalePrice.selector, address(mockOracle)));
        yieldManager.harvest(CORE, ALL);
    }

    function test_harvest_revertWithoutUmmRole() public {
        createExcess(1_000e6);
        bytes32 _ummRole = treasury.UMM_ROLE();
        vm.prank(admin);
        treasury.revokeRole(_ummRole, address(yieldManager));

        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(Gateway.AccessControlUnauthorizedAccount.selector, address(yieldManager), _ummRole)
        );
        yieldManager.harvest(CORE, ALL);
    }

    function test_harvest_revertIfNotKeeper() public {
        bytes32 keeperRole = yieldManager.KEEPER_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(YieldManager.AccessControlUnauthorizedAccount.selector, alice, keeperRole)
        );
        yieldManager.harvest(CORE, ALL);
    }

    // --- harvestBatch ---

    function _one(address source_, uint256 amount_)
        internal
        pure
        returns (address[] memory sources_, uint256[] memory amounts_)
    {
        sources_ = new address[](1);
        amounts_ = new uint256[](1);
        sources_[0] = source_;
        amounts_[0] = amount_;
    }

    function _coreSources() internal pure returns (address[] memory sources_) {
        sources_ = new address[](1);
    }

    function _allAmounts() internal pure returns (uint256[] memory amounts_) {
        amounts_ = new uint256[](1);
        amounts_[0] = ALL;
    }

    function test_harvestBatch() public {
        createExcess(1_000e6);
        (address[] memory _sources, uint256[] memory _amounts) = _one(CORE, ALL);
        vm.expectEmit(address(yieldManager));
        emit Harvested(CORE, 1_000e18);
        vm.prank(keeper);
        assertEq(yieldManager.harvestBatch(_sources, _amounts), 1_000e18);
        assertEq(yieldManager.buffer(), 1_000e18);
    }

    function test_harvestBatch_upToAmount() public {
        createExcess(1_000e6);
        (address[] memory _sources, uint256[] memory _amounts) = _one(CORE, 400e18);
        vm.prank(keeper);
        assertEq(yieldManager.harvestBatch(_sources, _amounts), 400e18);
        assertEq(yieldManager.harvestable(CORE), 600e18, "the rest stays harvestable");
    }

    function test_harvestBatch_emptyMintsNothing() public {
        createExcess(1_000e6);
        vm.prank(keeper);
        assertEq(yieldManager.harvestBatch(new address[](0), new uint256[](0)), 0);
    }

    /// @dev All or nothing: a source that cannot be valued reverts the batch
    function test_harvestBatch_revertIfStale() public {
        createExcess(1_000e6);
        skip(2 hours);
        (address[] memory _sources, uint256[] memory _amounts) = _one(CORE, ALL);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Treasury.StalePrice.selector, address(mockOracle)));
        yieldManager.harvestBatch(_sources, _amounts);
    }

    function test_harvestBatch_revertWithoutUmmRole() public {
        createExcess(1_000e6);
        bytes32 _ummRole = treasury.UMM_ROLE();
        vm.prank(admin);
        treasury.revokeRole(_ummRole, address(yieldManager));
        (address[] memory _sources, uint256[] memory _amounts) = _one(CORE, ALL);

        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(Gateway.AccessControlUnauthorizedAccount.selector, address(yieldManager), _ummRole)
        );
        yieldManager.harvestBatch(_sources, _amounts);
    }

    function test_harvestBatch_revertIfLengthMismatch() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YieldManager.LengthMismatch.selector, 1, 0));
        yieldManager.harvestBatch(new address[](1), new uint256[](0));
    }

    function test_harvestBatch_revertIfNotKeeper() public {
        bytes32 keeperRole = yieldManager.KEEPER_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(YieldManager.AccessControlUnauthorizedAccount.selector, alice, keeperRole)
        );
        yieldManager.harvestBatch(new address[](0), new uint256[](0));
    }

    // --- harvestAndDistribute ---

    function test_harvestAndDistribute() public {
        createExcess(1_000e6);

        vm.prank(keeper);
        (uint256 minted, uint256 distributed) =
            yieldManager.harvestAndDistribute(_coreSources(), _allAmounts(), TARGET_PER_PERIOD);

        assertEq(minted, 1_000e18, "minted mismatch");
        assertEq(distributed, TARGET_PER_PERIOD, "distributed mismatch");
        assertEq(yieldManager.buffer(), 1_000e18 - TARGET_PER_PERIOD, "rest stays buffered");
        assertBackingInvariant();
    }

    /// @dev Several sources are harvested, then distributed once from the whole buffer
    function test_harvestAndDistribute_batchDistributesOnce() public {
        createExcess(1_000e6);
        MockReserveSpoke _spoke = new MockReserveSpoke(address(peggedToken));
        vm.prank(admin);
        gateway.addSpoke(address(_spoke));
        _spoke.setReserve(50e18);
        address[] memory _sources = new address[](2);
        _sources[1] = address(_spoke);
        uint256[] memory _amounts = new uint256[](2);
        _amounts[0] = _amounts[1] = ALL;

        vm.recordLogs();
        vm.prank(keeper);
        (uint256 minted, uint256 distributed) = yieldManager.harvestAndDistribute(_sources, _amounts, TARGET_PER_PERIOD);

        assertEq(minted, 1_050e18, "core and spoke");
        assertEq(distributed, TARGET_PER_PERIOD);
        assertEq(gateway.spokeSupply(address(_spoke)), 50e18);
        Vm.Log[] memory _logs = vm.getRecordedLogs();
        uint256 _distributions;
        for (uint256 i; i < _logs.length; ++i) {
            if (_logs[i].emitter == address(yieldManager) && _logs[i].topics[0] == Distributed.selector) {
                ++_distributions;
            }
        }
        assertEq(_distributions, 1, "one distribution");
    }

    function test_harvestAndDistribute_revertIfLengthMismatch() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YieldManager.LengthMismatch.selector, 2, 1));
        yieldManager.harvestAndDistribute(new address[](2), new uint256[](1), 1e18);
    }

    function test_harvestAndDistribute_distributesBufferWithoutExcess() public {
        fillBuffer(1_000e6);

        vm.prank(keeper);
        (uint256 minted,) = yieldManager.harvestAndDistribute(_coreSources(), _allAmounts(), TARGET_PER_PERIOD);

        assertEq(minted, 0, "nothing to harvest");
        assertEq(yieldManager.buffer(), 1_000e18 - TARGET_PER_PERIOD, "buffer still pays out");
    }

    function test_harvestAndDistribute_clampsAboveCapAndKeepsHarvest() public {
        createExcess(1_000e6);

        vm.expectEmit();
        emit Distributed(keeper, MAX_PER_PERIOD, 1_000e18 - MAX_PER_PERIOD);
        vm.prank(keeper);
        (uint256 minted, uint256 distributed) =
            yieldManager.harvestAndDistribute(_coreSources(), _allAmounts(), MAX_PER_PERIOD + 1e18);

        assertEq(minted, 1_000e18, "harvest kept");
        assertEq(distributed, MAX_PER_PERIOD, "clamped to the cap");
    }

    function test_harvestAndDistribute_keepsHarvestWhenCapsFull() public {
        fillBuffer(1_000e6);
        yieldManager.distribute(MAX_PER_PERIOD);
        createExcess(1_000e6);

        vm.recordLogs();
        vm.prank(keeper);
        (uint256 minted, uint256 distributed) = yieldManager.harvestAndDistribute(_coreSources(), _allAmounts(), 1e18);

        assertEq(minted, 1_000e18, "harvest kept");
        assertEq(distributed, 0, "no headroom left");
        uint256 harvestedEvents;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != Distributed.selector, "no-op must not emit Distributed");
            if (logs[i].topics[0] == Harvested.selector) ++harvestedEvents;
        }
        assertEq(harvestedEvents, 1, "harvest still emitted");
    }

    function test_harvestAndDistribute_emitsBufferLeftAfterHarvest() public {
        fillBuffer(100e6);
        createExcess(1_000e6);

        vm.expectEmit();
        emit Distributed(keeper, TARGET_PER_PERIOD, 1_100e18 - TARGET_PER_PERIOD);
        vm.prank(keeper);
        yieldManager.harvestAndDistribute(_coreSources(), _allAmounts(), TARGET_PER_PERIOD);
    }

    function test_harvestAndDistribute_revertIfNotKeeper() public {
        bytes32 keeperRole = yieldManager.KEEPER_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(YieldManager.AccessControlUnauthorizedAccount.selector, alice, keeperRole)
        );
        yieldManager.harvestAndDistribute(_coreSources(), _allAmounts(), 1e18);
    }

    function test_harvestAndDistribute_revertIfZeroAmount() public {
        createExcess(1_000e6);
        vm.prank(keeper);
        vm.expectRevert(YieldManager.AmountIsZero.selector);
        yieldManager.harvestAndDistribute(_coreSources(), _allAmounts(), 0);
    }

    // --- setters ---

    function test_setAbsoluteCap() public {
        vm.expectEmit();
        emit AbsoluteCapUpdated(ABSOLUTE_CAP, 20e18);
        vm.prank(admin);
        yieldManager.setAbsoluteCap(20e18);

        assertEq(yieldManager.absoluteCap(), 20e18, "cap not updated");
    }

    function test_setAbsoluteCap_revertIfZero() public {
        vm.prank(admin);
        vm.expectRevert(YieldManager.AbsoluteCapIsZero.selector);
        yieldManager.setAbsoluteCap(0);
    }

    function test_setAbsoluteCap_revertIfNotAdmin() public {
        bytes32 adminRole = yieldManager.DEFAULT_ADMIN_ROLE();
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(YieldManager.AccessControlUnauthorizedAccount.selector, keeper, adminRole)
        );
        yieldManager.setAbsoluteCap(1);
    }

    function test_setMaxApr() public {
        vm.expectEmit();
        emit MaxAprUpdated(MAX_APR_BPS, 500);
        vm.prank(admin);
        yieldManager.setMaxApr(500);

        assertEq(yieldManager.maxAprBps(), 500, "apr not updated");
        assertEq(yieldManager.maxDistribute(), 0, "no headroom above 5%");
    }

    function test_setMaxApr_atBound() public {
        uint256 bound = yieldManager.MAX_APR_BPS();
        vm.prank(admin);
        yieldManager.setMaxApr(bound);
        assertEq(yieldManager.maxAprBps(), bound, "bound accepted");
    }

    function test_setMaxApr_raiseAfterLowering() public {
        fillBuffer(1_000e6);
        vm.startPrank(admin);
        yieldManager.setMaxApr(0);
        yieldManager.setMaxApr(MAX_APR_BPS);
        vm.stopPrank();

        assertEq(yieldManager.maxDistribute(), MAX_PER_PERIOD, "headroom restored");
    }

    function test_setMaxApr_revertIfTooHigh() public {
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(YieldManager.MaxAprTooHigh.selector, 5_001, 5_000));
        yieldManager.setMaxApr(5_001);
    }

    function test_setMaxApr_revertIfNotAdmin() public {
        bytes32 adminRole = yieldManager.DEFAULT_ADMIN_ROLE();
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(YieldManager.AccessControlUnauthorizedAccount.selector, keeper, adminRole)
        );
        yieldManager.setMaxApr(500);
    }

    // --- sweep ---

    function test_sweep() public {
        MockERC20 errant = new MockERC20();
        deal(address(errant), address(yieldManager), 123e6);

        vm.expectEmit();
        emit Swept(address(errant), 123e6, alice);
        vm.prank(admin);
        yieldManager.sweep(address(errant), alice);

        assertEq(errant.balanceOf(alice), 123e6, "sweep did not transfer");
    }

    function test_sweep_buffer() public {
        fillBuffer(1_000e6);

        vm.prank(admin);
        yieldManager.sweep(address(peggedToken), address(treasury));

        assertEq(yieldManager.buffer(), 0, "buffer swept");
        assertEq(peggedToken.balanceOf(address(treasury)), 1_000e18, "buffer moved out");
    }

    function test_sweep_revertIfNotAdmin() public {
        // owner holds KEEPER + MAINTAINER but not DEFAULT_ADMIN
        vm.expectRevert(
            abi.encodeWithSelector(
                YieldManager.AccessControlUnauthorizedAccount.selector, owner, yieldManager.DEFAULT_ADMIN_ROLE()
            )
        );
        yieldManager.sweep(token, alice);
    }

    function test_sweep_revertIfReceiverIsZero() public {
        vm.prank(admin);
        vm.expectRevert(YieldManager.AddressIsZero.selector);
        yieldManager.sweep(token, address(0));
    }

    // --- views ---

    function test_amountForApr() public {
        assertEq(yieldManager.amountForApr(APR_BPS), 0, "empty buffer");
        fillBuffer(1_000e6);
        assertEq(yieldManager.amountForApr(APR_BPS), TARGET_PER_PERIOD, "10% APR on 36_500 over 7 days");
        assertEq(yieldManager.amountForApr(5_000), 350e18, "not capped by maxAprBps");
        vm.prank(admin);
        yieldManager.setAbsoluteCap(20e18);
        assertEq(yieldManager.amountForApr(APR_BPS), TARGET_PER_PERIOD, "not capped by absoluteCap");
    }

    function test_currentAprBps() public {
        assertEq(yieldManager.currentAprBps(), 0, "nothing dripping");
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);
        assertApproxEqAbs(yieldManager.currentAprBps(), APR_BPS, 1, "drips at the target");
        skip(PERIOD);
        assertEq(yieldManager.currentAprBps(), 0, "drip finished");
    }

    function test_currentAprBps_zeroWithoutShares() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);
        uint256 shares = stakingVault.balanceOf(alice);
        vm.prank(alice);
        stakingVault.requestRedeem(shares, alice);
        vm.prank(alice);
        IERC20(address(peggedToken)).safeTransfer(address(stakingVault), 1_000e18);

        assertEq(yieldManager.currentAprBps(), 0, "nobody earns without shares");
    }

    function test_harvestable() public {
        assertEq(yieldManager.harvestable(CORE), 0, "no excess initially");
        createExcess(1_000e6);
        assertEq(yieldManager.harvestable(CORE), 1_000e18, "harvestable should equal donated excess");
    }

    function test_maxDistribute() public {
        assertEq(yieldManager.maxDistribute(), 0, "empty buffer");
        fillBuffer(5e6);
        assertEq(yieldManager.maxDistribute(), 5e18, "buffer binds");
        fillBuffer(1_000e6);
        assertEq(yieldManager.maxDistribute(), MAX_PER_PERIOD, "max APR binds");
        vm.prank(admin);
        yieldManager.setAbsoluteCap(20e18);
        assertEq(yieldManager.maxDistribute(), 20e18, "absolute cap binds");
    }

    function test_name() public view {
        assertEq(yieldManager.NAME(), "VUSD-YieldManager", "name should be symbol-suffixed");
    }

    function test_treasuryAndGatewayResolution() public view {
        assertEq(address(yieldManager.treasury()), address(treasury), "treasury mismatch");
        assertEq(address(yieldManager.gateway()), address(gateway), "gateway mismatch");
    }

    function test_undistributed_zeroBeforeFirstDistribution() public view {
        assertEq(yieldManager.undistributed(), 0, "never funded");
    }

    function test_undistributed_zeroAfterPeriodFinish() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);
        skip(PERIOD + 1);
        assertEq(yieldManager.undistributed(), 0, "drip finished");
    }

    function test_undistributed_excludesPendingYield() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);
        skip(3 days);

        assertGt(distributor.pendingYield(), 0, "yield accrued");
        assertApproxEqAbs(yieldManager.undistributed(), dripLeft(), 1, "only what is still to drip");
    }

    function test_undistributed_keepsStaleCheckpointWithoutShares() public {
        fillBuffer(1_000e6);
        distributeAt(APR_BPS);
        skip(1 days);
        uint256 shares = stakingVault.balanceOf(alice);
        vm.prank(alice);
        stakingVault.requestRedeem(shares, alice);
        uint256 atExit = yieldManager.undistributed();
        skip(2 days);

        // Nothing is pulled without shares, so the distributor would roll over from its last checkpoint
        assertEq(distributor.pendingYield(), 0, "no shares, no pending");
        assertEq(yieldManager.undistributed(), atExit, "rollover measured from the exit");
    }

    function test_undistributed_keepsCheckpointWhenPullRoundsToZero() public {
        fillBuffer(1_000e6);
        // Under 1 wei per second: a 1-second pull rounds to 0 and leaves the distributor checkpoint in place
        yieldManager.distribute(600_000);
        skip(1);
        assertEq(distributor.pendingYield(), 0, "pull rounds to 0");

        uint256 rolled = yieldManager.undistributed();
        yieldManager.distribute(600_000);
        assertApproxEqAbs(dripLeft(), rolled + 600_000, 2, "distributor rolled over what the mirror predicted");
    }
}
