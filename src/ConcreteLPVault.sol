// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {
    AccessManagedUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/manager/AccessManagedUpgradeable.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {ConcreteSpoke} from "./ConcreteSpoke.sol";
import {IConcreteLPVault} from "./interfaces/IConcreteLPVault.sol";
import {IGateway} from "./interfaces/IGateway.sol";
import {ITreasury} from "./interfaces/ITreasury.sol";

/**
 * @title ConcreteLPVault (CsVUSD) - whitelisted Concrete LPs' pooled position, 1 ctDefiUSDT per share
 * @notice ERC-4626 over ctDefiUSDT. A deposit stakes the ctDefiUSDT through the Concrete spoke (`mintAndStake`) and
 * the vault holds the sVUSD it receives. A redeem unstakes just enough sVUSD through the spoke (`unstakeAndRedeem`)
 * and pays ctDefiUSDT straight to the receiver.
 *
 * SHARE VALUE
 * @dev One share is one ctDefiUSDT: a deposit mints one share per ctDefiUSDT the sVUSD received redeems back to, and
 * `redeem`/`withdraw` pay one ctDefiUSDT per share. The sVUSD the vault holds drifts from what that needs each week
 * (sVUSD's rate against ctDefiUSDT's). Vetro squares it up:
 * - short (ctDefiUSDT earned more): Vetro stakes sVUSD to the vault ahead of time, keeping about a week's gap above
 *   what the shares need. `shortfallSVusd` is what is missing now.
 * - extra (sVUSD earned more): `harvestExtraAssets` unstakes up to a given amount of the sVUSD above what the shares
 *   need, so Vetro keeps its buffer and sweeps the rest, and sends the VUSD to Vetro's treasury (`vetroTreasury`).
 *   The VUSD is not burned: it is core yield the shared drip paid the vault, and the treasury drips it again with
 *   the next week's core and spoke harvest. Concrete LPs get ctDefiUSDT's yield, core stakers keep theirs.
 * Weekly, with the drip sized so core stakers earn the core rate (core weekly yield x total sVUSD / core sVUSD), the
 * gap is about (ctDefiUSDT APR - core APR) x vault TVL / 52: a top-up when positive, an extra sent to the treasury when
 * negative. The treasury funds the first drip once (a float of about core weekly yield x vault sVUSD / core sVUSD);
 * from then on the extra it receives each week funds the next drip, and the float returns when the vault leaves sVUSD.
 *
 * WHILE SHORT
 * @dev `redeem`, `withdraw` and `deposit` revert (`InsufficientTopUp`) while the vault holds less sVUSD than all shares
 * need, and their max functions return 0: no LP exits at one ctDefiUSDT per share ahead of the others, and no
 * newcomer joins a pending gap. `emergencyWithdraw` stays open. While short, `totalAssets` and the previews show the
 * shares' pro rata value (what the vault's sVUSD covers). While the spoke is worth less than its supply (a
 * ctDefiUSDT loss) deposits are refused.
 *
 * Donated sVUSD can't move the share price: it only adds to the extra. The vault never holds ctDefiUSDT between
 * calls; any sent to it directly is not counted.
 *
 * EMERGENCY EXIT
 * @dev `emergencyWithdraw` pays the shares' pro rata part of the vault's sVUSD straight to the receiver. It needs
 * neither the spoke nor a live Concrete share price, so it works while the spoke is shut down, Concrete is paused or
 * the spoke's supply caps exits. The payout is capped at one ctDefiUSDT per share at Concrete's share price, or the
 * last one this vault read while it is unreadable, so Vetro's buffer stays in the vault. The haircut: while short the
 * LP takes its pro rata part of the gap, and it leaves with sVUSD, not ctDefiUSDT.
 *
 * WHITELIST
 * @dev Only whitelisted wallets deposit, receive or hold shares, and shares move only between whitelisted wallets.
 * Exits need no whitelist: a wallet removed from the whitelist can still redeem what it holds.
 * `mint` is not supported (its max is 0): use `deposit`.
 *
 * SANCTIONS
 * @dev The spoke sees this vault as payer, so the vault screens the LP (caller, receiver, owner) against the
 * Treasury's list itself. The spoke screens the redeem receiver too.
 *
 * SETUP
 * @dev The vault must be on the spoke's whitelist; the spoke and this vault on sVUSD's instant withdraw whitelist
 * (the vault unstakes the extra itself).
 *
 * ROLES (AccessManager)
 * @dev `setWhitelisted` and `setVetroTreasury` (delayed) and `harvestExtraAssets` (Vetro or its keeper) are
 * `restricted`.
 */
contract ConcreteLPVault is IConcreteLPVault, ERC4626Upgradeable, AccessManagedUpgradeable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;

    /*/////////////////////////////////////////////////////////////
                            CONSTANTS
    /////////////////////////////////////////////////////////////*/

    string public constant VERSION = "1.0.0";
    /// @dev sVUSD left above what the shares need when harvesting the extra, for per-redeem rounding up
    uint256 private constant EXTRA_MARGIN = 1e12;

    /*/////////////////////////////////////////////////////////////
                        ERC-7201 STORAGE
    /////////////////////////////////////////////////////////////*/

    /// @custom:storage-location erc7201:vetro.storage.concreteLPVault
    struct ConcreteLPVaultStorage {
        ConcreteSpoke spoke;
        IERC4626 sVusd;
        uint256 ctUnit;
        EnumerableSet.AddressSet whitelist;
        address vetroTreasury;
        uint256 lastSharePrice;
    }

    bytes32 private constant CONCRETE_LP_VAULT_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("vetro.storage.concreteLPVault")) - 1)) & ~bytes32(uint256(0xff));

    /*/////////////////////////////////////////////////////////////
                            ERRORS
    /////////////////////////////////////////////////////////////*/

    error AddressIsZero();
    error AmountIsZero();
    error InsufficientTopUp(uint256 balance, uint256 needed);
    error NotSupported();
    error NotWhitelisted(address account);
    error SpokeUndercollateralized(uint256 reserve, uint256 supply);

    /*/////////////////////////////////////////////////////////////
                            EVENTS
    /////////////////////////////////////////////////////////////*/

    event EmergencyWithdrawn(
        address indexed caller, address indexed receiver, address indexed owner, uint256 shares, uint256 sVusdOut
    );
    event ExtraAssetsHarvested(address indexed vetroTreasury, uint256 sVusdIn, uint256 peggedTokenOut);
    event VetroTreasuryUpdated(address indexed previousTreasury, address indexed newTreasury);
    event WhitelistUpdated(address indexed account, bool status);

    /*/////////////////////////////////////////////////////////////
                            FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @param authority_ AccessManager permissioning the restricted functions
     * @param spoke_ ConcreteSpoke; its asset (ctDefiUSDT) is this vault's asset
     * @param name_ Share name
     * @param symbol_ Share symbol
     */
    function initialize(address authority_, address spoke_, string memory name_, string memory symbol_)
        external
        initializer
    {
        if (authority_ == address(0) || spoke_ == address(0)) revert AddressIsZero();
        ConcreteSpoke _spoke = ConcreteSpoke(spoke_);
        address _ct = _spoke.asset();
        __ERC20_init(name_, symbol_);
        __ERC4626_init(IERC20(_ct));
        __AccessManaged_init(authority_);

        ConcreteLPVaultStorage storage $ = _getStorage();
        $.spoke = _spoke;
        $.sVusd = IERC4626(_spoke.stakingVault());
        $.ctUnit = 10 ** decimals();
    }

    /*/////////////////////////////////////////////////////////////
                    EXTERNAL STATE-CHANGING FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /**
     * @notice Exit with a haircut: burn `shares_` and receive their pro rata part of the vault's sVUSD
     * @dev No spoke call. Capped at one ctDefiUSDT per share at Concrete's share price, or the last one read while it
     * is unreadable. Open while the vault is short. Exits need no whitelist.
     * @param shares_ Shares to burn
     * @param receiver_ Receiver of the sVUSD
     * @param owner_ Owner of the shares; the caller needs their allowance when it isn't them
     * @return _sVusdOut sVUSD paid
     */
    function emergencyWithdraw(uint256 shares_, address receiver_, address owner_)
        external
        nonReentrant
        returns (uint256 _sVusdOut)
    {
        if (shares_ == 0) revert AmountIsZero();
        if (receiver_ == address(0)) revert AddressIsZero();
        ConcreteLPVaultStorage storage $ = _getStorage();
        _checkNotSanctioned($, msg.sender);
        if (owner_ != msg.sender) _checkNotSanctioned($, owner_);
        if (receiver_ != msg.sender && receiver_ != owner_) _checkNotSanctioned($, receiver_);

        try $.spoke.sharePrice() returns (uint256 _price) {
            $.lastSharePrice = _price;
        } catch {}
        _sVusdOut = previewEmergencyWithdraw(shares_);
        if (_sVusdOut == 0) revert AmountIsZero();

        if (msg.sender != owner_) _spendAllowance(owner_, msg.sender, shares_);
        _burn(owner_, shares_);
        IERC20(address($.sVusd)).safeTransfer(receiver_, _sVusdOut);

        emit EmergencyWithdrawn(msg.sender, receiver_, owner_, shares_, _sVusdOut);
    }

    /**
     * @notice Restricted (Vetro): unstake up to `max_` of the sVUSD above what the shares need and send the VUSD to
     * `vetroTreasury`, to be dripped to sVUSD stakers again. The VUSD is not burned.
     * @dev `max_` leaves Vetro's buffer in the vault. Refused while shares are out and the spoke is worth less than
     * its supply: a share price dip makes the shares look cheaper in sVUSD, and the "extra" is needed again once the
     * price recovers. With no shares left all of it is extra. The receiver is fixed, so the role can be given to a
     * keeper.
     * @param max_ Most sVUSD to unstake
     * @return _extra sVUSD unstaked
     * @return _vusdOut VUSD sent to `vetroTreasury`
     */
    function harvestExtraAssets(uint256 max_)
        external
        restricted
        nonReentrant
        returns (uint256 _extra, uint256 _vusdOut)
    {
        ConcreteLPVaultStorage storage $ = _getStorage();
        address _vetroTreasury = $.vetroTreasury;
        if (_vetroTreasury == address(0)) revert AddressIsZero();
        if (totalSupply() != 0) _checkSpokeHealthy($);
        _extra = Math.min(extraSVusd(), max_);
        if (_extra != 0) {
            _vusdOut = $.sVusd.redeem(_extra, _vetroTreasury, address(this));
            emit ExtraAssetsHarvested(_vetroTreasury, _extra, _vusdOut);
        }
    }

    /// @notice Restricted (delayed): set Vetro's treasury, which receives the extra as VUSD
    function setVetroTreasury(address vetroTreasury_) external restricted {
        if (vetroTreasury_ == address(0)) revert AddressIsZero();
        ConcreteLPVaultStorage storage $ = _getStorage();
        emit VetroTreasuryUpdated($.vetroTreasury, vetroTreasury_);
        $.vetroTreasury = vetroTreasury_;
    }

    /// @notice Restricted (delayed): add or remove a wallet allowed to deposit and hold shares
    function setWhitelisted(address account_, bool status_) external restricted {
        if (account_ == address(0)) revert AddressIsZero();
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (status_) $.whitelist.add(account_);
        else $.whitelist.remove(account_);
        emit WhitelistUpdated(account_, status_);
    }

    /*/////////////////////////////////////////////////////////////
                    EXTERNAL VIEW FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @notice Wallets allowed to deposit and hold shares
    function getWhitelist() external view returns (address[] memory) {
        return _getStorage().whitelist.values();
    }

    /// @notice Whether a wallet may deposit and hold shares
    function isWhitelisted(address account_) external view returns (bool) {
        return _getStorage().whitelist.contains(account_);
    }

    /// @notice sVUSD all shares need to be paid one ctDefiUSDT each
    function neededSVusd() external view returns (uint256) {
        return _sVusdNeeded();
    }

    /// @notice sVUSD the vault is short of what the shares need, plus a rounding margin. 0 when covered (exits
    /// open). The least Vetro's top-up should stake here; Vetro adds a week's gap on top as its buffer.
    function shortfallSVusd() external view returns (uint256) {
        uint256 _balance = _sVusdBalance();
        uint256 _needed = _sVusdNeeded();
        return _needed > _balance ? _needed + EXTRA_MARGIN - _balance : 0;
    }

    /// @notice The spoke this vault stakes and unstakes through
    function spoke() external view returns (address) {
        return address(_getStorage().spoke);
    }

    /// @notice sVUSD, which the vault holds
    function stakingVault() external view returns (address) {
        return address(_getStorage().sVusd);
    }

    /// @notice Vetro's treasury, which receives the extra as VUSD
    function vetroTreasury() external view returns (address) {
        return _getStorage().vetroTreasury;
    }

    /*/////////////////////////////////////////////////////////////
                        PUBLIC VIEW FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @notice ctDefiUSDT the vault's sVUSD redeems to through the spoke now
    function coverableCt() public view returns (uint256) {
        return _ctValue(_sVusdBalance());
    }

    /// @notice sVUSD above what the shares need, less a rounding margin while shares are out. 0 when short.
    function extraSVusd() public view returns (uint256) {
        uint256 _balance = _sVusdBalance();
        uint256 _needed = totalSupply() == 0 ? 0 : _sVusdNeeded() + EXTRA_MARGIN;
        return _balance > _needed ? _balance - _needed : 0;
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev 0 for a non-whitelisted or sanctioned receiver, while the spoke is in a loss, shut down or doesn't
    /// whitelist this vault, while sVUSD refuses this vault, while the vault is short, or past the spoke's mint room
    function maxDeposit(address receiver_) public view override returns (uint256) {
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (!$.whitelist.contains(receiver_) || _isSanctioned($, receiver_) || !_spokeHealthy($)) return 0;
        if (!_covered()) return 0;
        ConcreteSpoke _spoke = $.spoke;
        if (!_spoke.isWhitelisted(address(this)) || $.sVusd.maxDeposit(address(this)) == 0) return 0;
        uint256 _room = _spoke.maxMint();
        if (_room == 0) return 0;
        try _spoke.sharePrice() returns (uint256 _price) {
            return _price == 0 ? 0 : _room.mulDiv($.ctUnit, _price);
        } catch {
            return 0;
        }
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Not supported
    function maxMint(address) public pure override returns (uint256) {
        return 0;
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev The owner's shares (one ctDefiUSDT each), capped by what the spoke can pay now. 0 for a sanctioned owner,
    /// while the vault is short or while the spoke can't pay (shut down, share price unreadable).
    function maxRedeem(address owner_) public view override returns (uint256) {
        return _maxExit(owner_);
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Same as `maxRedeem`: one ctDefiUSDT per share
    function maxWithdraw(address owner_) public view override returns (uint256) {
        return _maxExit(owner_);
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev One share per ctDefiUSDT the staked sVUSD redeems back to: never more than deposited
    function previewDeposit(uint256 assets_) public view override returns (uint256) {
        ConcreteLPVaultStorage storage $ = _getStorage();
        return _ctValue($.spoke.previewMintAndStake(assets_));
    }

    /// @notice sVUSD `emergencyWithdraw` pays for `shares_` now: their pro rata part of the vault's sVUSD, capped at
    /// one ctDefiUSDT per share at Concrete's share price, or the last one read while it is unreadable
    function previewEmergencyWithdraw(uint256 shares_) public view returns (uint256 _sVusdOut) {
        uint256 _supply = totalSupply();
        if (_supply == 0) return 0;
        _sVusdOut = _sVusdBalance().mulDiv(shares_, _supply);
        ConcreteLPVaultStorage storage $ = _getStorage();
        uint256 _price = $.lastSharePrice;
        try $.spoke.sharePrice() returns (uint256 _live) {
            _price = _live;
        } catch {}
        if (_price != 0) _sVusdOut = Math.min(_sVusdOut, _sVusdForAt(shares_, _price));
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Not supported
    function previewMint(uint256) public pure override returns (uint256) {
        revert NotSupported();
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev ctDefiUSDT the shares are worth together: one per share, or what the vault's sVUSD covers while short.
    /// Reverts while Concrete's share price is unreadable (no value to give), as do the conversions and previews built
    /// on it; the max functions return 0 instead.
    function totalAssets() public view override returns (uint256) {
        return Math.min(totalSupply(), coverableCt());
    }

    /*/////////////////////////////////////////////////////////////
                    INTERNAL STATE-CHANGING FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @dev LP's ctDefiUSDT in, staked through the spoke into sVUSD held here, shares out. `shares_` (from
    /// previewDeposit) is re-derived from the sVUSD actually received.
    function _deposit(address caller_, address receiver_, uint256 assets_, uint256) internal override nonReentrant {
        if (assets_ == 0) revert AmountIsZero();
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (!$.whitelist.contains(caller_)) revert NotWhitelisted(caller_);
        _checkNotSanctioned($, caller_);
        if (receiver_ != caller_) _checkNotSanctioned($, receiver_);
        _checkSpokeHealthy($);
        _checkCovered($);

        IERC20(asset()).safeTransferFrom(caller_, address(this), assets_);
        ConcreteSpoke _spoke = $.spoke;
        IERC20(asset()).forceApprove(address(_spoke), assets_);
        uint256 _sVusdIn = _spoke.mintAndStake(assets_, 0, address(this));
        uint256 _shares = _ctValue(_sVusdIn);
        if (_shares == 0) revert AmountIsZero();
        _mint(receiver_, _shares);

        emit Deposit(caller_, receiver_, assets_, _shares);
    }

    /// @dev Shares move only to whitelisted wallets; burns are always allowed so exits never depend on the whitelist
    function _update(address from_, address to_, uint256 value_) internal override {
        if (to_ != address(0) && !_getStorage().whitelist.contains(to_)) revert NotWhitelisted(to_);
        super._update(from_, to_, value_);
    }

    /// @dev Shares burned, their sVUSD unstaked through the spoke, ctDefiUSDT paid to the receiver. Reverts while the
    /// vault is short, so `assets_` is one ctDefiUSDT per share.
    function _withdraw(address caller_, address receiver_, address owner_, uint256 assets_, uint256 shares_)
        internal
        override
        nonReentrant
    {
        if (assets_ == 0) revert AmountIsZero();
        ConcreteLPVaultStorage storage $ = _getStorage();
        _checkNotSanctioned($, caller_);
        if (owner_ != caller_) _checkNotSanctioned($, owner_);

        _checkCovered($);
        // sVUSD that buys `assets_` back; covered, so the vault holds it
        uint256 _sVusdOut = _sVusdFor(assets_);

        if (caller_ != owner_) _spendAllowance(owner_, caller_, shares_);
        _burn(owner_, shares_);

        ConcreteSpoke _spoke = $.spoke;
        IERC20(address($.sVusd)).forceApprove(address(_spoke), _sVusdOut);
        // The spoke screens the receiver and pays it directly; it rounds in the payer's favour, never below assets_
        _spoke.unstakeAndRedeem(_sVusdOut, assets_, receiver_);

        emit Withdraw(caller_, receiver_, owner_, assets_, shares_);
    }

    /*/////////////////////////////////////////////////////////////
                     INTERNAL VIEW FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Assets from shares at the pro rata rate (one ctDefiUSDT per share while covered)
    function _convertToAssets(uint256 shares_, Math.Rounding rounding_) internal view override returns (uint256) {
        uint256 _supply = totalSupply();
        uint256 _total = totalAssets();
        if (_supply == 0 || _total >= _supply) return shares_;
        return shares_.mulDiv(_total, _supply, rounding_);
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Shares from assets at the pro rata rate (one per ctDefiUSDT while covered)
    function _convertToShares(uint256 assets_, Math.Rounding rounding_) internal view override returns (uint256) {
        uint256 _supply = totalSupply();
        uint256 _total = totalAssets();
        if (_supply == 0 || _total >= _supply) return assets_;
        return assets_.mulDiv(_supply, _total, rounding_);
    }

    /*/////////////////////////////////////////////////////////////
                        PRIVATE FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @dev Reverts while the vault holds less sVUSD than all shares need. Records Concrete's share price for the
    /// emergency exit's cap.
    function _checkCovered(ConcreteLPVaultStorage storage $) private {
        uint256 _price = $.spoke.sharePrice();
        $.lastSharePrice = _price;
        uint256 _balance = _sVusdBalance();
        uint256 _needed = _sVusdForAt(totalSupply(), _price);
        if (_balance < _needed) revert InsufficientTopUp(_balance, _needed);
    }

    function _checkNotSanctioned(ConcreteLPVaultStorage storage $, address account_) private view {
        ITreasury($.spoke.peggedToken().treasury()).checkNotSanctioned(account_);
    }

    function _checkSpokeHealthy(ConcreteLPVaultStorage storage $) private view {
        ConcreteSpoke _spoke = $.spoke;
        uint256 _reserve = _spoke.reserve();
        uint256 _supply = IGateway(_spoke.peggedToken().gateway()).spokeSupply(address(_spoke));
        if (_reserve < _supply) revert SpokeUndercollateralized(_reserve, _supply);
    }

    /// @dev Whether the vault holds at least the sVUSD all shares need
    function _covered() private view returns (bool) {
        return _sVusdBalance() >= _sVusdNeeded();
    }

    /// @dev ctDefiUSDT `sVusd_` redeems to through the spoke (both steps rounded down)
    function _ctValue(uint256 sVusd_) private view returns (uint256) {
        if (sVusd_ == 0) return 0;
        return _getStorage().spoke.previewUnstakeAndRedeem(sVusd_);
    }

    function _isSanctioned(ConcreteLPVaultStorage storage $, address account_) private view returns (bool) {
        return ITreasury($.spoke.peggedToken().treasury()).isSanctioned(account_);
    }

    /// @dev Shares `owner_` can exit now at one ctDefiUSDT each (see `maxRedeem`)
    function _maxExit(address owner_) private view returns (uint256) {
        uint256 _payable = _payableCt();
        if (_payable == 0 || _isSanctioned(_getStorage(), owner_) || !_covered()) return 0;
        return Math.min(balanceOf(owner_), _payable);
    }

    /**
     * @dev ctDefiUSDT the spoke can pay now: against its supply (its burns never exceed it) and within the
     * ctDefiUSDT it holds (short of the supply after a loss). 0 while the spoke is shut down, doesn't whitelist this
     * vault or its share price is unreadable.
     */
    function _payableCt() private view returns (uint256) {
        ConcreteLPVaultStorage storage $ = _getStorage();
        ConcreteSpoke _spoke = $.spoke;
        if (_spoke.shutdown() || !_spoke.isWhitelisted(address(this))) return 0;
        uint256 _supply = IGateway(_spoke.peggedToken().gateway()).spokeSupply(address(_spoke));
        uint256 _held = IERC20(asset()).balanceOf(address(_spoke));
        try _spoke.sharePrice() returns (uint256 _price) {
            return _price == 0 ? 0 : Math.min(_supply.mulDiv($.ctUnit, _price), _held);
        } catch {
            return 0;
        }
    }

    function _spokeHealthy(ConcreteLPVaultStorage storage $) private view returns (bool) {
        ConcreteSpoke _spoke = $.spoke;
        try _spoke.reserve() returns (uint256 _reserve) {
            return _reserve >= IGateway(_spoke.peggedToken().gateway()).spokeSupply(address(_spoke));
        } catch {
            return false;
        }
    }

    function _sVusdBalance() private view returns (uint256) {
        return IERC20(address(_getStorage().sVusd)).balanceOf(address(this));
    }

    /// @dev sVUSD that redeems through the spoke to at least `ct_` ctDefiUSDT (both steps rounded up)
    function _sVusdFor(uint256 ct_) private view returns (uint256) {
        if (ct_ == 0) return 0;
        return _sVusdForAt(ct_, _getStorage().spoke.sharePrice());
    }

    /// @dev `_sVusdFor` at Concrete share price `price_`
    function _sVusdForAt(uint256 ct_, uint256 price_) private view returns (uint256) {
        if (ct_ == 0) return 0;
        ConcreteLPVaultStorage storage $ = _getStorage();
        return $.sVusd.previewWithdraw(ct_.mulDiv(price_, $.ctUnit, Math.Rounding.Ceil));
    }

    /// @dev sVUSD that buys back one ctDefiUSDT per share
    function _sVusdNeeded() private view returns (uint256) {
        return _sVusdFor(totalSupply());
    }

    function _getStorage() private pure returns (ConcreteLPVaultStorage storage $) {
        bytes32 _location = CONCRETE_LP_VAULT_STORAGE_LOCATION;
        assembly {
            $.slot := _location
        }
    }
}
