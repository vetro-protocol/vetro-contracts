// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IAccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/IAccessControlDefaultAdminRules.sol";
import {Treasury} from "src/Treasury.sol";
import {deployTreasury} from "test/helpers/Deploy.sol";
import {PeggedToken} from "src/PeggedToken.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {MockYieldVault} from "test/mocks/MockYieldVault.sol";
import {MockChainlinkOracle} from "test/mocks/MockChainlinkOracle.sol";
import {MockSwapper} from "test/mocks/MockSwapper.sol";
import {MockSanctionsList} from "test/mocks/MockSanctionsList.sol";

contract TreasuryTest is Test {
    using Math for uint256;

    Treasury treasury;
    PeggedToken VUSD;
    MockERC20 token;
    MockYieldVault mockVault;
    MockChainlinkOracle mockOracle;
    address owner;
    address keeper = makeAddr("keeper");
    address maintainer = makeAddr("maintainer");
    address gateway = makeAddr("gateway");
    address alice = makeAddr("alice");

    uint256 constant TOKEN_UNIT = 1e6; // 6 decimals
    uint256 constant VAULT_UNIT = 1e18; // 18 decimals

    bytes32 keeperRole;
    bytes32 ummRole;
    bytes32 defaultAdminRole;

    bytes4 constant UNAUTHORIZED_ACCOUNT_SELECTOR =
        bytes4(keccak256("AccessControlUnauthorizedAccount(address,bytes32)"));

    function setUp() public {
        owner = address(this);
        VUSD = new PeggedToken("VUSD", "VUSD", owner);
        treasury = deployTreasury(address(VUSD), owner);
        VUSD.updateTreasury(address(treasury));
        // The tests act as keeper and maintainer
        treasury.grantRole(treasury.KEEPER_ROLE(), address(this));
        treasury.grantRole(treasury.MAINTAINER_ROLE(), address(this));
        VUSD.updateGateway(gateway);
        // Mock the amoSupply() call to return 0
        vm.mockCall(gateway, abi.encodeWithSignature("amoSupply()"), abi.encode(0));

        token = new MockERC20();
        mockVault = new MockYieldVault(address(token));
        mockOracle = new MockChainlinkOracle(1e8); // $1
        // Add token to whitelist
        treasury.addToWhitelist(address(token), address(mockVault), address(mockOracle), 1 hours);
        keeperRole = treasury.KEEPER_ROLE();
        ummRole = treasury.UMM_ROLE();
        defaultAdminRole = treasury.DEFAULT_ADMIN_ROLE();
        treasury.grantRole(treasury.MAINTAINER_ROLE(), maintainer);
    }

    // --- initialize ---
    function test_initialize_success() public {
        Treasury _treasury = deployTreasury(address(VUSD), owner);
        assertEq(address(_treasury.PEGGED_TOKEN()), address(VUSD));
        assertEq(_treasury.NAME(), "VUSD-Treasury");
        assertEq(_treasury.priceTolerance(), 100);
        assertEq(_treasury.defaultAdmin(), owner);
        assertEq(_treasury.defaultAdminDelay(), 3 days);
        // The deployer gets no operational role: the admin grants every one
        assertFalse(_treasury.hasRole(keeperRole, address(this)));
        assertFalse(_treasury.hasRole(_treasury.MAINTAINER_ROLE(), address(this)));
    }

    function test_initialize_revertOnZeroPeggedToken() public {
        Treasury _implementation = new Treasury();
        vm.expectRevert(Treasury.AddressIsZero.selector);
        new ERC1967Proxy(address(_implementation), abi.encodeCall(Treasury.initialize, (address(0), owner)));
    }

    function test_initialize_revertOnZeroAdmin() public {
        Treasury _implementation = new Treasury();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, address(0))
        );
        new ERC1967Proxy(address(_implementation), abi.encodeCall(Treasury.initialize, (address(VUSD), address(0))));
    }

    function test_initialize_revertIfAlreadyInitialized() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        treasury.initialize(address(VUSD), owner);
    }

    function test_initialize_revertOnImplementation() public {
        Treasury _implementation = new Treasury();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _implementation.initialize(address(VUSD), owner);
    }

    // --- addToWhitelist ---
    function test_addToWhitelist_success() public {
        MockERC20 _token2 = new MockERC20();
        MockYieldVault _vault2 = new MockYieldVault(address(_token2));
        MockChainlinkOracle _oracle2 = new MockChainlinkOracle(1e8);
        treasury.addToWhitelist(address(_token2), address(_vault2), address(_oracle2), 1 hours);
        assertTrue(treasury.isWhitelistedToken(address(_token2)));
    }

    function test_addToWhitelist_revertOnZeroAddress() public {
        vm.expectRevert(Treasury.AddressIsZero.selector);
        treasury.addToWhitelist(address(0), address(mockVault), address(mockOracle), 1 hours);
    }

    function test_addToWhitelist_revertOnStalePeriodZero() public {
        vm.expectRevert(Treasury.InvalidStalePeriod.selector);
        treasury.addToWhitelist(address(token), address(mockVault), address(mockOracle), 0);
    }

    function test_addToWhitelist_revertIfStalePeriodExceedsMax() public {
        MockERC20 _token2 = new MockERC20();
        MockYieldVault _vault2 = new MockYieldVault(address(_token2));
        MockChainlinkOracle _oracle2 = new MockChainlinkOracle(1e8);
        vm.expectRevert(Treasury.InvalidStalePeriod.selector);
        treasury.addToWhitelist(address(_token2), address(_vault2), address(_oracle2), 72 hours + 1);
    }

    function test_addToWhitelist_acceptsMaxStalePeriod() public {
        MockERC20 _token2 = new MockERC20();
        MockYieldVault _vault2 = new MockYieldVault(address(_token2));
        MockChainlinkOracle _oracle2 = new MockChainlinkOracle(1e8);
        treasury.addToWhitelist(address(_token2), address(_vault2), address(_oracle2), 72 hours);
        assertTrue(treasury.isWhitelistedToken(address(_token2)));
    }

    function test_addToWhitelist_revertOnAssetMismatch() public {
        MockERC20 _fakeToken = new MockERC20();
        vm.expectRevert(Treasury.AssetMismatch.selector);
        treasury.addToWhitelist(address(_fakeToken), address(mockVault), address(mockOracle), 1 hours);
    }

    function test_addToWhitelist_revertOnInvalidTokenDecimals() public {
        MockERC20 _mockToken = new MockERC20();
        _mockToken.setDecimals(24);
        vm.expectRevert(abi.encodeWithSignature("InvalidTokenDecimals(uint8)", 24));
        treasury.addToWhitelist(address(_mockToken), address(mockVault), address(mockOracle), 1 hours);
    }

    function test_addToWhitelist_revertIfAlreadyWhitelisted() public {
        vm.expectRevert(Treasury.AddToListFailed.selector);
        treasury.addToWhitelist(address(token), address(mockVault), address(mockOracle), 1 hours);
    }

    function test_addToWhitelist_revertIfNotDefaultAdmin() public {
        MockERC20 _token2 = new MockERC20();
        MockYieldVault _vault2 = new MockYieldVault(address(_token2));
        MockChainlinkOracle _oracle2 = new MockChainlinkOracle(1e8);
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, alice, defaultAdminRole));
        vm.prank(alice);
        treasury.addToWhitelist(address(_token2), address(_vault2), address(_oracle2), 1 hours);
    }

    /// @notice Audit S4: Whitelist should be bounded to MAX_WHITELISTED_TOKENS.
    function test_addToWhitelist_revertIfMaxWhitelistedTokensReached() public {
        uint256 _max = treasury.MAX_WHITELISTED_TOKENS();
        // setUp already whitelisted 1 token, so add (_max - 1) more to reach the cap
        for (uint256 i = 1; i < _max; i++) {
            MockERC20 _t = new MockERC20();
            MockYieldVault _v = new MockYieldVault(address(_t));
            MockChainlinkOracle _o = new MockChainlinkOracle(1e8);
            treasury.addToWhitelist(address(_t), address(_v), address(_o), 1 hours);
        }
        // Now at the cap — the next add should revert
        MockERC20 _extra = new MockERC20();
        MockYieldVault _extraVault = new MockYieldVault(address(_extra));
        MockChainlinkOracle _extraOracle = new MockChainlinkOracle(1e8);
        vm.expectRevert(Treasury.MaxWhitelistedTokensReached.selector);
        treasury.addToWhitelist(address(_extra), address(_extraVault), address(_extraOracle), 1 hours);
    }

    function test_addToWhitelist_depositUncapped() public view {
        assertEq(treasury.depositCap(address(token)), type(uint256).max);
    }

    // --- removeFromWhitelist ---
    function test_removeFromWhitelist_success() public {
        treasury.removeFromWhitelist(address(token));
        assertFalse(treasury.isWhitelistedToken(address(token)));
    }

    function test_removeFromWhitelist_revertIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(Treasury.RemoveFromListFailed.selector);
        treasury.removeFromWhitelist(address(_token2));
    }

    function test_removeFromWhitelist_revertIfBalanceIsNotZero() public {
        uint256 _tokenAmount = 10 * TOKEN_UNIT;
        deal(address(token), address(treasury), _tokenAmount);
        vm.prank(gateway);
        treasury.deposit(address(token), _tokenAmount);
        assertTrue(mockVault.balanceOf(address(treasury)) > 0);
        vm.expectRevert(Treasury.BalanceShouldBeZero.selector);
        treasury.removeFromWhitelist(address(token));
    }

    function test_removeFromWhitelist_revertIfNotDefaultAdmin() public {
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, alice, defaultAdminRole));
        vm.prank(alice);
        treasury.removeFromWhitelist(address(token));
    }

    function test_removeFromWhitelist_clearsDepositCap() public {
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        treasury.removeFromWhitelist(address(token));
        assertEq(treasury.depositCap(address(token)), 0);
    }

    function test_removeFromWhitelist_readdedTokenIsUncapped() public {
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 100 * TOKEN_UNIT);
        // Empty the vault so the token can be removed; the idle balance may stay
        treasury.pull(address(token), 100 * TOKEN_UNIT);
        treasury.removeFromWhitelist(address(token));

        treasury.addToWhitelist(address(token), address(mockVault), address(mockOracle), 1 hours);
        assertEq(treasury.depositCap(address(token)), type(uint256).max);
        assertEq(treasury.netDeposited(address(token)), 0);
    }

    // --- seedNetDeposited ---
    function test_seedNetDeposited_countsVaultAndIdleHoldings() public {
        deal(address(token), address(treasury), 800 * TOKEN_UNIT);
        treasury.push(address(token), 600 * TOKEN_UNIT);

        vm.expectEmit(address(treasury));
        emit Treasury.SeededNetDeposited(address(token), 0, 800 * TOKEN_UNIT);
        treasury.seedNetDeposited(address(token));
        assertEq(treasury.netDeposited(address(token)), 800 * TOKEN_UNIT);
    }

    function test_seedNetDeposited_overwritesNetDeposited() public {
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 100 * TOKEN_UNIT);
        deal(address(token), address(treasury), 50 * TOKEN_UNIT);

        vm.expectEmit(address(treasury));
        emit Treasury.SeededNetDeposited(address(token), 100 * TOKEN_UNIT, 150 * TOKEN_UNIT);
        treasury.seedNetDeposited(address(token));
        assertEq(treasury.netDeposited(address(token)), 150 * TOKEN_UNIT);
    }

    function test_seedNetDeposited_capCountsSeededHoldings() public {
        deal(address(token), address(treasury), 800 * TOKEN_UNIT);
        treasury.seedNetDeposited(address(token));
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 1000 * TOKEN_UNIT);
        assertEq(treasury.maxDeposit(address(token)), 200 * TOKEN_UNIT);

        deal(address(token), address(treasury), 1001 * TOKEN_UNIT);
        vm.expectRevert(
            abi.encodeWithSelector(
                Treasury.ExceededDepositCap.selector, address(token), 1001 * TOKEN_UNIT, 1000 * TOKEN_UNIT
            )
        );
        vm.prank(gateway);
        treasury.deposit(address(token), 201 * TOKEN_UNIT);
    }

    function test_seedNetDeposited_revertIfNotDefaultAdmin() public {
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, alice, defaultAdminRole));
        vm.prank(alice);
        treasury.seedNetDeposited(address(token));
    }

    function test_seedNetDeposited_revertIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        treasury.seedNetDeposited(address(_token2));
    }

    // --- sweep ---
    function test_sweep_success() public {
        MockERC20 _other = new MockERC20();
        uint256 _tokenAmount = 100 * TOKEN_UNIT;
        deal(address(_other), address(treasury), _tokenAmount);
        treasury.sweep(address(_other), alice);
        assertEq(_other.balanceOf(alice), _tokenAmount);
    }

    function test_sweep_revertOnReservedToken() public {
        vm.expectRevert(Treasury.ReservedToken.selector);
        treasury.sweep(address(token), alice);
    }

    function test_sweep_revertOnZeroReceiver() public {
        MockERC20 _other = new MockERC20();
        vm.expectRevert(Treasury.AddressIsZero.selector);
        treasury.sweep(address(_other), address(0));
    }

    function test_sweep_revertOnVaultShareToken() public {
        vm.expectRevert(Treasury.ReservedToken.selector);
        treasury.sweep(address(mockVault), alice);
    }

    function test_sweep_revertIfNotDefaultAdmin() public {
        MockERC20 _other = new MockERC20();
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, alice, defaultAdminRole));
        vm.prank(alice);
        treasury.sweep(address(_other), alice);
    }

    // --- updateDepositCap ---
    function test_updateDepositCap_success() public {
        vm.expectEmit(address(treasury));
        emit Treasury.UpdatedDepositCap(address(token), type(uint256).max, 100 * TOKEN_UNIT);
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        assertEq(treasury.depositCap(address(token)), 100 * TOKEN_UNIT);
    }

    function test_updateDepositCap_revertIfNotMaintainer() public {
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, alice, treasury.MAINTAINER_ROLE()));
        vm.prank(alice);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
    }

    function test_updateDepositCap_revertIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        vm.prank(maintainer);
        treasury.updateDepositCap(address(_token2), 100 * TOKEN_UNIT);
    }

    // --- updateOracle ---
    function test_updateOracle_success() public {
        address _newOracle = address(new MockChainlinkOracle(2e8));
        vm.prank(maintainer);
        treasury.updateOracle(address(token), _newOracle, 2 hours);
        (, address _oracle, uint256 _stalePeriod,,,) = treasury.tokenConfig(address(token));
        assertEq(_oracle, _newOracle);
        assertEq(_stalePeriod, 2 hours);
    }

    function test_updateOracle_revertIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();
        MockChainlinkOracle _oracle2 = new MockChainlinkOracle(1e8);
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        vm.prank(maintainer);
        treasury.updateOracle(address(_token2), address(_oracle2), 1 hours);
    }

    function test_updateOracle_revertOnZeroAddress() public {
        vm.expectRevert(Treasury.AddressIsZero.selector);
        vm.prank(maintainer);
        treasury.updateOracle(address(token), address(0), 1 hours);
    }

    function test_updateOracle_revertOnStalePeriodZero() public {
        MockChainlinkOracle _newOracle = new MockChainlinkOracle(2e8);
        vm.expectRevert(Treasury.InvalidStalePeriod.selector);
        vm.prank(maintainer);
        treasury.updateOracle(address(token), address(_newOracle), 0);
    }

    /// @notice Audit: Stale period must be bounded to MAX_STALE_PERIOD (72 hours).
    function test_updateOracle_revertIfStalePeriodExceedsMax() public {
        MockChainlinkOracle _newOracle = new MockChainlinkOracle(2e8);
        // 72 hours + 1 second should revert after fix (max allowed = 72 hours)
        vm.expectRevert(Treasury.InvalidStalePeriod.selector);
        vm.prank(maintainer);
        treasury.updateOracle(address(token), address(_newOracle), 72 hours + 1);
    }

    // --- updatePegBand ---
    function test_updatePegBand_success() public {
        // priceTolerance is 100 BPS, so the band can go up to 99
        treasury.updatePegBand(address(token), 50);
        assertEq(treasury.pegBand(address(token)), 50);
    }

    function test_updatePegBand_defaultIsZero() public view {
        assertEq(treasury.pegBand(address(token)), 0);
    }

    function test_updatePegBand_emitsEvent() public {
        vm.expectEmit(true, false, false, true);
        emit Treasury.UpdatedPegBand(address(token), 0, 50);
        treasury.updatePegBand(address(token), 50);
    }

    function test_updatePegBand_revertIfNotDefaultAdmin() public {
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, maintainer, defaultAdminRole));
        vm.prank(maintainer);
        treasury.updatePegBand(address(token), 50);
    }

    function test_updatePegBand_maintainerLowers() public {
        treasury.updatePegBand(address(token), 50);
        vm.prank(maintainer);
        treasury.updatePegBand(address(token), 30);
        assertEq(treasury.pegBand(address(token)), 30);
    }

    function test_updatePegBand_revertIfMaintainerRaises() public {
        treasury.updatePegBand(address(token), 30);
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, maintainer, defaultAdminRole));
        vm.prank(maintainer);
        treasury.updatePegBand(address(token), 50);
    }

    function test_updatePegBand_revertIfLoweredByNonMaintainer() public {
        treasury.updatePegBand(address(token), 50);
        bytes32 _maintainerRole = treasury.MAINTAINER_ROLE();
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, alice, _maintainerRole));
        vm.prank(alice);
        treasury.updatePegBand(address(token), 30);

        // The admin lowers as a maintainer too: without the role it cannot
        treasury.revokeRole(_maintainerRole, address(this));
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, address(this), _maintainerRole));
        treasury.updatePegBand(address(token), 30);
    }

    function test_updatePegBand_revertIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        treasury.updatePegBand(address(_token2), 50);
    }

    function test_updatePegBand_revertIfEqualToPriceTolerance() public {
        vm.expectRevert(abi.encodeWithSelector(Treasury.InvalidPegBand.selector, 100, 100));
        treasury.updatePegBand(address(token), 100);
    }

    function test_updatePegBand_revertIfExceedsPriceTolerance() public {
        vm.expectRevert(abi.encodeWithSelector(Treasury.InvalidPegBand.selector, 200, 100));
        treasury.updatePegBand(address(token), 200);
    }

    function test_updatePegBand_zeroAllowedAtZeroPriceTolerance() public {
        treasury.updatePegBand(address(token), 50);
        treasury.updatePegBand(address(token), 0);
        vm.prank(maintainer);
        treasury.updatePriceTolerance(0);
        treasury.updatePegBand(address(token), 0);
        assertEq(treasury.pegBand(address(token)), 0);
    }

    function test_updatePegBand_clearedByRemoveFromWhitelist() public {
        treasury.updatePegBand(address(token), 50);
        treasury.removeFromWhitelist(address(token));
        assertEq(treasury.pegBand(address(token)), 0);
        treasury.addToWhitelist(address(token), address(mockVault), address(mockOracle), 1 hours);
        assertEq(treasury.pegBand(address(token)), 0);
    }

    // --- updatePriceTolerance ---
    function test_updatePriceTolerance_success() public {
        vm.prank(maintainer);
        treasury.updatePriceTolerance(500);
        assertEq(treasury.priceTolerance(), 500);
    }

    function test_updatePriceTolerance_revertIfNotAbovePegBand() public {
        treasury.updatePegBand(address(token), 50);
        vm.expectRevert(abi.encodeWithSelector(Treasury.InvalidPegBand.selector, 50, 50));
        vm.prank(maintainer);
        treasury.updatePriceTolerance(50);
        vm.expectRevert(abi.encodeWithSelector(Treasury.InvalidPegBand.selector, 50, 40));
        vm.prank(maintainer);
        treasury.updatePriceTolerance(40);

        vm.prank(maintainer);
        treasury.updatePriceTolerance(51);
        assertEq(treasury.priceTolerance(), 51);
    }

    function test_updatePriceTolerance_maintainerLowersBandFirst() public {
        treasury.updatePegBand(address(token), 50);
        vm.startPrank(maintainer);
        treasury.updatePegBand(address(token), 30);
        treasury.updatePriceTolerance(40);
        vm.stopPrank();
        assertEq(treasury.priceTolerance(), 40);
    }

    function test_updatePriceTolerance_revertIfTooHigh() public {
        uint256 _max = treasury.MAX_BPS();
        vm.expectRevert(Treasury.InvalidPriceTolerance.selector);
        vm.prank(maintainer);
        treasury.updatePriceTolerance(_max + 1);
    }

    // --- sanctions list ---
    function test_updateSanctionsList() public {
        address _list = makeAddr("list");
        vm.expectEmit(address(treasury));
        emit Treasury.UpdatedSanctionsList(address(0), _list);
        treasury.updateSanctionsList(_list);
        assertEq(treasury.sanctionsList(), _list);

        treasury.updateSanctionsList(address(0));
        assertEq(treasury.sanctionsList(), address(0));
    }

    function test_updateSanctionsList_revertIfNotAdmin() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(UNAUTHORIZED_ACCOUNT_SELECTOR, alice, defaultAdminRole));
        treasury.updateSanctionsList(alice);
    }

    function test_checkNotSanctioned_noListIsNoOp() public view {
        assertFalse(treasury.isSanctioned(alice));
        treasury.checkNotSanctioned(alice);
    }

    function test_checkNotSanctioned_followsList() public {
        MockSanctionsList _list = new MockSanctionsList();
        treasury.updateSanctionsList(address(_list));
        treasury.checkNotSanctioned(alice);

        _list.setSanctioned(alice, true);
        assertTrue(treasury.isSanctioned(alice));
        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, alice));
        treasury.checkNotSanctioned(alice);
    }

    // --- updateSwapper ---
    function test_updateSwapper_success() public {
        address _newSwapper = makeAddr("newSwapper");
        vm.prank(maintainer);
        treasury.updateSwapper(_newSwapper);
        assertEq(treasury.swapper(), _newSwapper);
    }

    function test_updateSwapper_revertOnZeroAddress() public {
        vm.expectRevert(Treasury.AddressIsZero.selector);
        vm.prank(maintainer);
        treasury.updateSwapper(address(0));
    }

    // --- deposit onlyGateway ---
    function test_deposit_onlyGateway_success() public {
        uint256 _tokenAmount = 10 * TOKEN_UNIT;
        deal(address(token), address(treasury), _tokenAmount);
        vm.prank(gateway);
        treasury.deposit(address(token), _tokenAmount);
        assertEq(mockVault.balanceOf(address(treasury)), mockVault.convertToShares(_tokenAmount));
    }

    function test_deposit_revertIfCallerIsNotGateway() public {
        vm.expectRevert(abi.encodeWithSignature("CallerIsNotAuthorized(address)", address(this)));
        treasury.deposit(address(token), 1);
    }

    function test_deposit_onlyGateway_revertIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        vm.prank(gateway);
        treasury.deposit(address(_token2), 10 * TOKEN_UNIT);
    }

    function test_deposit_onlyGateway_revertIfDepositPaused() public {
        treasury.setDepositActive(address(token), false);
        vm.expectRevert(abi.encodeWithSignature("DepositIsPaused(address)", token));
        vm.prank(gateway);
        treasury.deposit(address(token), 10 * TOKEN_UNIT);
    }

    function test_deposit_onlyGateway_revertIfVaultMintsZeroShares() public {
        uint256 _tokenAmount = 10 * TOKEN_UNIT;
        deal(address(token), address(treasury), _tokenAmount);
        vm.mockCall(address(mockVault), abi.encodeWithSelector(mockVault.deposit.selector), abi.encode(0));
        vm.expectRevert(Treasury.ZeroShares.selector);
        vm.prank(gateway);
        treasury.deposit(address(token), _tokenAmount);
    }

    function test_deposit_onlyGateway_atDepositCap() public {
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        deal(address(token), address(treasury), 60 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 60 * TOKEN_UNIT);
        deal(address(token), address(treasury), 40 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 40 * TOKEN_UNIT);
        assertEq(treasury.netDeposited(address(token)), 100 * TOKEN_UNIT);
        assertEq(treasury.maxDeposit(address(token)), 0);
    }

    function test_deposit_onlyGateway_revertIfDepositCapExceeded() public {
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        deal(address(token), address(treasury), 60 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 60 * TOKEN_UNIT);

        deal(address(token), address(treasury), 40 * TOKEN_UNIT + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                Treasury.ExceededDepositCap.selector, address(token), 100 * TOKEN_UNIT + 1, 100 * TOKEN_UNIT
            )
        );
        vm.prank(gateway);
        treasury.deposit(address(token), 40 * TOKEN_UNIT + 1);
    }

    function test_deposit_onlyGateway_holdingsDoNotCount() public {
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        // Collateral that arrived outside a deposit, like yield, takes no room
        deal(address(token), address(treasury), 500 * TOKEN_UNIT);
        assertEq(treasury.maxDeposit(address(token)), 100 * TOKEN_UNIT);

        deal(address(token), address(treasury), 600 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 100 * TOKEN_UNIT);
        assertEq(treasury.netDeposited(address(token)), 100 * TOKEN_UNIT);

        deal(address(token), address(treasury), 500 * TOKEN_UNIT + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                Treasury.ExceededDepositCap.selector, address(token), 100 * TOKEN_UNIT + 1, 100 * TOKEN_UNIT
            )
        );
        vm.prank(gateway);
        treasury.deposit(address(token), 1);
    }

    function test_deposit_onlyGateway_vaultLossOpensNoRoom() public {
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 100 * TOKEN_UNIT);

        // The vault's shares lose half their value
        uint256 _shares = mockVault.balanceOf(address(treasury));
        vm.mockCall(
            address(mockVault), abi.encodeCall(mockVault.convertToAssets, (_shares)), abi.encode(50 * TOKEN_UNIT)
        );
        assertEq(treasury.maxDeposit(address(token)), 0);

        deal(address(token), address(treasury), 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                Treasury.ExceededDepositCap.selector, address(token), 100 * TOKEN_UNIT + 1, 100 * TOKEN_UNIT
            )
        );
        vm.prank(gateway);
        treasury.deposit(address(token), 1);
    }

    // --- withdraw onlyGateway ---
    function test_withdraw_onlyGateway_idleAndVault_reducesFullAmount() public {
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 100 * TOKEN_UNIT);

        // 10 idle and 30 from the vault
        deal(address(token), address(treasury), 10 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.withdraw(address(token), 40 * TOKEN_UNIT, alice);
        assertEq(token.balanceOf(alice), 40 * TOKEN_UNIT);
        assertEq(treasury.netDeposited(address(token)), 60 * TOKEN_UNIT);
    }

    function test_withdraw_onlyGateway_reducesNetDeposited() public {
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 100 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.withdraw(address(token), 40 * TOKEN_UNIT, alice);
        assertEq(treasury.netDeposited(address(token)), 60 * TOKEN_UNIT);

        // Never below 0: collateral that arrived outside a deposit redeems too
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.withdraw(address(token), 100 * TOKEN_UNIT, alice);
        assertEq(treasury.netDeposited(address(token)), 0);
    }

    function test_withdraw_onlyGateway_withdrawFromVault() public {
        uint256 _tokenAmount = 100 * TOKEN_UNIT;
        deal(address(token), address(treasury), _tokenAmount);
        treasury.push(address(token), _tokenAmount);

        assertEq(token.balanceOf(alice), 0);
        vm.prank(gateway);
        treasury.withdraw(address(token), _tokenAmount / 2, alice);
        assertEq(token.balanceOf(alice), _tokenAmount / 2);
    }

    function test_withdraw_onlyGateway_withdrawFromTreasury() public {
        uint256 _tokenAmount = 100 * TOKEN_UNIT;
        deal(address(token), address(treasury), _tokenAmount);

        assertEq(token.balanceOf(alice), 0);
        vm.prank(gateway);
        treasury.withdraw(address(token), _tokenAmount / 2, alice);
        assertEq(token.balanceOf(alice), _tokenAmount / 2);
    }

    function test_withdraw_onlyGateway_withdrawFromTreasuryAndVault() public {
        uint256 _tokenAmount = 100 * TOKEN_UNIT;
        deal(address(token), address(treasury), _tokenAmount);
        // push half to vault and keep half in treasury
        treasury.push(address(token), _tokenAmount / 2);

        assertEq(token.balanceOf(alice), 0);
        vm.prank(gateway);
        // withdraw _tokenAmount
        treasury.withdraw(address(token), _tokenAmount, alice);
        assertEq(token.balanceOf(alice), _tokenAmount);
    }

    function test_withdraw_onlyGateway_revertIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();

        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        vm.prank(gateway);
        treasury.withdraw(address(_token2), 10 * TOKEN_UNIT, alice);
    }

    function test_withdraw_onlyGateway_revertIfWithdrawPaused() public {
        treasury.setWithdrawActive(address(token), false);
        vm.expectRevert(abi.encodeWithSignature("WithdrawIsPaused(address)", token));
        vm.prank(gateway);
        treasury.withdraw(address(token), 10 * TOKEN_UNIT, alice);
    }

    function test_withdraw_onlyGateway_revertIfReceiverIsTreasuryOrVault() public {
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 100 * TOKEN_UNIT);

        vm.expectRevert(abi.encodeWithSelector(Treasury.InvalidReceiver.selector, address(treasury)));
        vm.prank(gateway);
        treasury.withdraw(address(token), 10 * TOKEN_UNIT, address(treasury));

        vm.expectRevert(abi.encodeWithSelector(Treasury.InvalidReceiver.selector, address(mockVault)));
        vm.prank(gateway);
        treasury.withdraw(address(token), 10 * TOKEN_UNIT, address(mockVault));
    }

    // --- push ---
    function test_push_onlyKeeper_success() public {
        uint256 _tokenAmount = 100 * TOKEN_UNIT;
        treasury.grantRole(keeperRole, keeper);
        deal(address(token), address(treasury), _tokenAmount);
        treasury.push(address(token), _tokenAmount);
        assertEq(mockVault.balanceOf(address(treasury)), _tokenAmount * VAULT_UNIT / TOKEN_UNIT);
    }

    function test_push_onlyKeeper_maxAmountDepositsAllBalance() public {
        uint256 _tokenAmount = 123 * TOKEN_UNIT;
        deal(address(token), address(treasury), _tokenAmount);
        treasury.grantRole(keeperRole, keeper);
        vm.prank(keeper);
        treasury.push(address(token), type(uint256).max);
        assertEq(mockVault.balanceOf(address(treasury)), _tokenAmount * VAULT_UNIT / TOKEN_UNIT);
        assertEq(token.balanceOf(address(treasury)), 0);
    }

    function test_push_onlyKeeper_revertIfNotWhitelisted() public {
        treasury.grantRole(keeperRole, keeper);
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        vm.prank(keeper);
        treasury.push(address(_token2), 10 * TOKEN_UNIT);
    }

    function test_push_onlyKeeper_revertIfVaultMintsZeroShares() public {
        uint256 _tokenAmount = 10 * TOKEN_UNIT;
        treasury.grantRole(keeperRole, keeper);
        deal(address(token), address(treasury), _tokenAmount);
        vm.mockCall(address(mockVault), abi.encodeWithSelector(mockVault.deposit.selector), abi.encode(0));
        vm.expectRevert(Treasury.ZeroShares.selector);
        vm.prank(keeper);
        treasury.push(address(token), _tokenAmount);
    }

    function test_onlyKeeper_revertIfCallerIsNotKeeper() public {
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, keeperRole));
        vm.prank(alice);
        treasury.push(address(token), 1);
    }

    // --- pull ---
    function test_pull_onlyKeeper_success() public {
        uint256 _tokenAmount = 100 * TOKEN_UNIT;
        treasury.grantRole(keeperRole, keeper);
        deal(address(token), address(treasury), _tokenAmount);
        treasury.push(address(token), _tokenAmount);
        assertEq(token.balanceOf(address(treasury)), 0);
        vm.prank(keeper);
        // pull half of the amount
        treasury.pull(address(token), _tokenAmount / 2);
        assertEq(token.balanceOf(address(treasury)), _tokenAmount / 2);
    }

    function test_pull_onlyKeeper_revertIfNotWhitelisted() public {
        treasury.grantRole(keeperRole, keeper);
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        vm.prank(keeper);
        treasury.pull(address(_token2), 10 * TOKEN_UNIT);
    }

    // --- setDepositActive ---
    function test_setDepositActive_onlyKeeper_success() public {
        treasury.grantRole(keeperRole, keeper);
        (,,, bool depositActiveBefore,,) = treasury.tokenConfig(address(token));
        assertTrue(depositActiveBefore, "Deposit should be active initially");

        vm.prank(keeper);
        treasury.setDepositActive(address(token), false);
        (,,, bool depositActiveAfter,,) = treasury.tokenConfig(address(token));
        assertFalse(depositActiveAfter, "Deposit should be inactive after setting false");
    }

    function test_setDepositActive_idempotent() public {
        treasury.grantRole(keeperRole, keeper);
        // Setting to same value should not change state
        vm.prank(keeper);
        treasury.setDepositActive(address(token), true);
        (,,, bool depositActive,,) = treasury.tokenConfig(address(token));
        assertTrue(depositActive, "Deposit should still be active");
    }

    function test_setDepositActive_onlyKeeper_revertIfNotWhitelisted() public {
        treasury.grantRole(keeperRole, keeper);
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        vm.prank(keeper);
        treasury.setDepositActive(address(_token2), false);
    }

    // --- setWithdrawActive ---
    function test_setWithdrawActive_onlyKeeper_success() public {
        treasury.grantRole(keeperRole, keeper);
        (,,,, bool withdrawActiveBefore,) = treasury.tokenConfig(address(token));
        assertTrue(withdrawActiveBefore, "Withdraw should be active initially");

        vm.prank(keeper);
        treasury.setWithdrawActive(address(token), false);
        (,,,, bool withdrawActiveAfter,) = treasury.tokenConfig(address(token));
        assertFalse(withdrawActiveAfter, "Withdraw should be inactive after setting false");
    }

    function test_setWithdrawActive_idempotent() public {
        treasury.grantRole(keeperRole, keeper);
        // Setting to same value should not change state
        vm.prank(keeper);
        treasury.setWithdrawActive(address(token), true);
        (,,,, bool withdrawActive,) = treasury.tokenConfig(address(token));
        assertTrue(withdrawActive, "Withdraw should still be active");
    }

    function test_setWithdrawActive_onlyKeeper_revertIfNotWhitelisted() public {
        treasury.grantRole(keeperRole, keeper);
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        vm.prank(keeper);
        treasury.setWithdrawActive(address(_token2), false);
    }

    // --- swap ---

    /// @notice Audit S6: Treasury.swap() should validate swapper is set
    function test_swap_revertIfSwapperNotSet() public {
        MockERC20 _other = new MockERC20();
        uint256 _amountIn = 100 * TOKEN_UNIT;
        deal(address(_other), address(treasury), _amountIn);
        treasury.grantRole(keeperRole, keeper);
        vm.expectRevert(Treasury.SwapperNotSet.selector);
        vm.prank(keeper);
        treasury.swap(address(_other), address(token), _amountIn, 1);
    }

    function test_swap_onlyKeeper_success() public {
        address _swapper = address(new MockSwapper());
        treasury.updateSwapper(_swapper);
        deal(address(token), _swapper, 10000 * TOKEN_UNIT);

        MockERC20 _other = new MockERC20();
        uint256 _amountIn = 100 * TOKEN_UNIT;
        deal(address(_other), address(treasury), _amountIn);

        assertEq(token.balanceOf(address(treasury)), 0);
        uint256 _minAmountOut = 500 * TOKEN_UNIT;
        treasury.grantRole(keeperRole, keeper);
        vm.prank(keeper);
        treasury.swap(address(_other), address(token), _amountIn, _minAmountOut);

        assertGt(token.balanceOf(address(treasury)), _minAmountOut);
    }

    function test_swap_onlyKeeper_revertIfReservedToken() public {
        vm.prank(maintainer);
        treasury.updateSwapper(makeAddr("swapper"));
        treasury.grantRole(keeperRole, keeper);
        vm.expectRevert(Treasury.ReservedToken.selector);
        vm.prank(keeper);
        treasury.swap(address(token), address(token), 10 * TOKEN_UNIT, 1);
    }

    function test_swap_onlyKeeper_revertOnVaultShareToken() public {
        vm.prank(maintainer);
        treasury.updateSwapper(makeAddr("swapper"));
        treasury.grantRole(keeperRole, keeper);
        vm.expectRevert(Treasury.ReservedToken.selector);
        vm.prank(keeper);
        treasury.swap(address(mockVault), address(token), 1, 1);
    }

    // --- getters ---
    function test_getPrice_success() public view {
        (uint256 _latest, uint256 _unitPrice) = treasury.getPrice(address(token));
        assertEq(_latest, 1e8);
        assertEq(_unitPrice, 1e8);
    }

    function test_getPrice_revertIfStale() public {
        vm.warp(2 hours);
        vm.expectRevert(abi.encodeWithSelector(Treasury.StalePrice.selector, address(mockOracle)));
        treasury.getPrice(address(token));
    }

    function test_getPrice_revertIfFutureDated() public {
        mockOracle.setUpdatedAt(block.timestamp + 1);
        vm.expectRevert(abi.encodeWithSelector(Treasury.StalePrice.selector, address(mockOracle)));
        treasury.getPrice(address(token));
    }

    function test_getPrice_revertIfZeroPrice() public {
        mockOracle.updatePrice(0);
        vm.expectRevert(Treasury.InvalidOraclePrice.selector);
        treasury.getPrice(address(token));
    }

    function test_getPrice_revertIfNegativePrice() public {
        mockOracle.updatePrice(-1e8);
        vm.expectRevert(Treasury.InvalidOraclePrice.selector);
        treasury.getPrice(address(token));
    }

    function test_getPrice_revertIfOutOfTolerance() public {
        mockOracle.updatePrice(2e8); // $2
        vm.expectRevert(abi.encodeWithSignature("PriceExceedTolerance(uint256,uint256,uint256)", 2e8, 1.01e8, 0.99e8));
        treasury.getPrice(address(token));
    }

    function test_getPrice_revertIfUnsupportedToken() public {
        address _token2 = address(new MockERC20());
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        treasury.getPrice(_token2);
    }

    function test_getPrice_wbtcLikeCollateral_success() public {
        MockERC20 _wbtc = new MockERC20();
        _wbtc.setDecimals(8);
        MockYieldVault _wbtcVault = new MockYieldVault(address(_wbtc));
        MockChainlinkOracle _wbtcBtcOracle = new MockChainlinkOracle(1e8);

        treasury.addToWhitelist(address(_wbtc), address(_wbtcVault), address(_wbtcBtcOracle), 1 hours);

        (uint256 _latest, uint256 _unitPrice) = treasury.getPrice(address(_wbtc));
        assertEq(_latest, 1e8);
        assertEq(_unitPrice, 1e8);
    }

    function test_getPrice_hemiBtcLikeCollateral_revertIfNotNearParity() public {
        MockERC20 _hemiBtc = new MockERC20();
        _hemiBtc.setDecimals(8);
        MockYieldVault _hemiBtcVault = new MockYieldVault(address(_hemiBtc));
        MockChainlinkOracle _hemiBtcBtcOracle = new MockChainlinkOracle(0.97e8);

        treasury.addToWhitelist(address(_hemiBtc), address(_hemiBtcVault), address(_hemiBtcBtcOracle), 1 hours);

        vm.expectRevert(
            abi.encodeWithSignature("PriceExceedTolerance(uint256,uint256,uint256)", 0.97e8, 1.01e8, 0.99e8)
        );
        treasury.getPrice(address(_hemiBtc));
    }

    function test_getPrice_hemiBtcLikeCollateral_withinTolerance_success() public {
        MockERC20 _hemiBtc = new MockERC20();
        _hemiBtc.setDecimals(8);
        MockYieldVault _hemiBtcVault = new MockYieldVault(address(_hemiBtc));
        MockChainlinkOracle _hemiBtcBtcOracle = new MockChainlinkOracle(0.995e8);

        treasury.addToWhitelist(address(_hemiBtc), address(_hemiBtcVault), address(_hemiBtcBtcOracle), 1 hours);

        (uint256 _latest, uint256 _unitPrice) = treasury.getPrice(address(_hemiBtc));
        assertEq(_latest, 0.995e8);
        assertEq(_unitPrice, 1e8);
    }

    function test_isWhitelistedToken() public view {
        assertTrue(treasury.isWhitelistedToken(address(token)));
    }

    function test_whitelistedTokens() public view {
        address[] memory _tokens = treasury.whitelistedTokens();
        assertTrue(_tokens.length > 0);
    }

    function test_gateway_returnsPeggedTokenGateway() public view {
        assertEq(treasury.gateway(), gateway);
    }

    function test_owner_returnsPeggedTokenOwner() public view {
        assertEq(treasury.owner(), owner);
    }

    function test_withdrawable() public {
        uint256 _tokenAmount = 100 * TOKEN_UNIT;
        treasury.grantRole(keeperRole, keeper);
        deal(address(token), address(treasury), _tokenAmount);
        vm.prank(keeper);
        // push half amount
        treasury.push(address(token), 50 * TOKEN_UNIT);

        uint256 _withdrawable = treasury.withdrawable(address(token));
        // withdrawable should include token balance in treasury and vault
        assertEq(_withdrawable, _tokenAmount);
    }

    function test_withdrawable_returnZeroIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();
        assertEq(treasury.withdrawable(address(_token2)), 0);
    }

    function test_getMintPrice_parFromPegFloorUp() public {
        treasury.updatePegBand(address(token), 50);
        // Peg floor is 0.995
        mockOracle.updatePrice(0.995e8);
        (uint256 _price, uint256 _unitPrice) = treasury.getMintPrice(address(token));
        assertEq(_price, 1e8);
        assertEq(_unitPrice, 1e8);
        mockOracle.updatePrice(1.005e8);
        (_price,) = treasury.getMintPrice(address(token));
        assertEq(_price, 1e8);
    }

    function test_getMintPrice_oracleBelowPegFloor() public {
        treasury.updatePegBand(address(token), 50);
        mockOracle.updatePrice(0.9949e8);
        (uint256 _price,) = treasury.getMintPrice(address(token));
        assertEq(_price, 0.9949e8);
    }

    function test_getMintPrice_revertIfUnsupportedToken() public {
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        treasury.getMintPrice(address(_token2));
    }

    function test_getRedeemPrice_parUpToPegCeiling() public {
        treasury.updatePegBand(address(token), 50);
        // Peg ceiling is 1.005
        mockOracle.updatePrice(1.005e8);
        (uint256 _price, uint256 _unitPrice) = treasury.getRedeemPrice(address(token));
        assertEq(_price, 1e8);
        assertEq(_unitPrice, 1e8);
        mockOracle.updatePrice(0.995e8);
        (_price,) = treasury.getRedeemPrice(address(token));
        assertEq(_price, 1e8);
    }

    function test_getRedeemPrice_oracleAbovePegCeiling() public {
        treasury.updatePegBand(address(token), 50);
        mockOracle.updatePrice(1.0051e8);
        (uint256 _price,) = treasury.getRedeemPrice(address(token));
        assertEq(_price, 1.0051e8);
    }

    function test_getRedeemPrice_revertIfUnsupportedToken() public {
        MockERC20 _token2 = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", _token2));
        treasury.getRedeemPrice(address(_token2));
    }

    // --- maxDeposit ---
    function test_maxDeposit() public {
        assertEq(treasury.maxDeposit(address(token)), type(uint256).max);

        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        deal(address(token), address(treasury), 30 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 30 * TOKEN_UNIT);
        assertEq(treasury.maxDeposit(address(token)), 70 * TOKEN_UNIT);
    }

    function test_maxDeposit_returnZeroIfDepositPaused() public {
        treasury.setDepositActive(address(token), false);
        assertEq(treasury.maxDeposit(address(token)), 0);
    }

    function test_maxDeposit_returnZeroIfNotWhitelisted() public {
        MockERC20 _token2 = new MockERC20();
        assertEq(treasury.maxDeposit(address(_token2)), 0);
    }

    function test_maxDeposit_boundedByVault() public {
        vm.prank(maintainer);
        treasury.updateDepositCap(address(token), 100 * TOKEN_UNIT);
        vm.mockCall(
            address(mockVault), abi.encodeCall(mockVault.maxDeposit, (address(treasury))), abi.encode(5 * TOKEN_UNIT)
        );
        assertEq(treasury.maxDeposit(address(token)), 5 * TOKEN_UNIT);

        // A paused or shut-down vault takes nothing
        vm.mockCall(address(mockVault), abi.encodeCall(mockVault.maxDeposit, (address(treasury))), abi.encode(0));
        assertEq(treasury.maxDeposit(address(token)), 0);
    }

    // --- reserve ---
    function test_reserve_tokenInTreasury() public {
        uint256 _tokenAmount = 100 * TOKEN_UNIT; // 100 tokens
        deal(address(token), address(treasury), _tokenAmount);
        // Expected reserve should be 100 * 1e18, as the price is $1.
        assertEq(treasury.reserve(), 100e18);
    }

    function test_reserve_tokenInVault() public {
        uint256 _tokenAmount = 100 * TOKEN_UNIT; // 100 tokens
        deal(address(token), address(treasury), _tokenAmount);

        vm.prank(gateway);
        treasury.deposit(address(token), _tokenAmount);
        // Expected reserve should be 100 * 1e18, as the price is $1.
        assertEq(treasury.reserve(), 100e18);
    }

    function test_reserve_withMultipleTokens() public {
        uint256 _token1Amount = 100 * TOKEN_UNIT; // 100 tokens
        deal(address(token), address(treasury), _token1Amount);
        uint256 _expectedReserve1 = (_token1Amount * 1e18) / TOKEN_UNIT;

        // 2. Whitelist a new token with 18 decimals
        MockERC20 _token2 = new MockERC20();
        _token2.setDecimals(18);
        MockYieldVault _vault2 = new MockYieldVault(address(_token2));
        MockChainlinkOracle _oracle2 = new MockChainlinkOracle(1e8); // $1
        treasury.addToWhitelist(address(_token2), address(_vault2), address(_oracle2), 1 hours);

        uint256 _token2Amount = 50e18; // 50 tokens
        deal(address(_token2), address(treasury), _token2Amount);
        uint256 _expectedReserve2 = 50e18;

        assertEq(treasury.reserve(), _expectedReserve1 + _expectedReserve2);
    }

    function test_reserve_priceAbovePar_valuedAtPar() public {
        mockOracle.updatePrice(1.01e8);

        uint256 _tokenAmount = 100 * TOKEN_UNIT; // 100 tokens
        deal(address(token), address(treasury), _tokenAmount);

        // Gateway never credits more than par, so neither does the reserve.
        assertEq(treasury.reserve(), 100e18);
    }

    function test_reserve_priceBelowPar_usesOraclePrice() public {
        mockOracle.updatePrice(0.99e8);

        uint256 _tokenAmount = 100 * TOKEN_UNIT; // 100 tokens
        deal(address(token), address(treasury), _tokenAmount);

        assertEq(treasury.reserve(), 99e18);
    }

    function test_reserve_aboveParTokenDoesNotOffsetBelowParToken() public {
        mockOracle.updatePrice(1.01e8);
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);

        MockERC20 _token2 = new MockERC20();
        _token2.setDecimals(18);
        MockYieldVault _vault2 = new MockYieldVault(address(_token2));
        MockChainlinkOracle _oracle2 = new MockChainlinkOracle(0.99e8);
        treasury.addToWhitelist(address(_token2), address(_vault2), address(_oracle2), 1 hours);
        deal(address(_token2), address(treasury), 100e18);

        assertEq(treasury.reserve(), 100e18 + 99e18);
    }

    function testFuzz_reserve_neverExceedsParValue(uint256 price_, uint256 amount_) public {
        price_ = bound(price_, 0.99e8, 1.01e8);
        amount_ = bound(amount_, 0, 1e15 * TOKEN_UNIT);
        mockOracle.updatePrice(int256(price_));
        deal(address(token), address(treasury), amount_);

        uint256 _parValue = amount_ * 1e12;
        assertLe(treasury.reserve(), _parValue);
        if (price_ >= 1e8) assertEq(treasury.reserve(), _parValue);
    }

    function test_reserve_btcLikeCollateral_withinTolerance_usesOracleRatio() public {
        MockERC20 _wbtc = new MockERC20();
        _wbtc.setDecimals(8);
        MockYieldVault _wbtcVault = new MockYieldVault(address(_wbtc));
        MockChainlinkOracle _wbtcBtcOracle = new MockChainlinkOracle(0.995e8);

        treasury.addToWhitelist(address(_wbtc), address(_wbtcVault), address(_wbtcBtcOracle), 1 hours);

        uint256 _amount = 2e8; // 2 WBTC
        deal(address(_wbtc), address(treasury), _amount);

        uint256 _reserveInTokenDecimals = _amount.mulDiv(0.995e8, 1e8);
        uint256 _expectedReserve = _reserveInTokenDecimals * 1e10; // normalize 8 decimals to 18
        assertEq(treasury.reserve(), _expectedReserve);
    }

    function test_reserve_isZero_whenNoTokens() public view {
        assertEq(treasury.reserve(), 0);
    }

    function test_reserve_priceBelowTolerance_usesOraclePrice() public {
        mockOracle.updatePrice(0.97e8);
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);

        assertEq(treasury.reserve(), 97e18);
    }

    function test_reserve_priceAboveTolerance_valuedAtPar() public {
        mockOracle.updatePrice(2e8);
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);

        assertEq(treasury.reserve(), 100e18);
    }

    function test_reserve_revertIfStalePrice() public {
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);
        vm.warp(block.timestamp + 1 hours);

        vm.expectRevert(abi.encodeWithSelector(Treasury.StalePrice.selector, address(mockOracle)));
        treasury.reserve();
    }

    function test_reserve_revertIfZeroPrice() public {
        mockOracle.updatePrice(0);
        deal(address(token), address(treasury), 100 * TOKEN_UNIT);

        vm.expectRevert(Treasury.InvalidOraclePrice.selector);
        treasury.reserve();
    }

    // --- harvest ---
    function test_harvest() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);

        // Mint 800 PeggedToken
        vm.prank(gateway);
        VUSD.mint(alice, 800e18);
        // Add 1000 tokens for treasury to create excess of 200 tokens
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);

        vm.prank(umm);
        treasury.harvest(address(token), umm);

        assertEq(token.balanceOf(umm), 200 * TOKEN_UNIT);
        assertEq(token.balanceOf(address(treasury)), 800 * TOKEN_UNIT);
    }

    function test_harvest_withVaultBalance() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);

        // Mint 600 PeggedToken
        vm.prank(gateway);
        VUSD.mint(alice, 600e18);
        // Add 1000 tokens in treasury creating excess of 400.
        uint256 tokenAmount = 1000 * TOKEN_UNIT;
        deal(address(token), address(treasury), tokenAmount);
        // Push 900 tokens into the vault and keep 100 in treasury
        treasury.push(address(token), tokenAmount - (100 * TOKEN_UNIT));

        vm.prank(umm);
        treasury.harvest(address(token), umm);

        assertEq(token.balanceOf(umm), 400 * TOKEN_UNIT);
        assertEq(token.balanceOf(address(treasury)), 0);
        assertEq(token.balanceOf(address(mockVault)), 600 * TOKEN_UNIT);
        assertEq(treasury.withdrawable(address(token)), 600 * TOKEN_UNIT);
    }

    function test_harvest_maxAmount() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);
        vm.prank(gateway);
        VUSD.mint(alice, 600e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);
        // 100 in treasury, 900 in vault: the limit applies across both legs
        treasury.push(address(token), 900 * TOKEN_UNIT);

        vm.expectEmit(address(treasury));
        emit Treasury.ExcessWithdrawn(address(token), 250 * TOKEN_UNIT);
        vm.prank(umm);
        assertEq(treasury.harvest(address(token), umm, 250 * TOKEN_UNIT), 250 * TOKEN_UNIT);

        assertEq(token.balanceOf(umm), 250 * TOKEN_UNIT);
        assertEq(token.balanceOf(address(mockVault)), 750 * TOKEN_UNIT);
    }

    function test_harvest_illiquidVault_keeperSized() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);
        vm.prank(gateway);
        VUSD.mint(alice, 600e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);
        treasury.push(address(token), 900 * TOKEN_UNIT);
        // The vault books 900 but can release only 200, so maxWithdraw overstates liquidity
        deal(address(token), address(mockVault), 200 * TOKEN_UNIT);
        assertEq(treasury.withdrawable(address(token)), 1000 * TOKEN_UNIT, "100 idle + 900 booked");

        vm.prank(umm);
        vm.expectRevert("Insufficient assets");
        treasury.harvest(address(token), umm);

        // Keeper sizes the harvest to 100 idle + 200 liquid in the vault
        vm.prank(umm);
        assertEq(treasury.harvest(address(token), umm, 300 * TOKEN_UNIT), 300 * TOKEN_UNIT);
        assertEq(token.balanceOf(umm), 300 * TOKEN_UNIT);
        assertEq(token.balanceOf(address(mockVault)), 0);
    }

    function test_harvest_maxAmountAboveExcess() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);
        vm.prank(gateway);
        VUSD.mint(alice, 800e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);

        vm.prank(umm);
        assertEq(treasury.harvest(address(token), umm, 500 * TOKEN_UNIT), 200 * TOKEN_UNIT);
    }

    function test_harvest_zeroMaxAmount() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);
        vm.prank(gateway);
        VUSD.mint(alice, 800e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);

        vm.recordLogs();
        vm.prank(umm);
        assertEq(treasury.harvest(address(token), umm, 0), 0);
        assertEq(vm.getRecordedLogs().length, 0, "no-op harvest must not emit");
        assertEq(token.balanceOf(address(treasury)), 1000 * TOKEN_UNIT);
    }

    function test_harvest_maxAmount_revertIfNotUMM() public {
        vm.expectRevert(
            abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, treasury.UMM_ROLE())
        );
        vm.prank(alice);
        treasury.harvest(address(token), alice, 1);
    }

    function test_harvest_keepsNetDeposited() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);
        vm.prank(gateway);
        treasury.deposit(address(token), 1000 * TOKEN_UNIT);
        vm.prank(gateway);
        VUSD.mint(alice, 800e18);

        vm.prank(umm);
        assertEq(treasury.harvest(address(token), umm), 200 * TOKEN_UNIT);
        assertEq(treasury.netDeposited(address(token)), 1000 * TOKEN_UNIT);
    }

    function test_harvest_noExcess() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);

        // No excess tokens
        vm.prank(gateway);
        VUSD.mint(owner, 1000e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);

        uint256 balanceBefore = token.balanceOf(address(treasury));

        vm.prank(umm);
        treasury.harvest(address(token), umm);

        // No tokens should be withdrawn
        assertEq(token.balanceOf(umm), 0);
        assertEq(token.balanceOf(address(treasury)), balanceBefore);
    }

    function test_harvest_withPriceChange() public {
        treasury.grantRole(ummRole, alice);

        // Mint 900 PeggedToken
        vm.prank(gateway);
        VUSD.mint(alice, 900e18);
        // Set collateral price to $0.9
        mockOracle.updatePrice(0.9e8);
        treasury.updatePriceTolerance(1000);
        // Add 1000 tokens to the treasury, creating no excess due to price
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);

        // Alice has UMM_ROLE
        vm.prank(alice);
        treasury.harvest(address(token), alice);

        assertEq(token.balanceOf(alice), 0);
    }

    function test_harvest_priceAbovePar_noExcessWithoutYield() public {
        treasury.grantRole(ummRole, alice);

        vm.prank(gateway);
        VUSD.mint(alice, 1000e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);
        mockOracle.updatePrice(1.005e8);

        vm.prank(alice);
        uint256 _harvested = treasury.harvest(address(token), alice);

        assertEq(_harvested, 0);
        assertEq(token.balanceOf(address(treasury)), 1000 * TOKEN_UNIT);
    }

    function test_harvest_priceAbovePar_withdrawsOnlyRealExcess() public {
        treasury.grantRole(ummRole, alice);

        // 200 tokens of real excess over the backed supply
        vm.prank(gateway);
        VUSD.mint(alice, 800e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);
        mockOracle.updatePrice(1.005e8);

        vm.prank(alice);
        uint256 _harvested = treasury.harvest(address(token), alice);

        // Converted at the par-capped price, the harvest releases exactly the real 200 tokens
        assertEq(_harvested, 200 * TOKEN_UNIT);
        assertEq(treasury.reserve(), VUSD.totalSupply(), "reserve should land on backed supply");
    }

    function test_harvest_otherTokenOutOfTolerance_withdrawsExcessNetOfDiscount() public {
        treasury.grantRole(ummRole, alice);

        // 200 tokens of real excess in `token`
        vm.prank(gateway);
        VUSD.mint(alice, 800e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);

        // A second token minted at par, now 2% below it, beyond the 1% tolerance
        MockERC20 _token2 = new MockERC20();
        _token2.setDecimals(18);
        MockYieldVault _vault2 = new MockYieldVault(address(_token2));
        MockChainlinkOracle _oracle2 = new MockChainlinkOracle(0.98e8);
        treasury.addToWhitelist(address(_token2), address(_vault2), address(_oracle2), 1 hours);
        deal(address(_token2), address(treasury), 100e18);
        vm.prank(gateway);
        VUSD.mint(alice, 100e18);

        // Reserve is 1000 + 98 against 900 backed, so the second token's discount comes out of the excess
        vm.prank(alice);
        assertEq(treasury.harvest(address(token), alice), 198 * TOKEN_UNIT);
        assertEq(treasury.reserve(), VUSD.totalSupply(), "reserve should land on backed supply");
    }

    function test_harvest_revertIfHarvestedTokenOutOfTolerance() public {
        treasury.grantRole(ummRole, alice);

        vm.prank(gateway);
        VUSD.mint(alice, 800e18);
        deal(address(token), address(treasury), 1000 * TOKEN_UNIT);
        mockOracle.updatePrice(0.98e8);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Treasury.PriceExceedTolerance.selector, 0.98e8, 1.01e8, 0.99e8));
        treasury.harvest(address(token), alice);
    }

    function test_harvest_btcLikeCollateral_withinTolerance_withdrawsExpectedExcess() public {
        address umm = makeAddr("UMM");
        treasury.grantRole(ummRole, umm);

        MockERC20 _wbtc = new MockERC20();
        _wbtc.setDecimals(8);
        MockYieldVault _wbtcVault = new MockYieldVault(address(_wbtc));
        MockChainlinkOracle _wbtcBtcOracle = new MockChainlinkOracle(0.995e8);

        treasury.addToWhitelist(address(_wbtc), address(_wbtcVault), address(_wbtcBtcOracle), 1 hours);

        uint256 _wbtcAmount = 2e8; // 2 WBTC in treasury
        deal(address(_wbtc), address(treasury), _wbtcAmount);

        // Backed supply is 1.5e18, reserve is 1.99e18 -> excess is 0.49e18.
        vm.prank(gateway);
        VUSD.mint(alice, 1.5e18);

        uint256 _expectedExcessInPegUnits = 1.99e18 - 1.5e18;
        uint256 _expectedHarvest = _expectedExcessInPegUnits.mulDiv(1e8, 0.995e8) / 1e10;

        vm.prank(umm);
        uint256 _harvested = treasury.harvest(address(_wbtc), umm);

        assertEq(_harvested, _expectedHarvest);
        assertEq(_wbtc.balanceOf(umm), _expectedHarvest);
        assertEq(_wbtc.balanceOf(address(treasury)), _wbtcAmount - _expectedHarvest);
    }

    function test_harvest_revertIfNotUMM() public {
        vm.expectRevert(
            abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", alice, treasury.UMM_ROLE())
        );
        vm.prank(alice);
        treasury.harvest(address(token), alice);
    }

    function test_harvest_revertIfNotWhitelisted() public {
        treasury.grantRole(ummRole, alice);

        MockERC20 invalidToken = new MockERC20();
        vm.expectRevert(abi.encodeWithSignature("UnsupportedToken(address)", address(invalidToken)));
        vm.prank(alice);
        treasury.harvest(address(invalidToken), alice);
    }

    function test_harvest_revertIfReceiverIsZero() public {
        treasury.grantRole(ummRole, alice);

        vm.expectRevert(Treasury.AddressIsZero.selector);
        vm.prank(alice);
        treasury.harvest(address(token), address(0));
    }

    function test_harvest_revertIfReceiverSanctioned() public {
        address _receiver = makeAddr("receiver");
        treasury.grantRole(ummRole, alice);
        MockSanctionsList _list = new MockSanctionsList();
        treasury.updateSanctionsList(address(_list));
        _list.setSanctioned(_receiver, true);

        vm.expectRevert(abi.encodeWithSelector(Treasury.Sanctioned.selector, _receiver));
        vm.prank(alice);
        treasury.harvest(address(token), _receiver);
    }

    function test_harvest_revertIfReceiverIsTreasuryOrVault() public {
        treasury.grantRole(ummRole, alice);

        vm.expectRevert(abi.encodeWithSelector(Treasury.InvalidReceiver.selector, address(treasury)));
        vm.prank(alice);
        treasury.harvest(address(token), address(treasury));

        vm.expectRevert(abi.encodeWithSelector(Treasury.InvalidReceiver.selector, address(mockVault)));
        vm.prank(alice);
        treasury.harvest(address(token), address(mockVault));
    }
}
