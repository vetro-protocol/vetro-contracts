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
import {IConcreteLPVault} from "./interfaces/IConcreteLPVault.sol";
import {IConcreteSpoke} from "./interfaces/IConcreteSpoke.sol";
import {IGateway} from "./interfaces/IGateway.sol";
import {ITreasury} from "./interfaces/ITreasury.sol";

/**
 * @title ConcreteLPVault (CsVUSD) - whitelisted Concrete LPs' pooled position, one ctDefiUSDT per share
 * @notice ERC-4626 over ctDefiUSDT. A deposit stakes the ctDefiUSDT through the Concrete spoke (`mintAndStake`) and
 * the vault holds the sVUSD it receives, its stake. A redeem unstakes just enough of the stake through the spoke
 * (`unstakeAndRedeem`) and pays ctDefiUSDT straight to the receiver.
 *
 * SHARE VALUE
 * @dev One share is one ctDefiUSDT. What the shares need grows at ctDefiUSDT's rate, the stake at sVUSD's drip rate,
 * which runs at the lowest source's rate. The YieldManager rebalances the gap from its buffer:
 * - ctDefiUSDT earned more: it stakes sVUSD to the vault (`deficitSVusd` is what is missing), keeping about a week's
 *   gap ahead so exits stay open between rebalances
 * - sVUSD earned more: `releaseSurplus` unstakes the stake above what the shares require and what covers the
 *   spoke's deficit, and sends the VUSD to the YieldManager, which drips it again
 * Concrete LPs get exactly ctDefiUSDT's yield, never less, and the surplus goes back, so core stakers keep theirs.
 *
 * WHILE SHORT
 * @dev While the stake is below what the shares require, `deposit`, `redeem` and `withdraw` are closed (their max
 * functions return 0): no LP leaves at one ctDefiUSDT per share ahead of the others, and no newcomer joins a pending
 * gap. `emergencyWithdraw` stays open. `totalAssets` then shows the shares' pro rata value.
 *
 * Donated sVUSD can't move the share price: it only adds to the surplus. The vault never holds ctDefiUSDT between
 * calls; any sent to it directly is not counted.
 *
 * EMERGENCY EXIT
 * @dev `emergencyWithdraw` unstakes the shares' pro rata part of the stake through the spoke and pays the ctDefiUSDT
 * straight to the receiver, so it works while the vault is short. It reverts while the spoke is shut down or doesn't
 * whitelist this vault, Concrete's share price is unreadable, or the spoke can't pay anything. The payout is capped at
 * one ctDefiUSDT per share, so Vetro's buffer stays in the vault. While the spoke can pay only part, the exit pays
 * that part and burns only the shares it paid for. The haircut: while short the LP takes its pro rata part of the
 * gap.
 *
 * WHITELIST
 * @dev Only whitelisted wallets deposit, receive or hold shares, and shares move only between whitelisted wallets.
 * Exits need no whitelist: a wallet removed from the whitelist can still redeem what it holds, and Concrete can
 * `forceRedeem` it.
 * `mint` is not supported (its max is 0): use `deposit`.
 *
 * SANCTIONS
 * @dev The spoke sees this vault as payer, so the vault screens the LP against the Treasury's list itself: the
 * caller, sender and receiver of every share move (deposits, transfers, exits), as sVUSD does. The spoke screens the
 * redeem receiver.
 *
 * SETUP
 * @dev The vault must be on the spoke's whitelist; the spoke and this vault on sVUSD's instant withdraw whitelist
 * (the vault unstakes the surplus itself).
 *
 * ROLES (AccessManager)
 * @dev Every `restricted` function is permissioned in the AccessManager:
 * - `setWhitelisted`: behind a delay.
 * - `forceRedeem`: Concrete, no delay. It pays only the LP's own wallet, at one ctDefiUSDT per share.
 * - `releaseSurplus`: only the YieldManager may hold it: the caller names the receiver, and the YieldManager names
 *   itself.
 */
contract ConcreteLPVault is IConcreteLPVault, ERC4626Upgradeable, AccessManagedUpgradeable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;

    /*/////////////////////////////////////////////////////////////
                            CONSTANTS
    /////////////////////////////////////////////////////////////*/

    string public constant VERSION = "1.0.0";
    /// @dev sVUSD kept between what the shares require and the surplus or deficit, for per-redeem rounding up
    uint256 private constant ROUNDING_MARGIN = 1e12;

    /*/////////////////////////////////////////////////////////////
                        ERC-7201 STORAGE
    /////////////////////////////////////////////////////////////*/

    /// @custom:storage-location erc7201:vetro.storage.concreteLPVault
    struct ConcreteLPVaultStorage {
        IConcreteSpoke spoke;
        IERC4626 sVusd;
        uint256 assetUnit;
        EnumerableSet.AddressSet whitelist;
    }

    bytes32 private constant CONCRETE_LP_VAULT_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("vetro.storage.concreteLPVault")) - 1)) & ~bytes32(uint256(0xff));

    /*/////////////////////////////////////////////////////////////
                            ERRORS
    /////////////////////////////////////////////////////////////*/

    error AddressIsZero();
    error AmountIsZero();
    error NotSupported();
    error NotWhitelisted(address account);
    error RedeemableIsLessThanMinimum(uint256 assetsOut, uint256 minAssetsOut);
    error SharesNotBacked(uint256 shares, uint256 backing);
    error SpokeIsShutdown();

    /*/////////////////////////////////////////////////////////////
                            EVENTS
    /////////////////////////////////////////////////////////////*/

    event EmergencyWithdrawn(
        address indexed caller,
        address indexed receiver,
        address indexed owner,
        uint256 shares,
        uint256 sVusdIn,
        uint256 assetsOut
    );
    event ForceRedeemed(address indexed caller, address indexed account, uint256 shares, uint256 assetsOut);
    event SurplusReleased(address indexed receiver, uint256 sVusdIn, uint256 peggedTokenOut);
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
     * @param spoke_ Concrete spoke; its asset (ctDefiUSDT) is this vault's asset
     * @param name_ Share name
     * @param symbol_ Share symbol
     */
    function initialize(address authority_, address spoke_, string memory name_, string memory symbol_)
        external
        initializer
    {
        if (authority_ == address(0) || spoke_ == address(0)) revert AddressIsZero();
        IConcreteSpoke _spoke = IConcreteSpoke(spoke_);
        __ERC20_init(name_, symbol_);
        __ERC4626_init(IERC20(_spoke.asset()));
        __AccessManaged_init(authority_);

        ConcreteLPVaultStorage storage $ = _getStorage();
        $.spoke = _spoke;
        $.sVusd = IERC4626(_spoke.stakingVault());
        $.assetUnit = 10 ** decimals();
    }

    /*/////////////////////////////////////////////////////////////
                    EXTERNAL STATE-CHANGING FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /**
     * @notice Exit with a haircut: burn `shares_` and receive the ctDefiUSDT their pro rata part of the stake redeems
     * to through the spoke
     * @dev Capped at one ctDefiUSDT per share. Open while the vault is short. While the spoke can pay only part, burns
     * only the shares paid for; the rest stay with the owner. Reverts while the spoke is shut down or doesn't
     * whitelist this vault, Concrete's share price is unreadable or the spoke can't pay anything. The LP needs no
     * whitelist.
     * @param shares_ Most shares to burn
     * @param receiver_ Receiver of the ctDefiUSDT
     * @param owner_ Owner of the shares; the caller needs their allowance when it isn't them
     * @return _assetsOut ctDefiUSDT paid
     */
    function emergencyWithdraw(uint256 shares_, address receiver_, address owner_)
        external
        nonReentrant
        returns (uint256 _assetsOut)
    {
        if (shares_ == 0) revert AmountIsZero();
        if (receiver_ == address(0)) revert AddressIsZero();
        uint256 _shares;
        uint256 _sVusdIn;
        (_shares, _sVusdIn, _assetsOut) = _emergencyQuote(shares_);
        if (_assetsOut == 0) revert AmountIsZero();
        _assetsOut = _exit(msg.sender, receiver_, owner_, _shares, _sVusdIn, _assetsOut);

        emit EmergencyWithdrawn(msg.sender, receiver_, owner_, _shares, _sVusdIn, _assetsOut);
    }

    /**
     * @notice Restricted (Concrete): redeem an LP's shares, paid to the LP's own wallet
     * @dev Burns without an allowance. Open and capped where `redeem` is (`maxRedeem`), at one ctDefiUSDT per share,
     * so it is closed while the vault is short: Concrete can't force a haircut on an LP. The LP needs no whitelist.
     * The `Withdraw` event names the LP as caller (no allowance is spent); `ForceRedeemed` names Concrete as the caller.
     * @param account_ LP to exit
     * @param shares_ Shares to burn from the LP
     * @param minAssetsOut_ Minimum ctDefiUSDT to pay
     * @return _assetsOut ctDefiUSDT paid to the LP
     */
    function forceRedeem(address account_, uint256 shares_, uint256 minAssetsOut_)
        external
        restricted
        returns (uint256 _assetsOut)
    {
        uint256 _max = maxRedeem(account_);
        if (shares_ > _max) revert ERC4626ExceededMaxRedeem(account_, shares_, _max);
        _assetsOut = previewRedeem(shares_);
        if (_assetsOut < minAssetsOut_) revert RedeemableIsLessThanMinimum(_assetsOut, minAssetsOut_);
        // The LP as caller, so no allowance is spent; `_withdraw` guards reentrancy
        _withdraw(account_, account_, account_, _assetsOut, shares_);

        emit ForceRedeemed(msg.sender, account_, shares_, _assetsOut);
    }

    /**
     * @notice Restricted (the YieldManager): unstake up to `max_` of the stake above what the shares require and send
     * the VUSD to `receiver_`, to be dripped to sVUSD stakers again
     * @dev `max_` leaves Vetro's buffer in the vault. Refused while shares are out and the spoke is shut down (its rate
     * is not trusted). What covers the spoke's deficit is never released: after a dip the shares look cheaper in
     * sVUSD and that part is needed again once the price recovers, or backs nothing if it never does.
     * @param max_ Most sVUSD to unstake
     * @param receiver_ Receiver of the VUSD
     * @return _released sVUSD unstaked
     * @return _vusdOut VUSD sent to `receiver_`
     */
    function releaseSurplus(uint256 max_, address receiver_)
        external
        restricted
        nonReentrant
        returns (uint256 _released, uint256 _vusdOut)
    {
        if (receiver_ == address(0)) revert AddressIsZero();
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (totalSupply() != 0 && $.spoke.shutdown()) revert SpokeIsShutdown();
        _released = Math.min(surplusSVusd(), max_);
        if (_released != 0) {
            _vusdOut = $.sVusd.redeem(_released, receiver_, address(this));
            emit SurplusReleased(receiver_, _released, _vusdOut);
        }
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

    /// @notice sVUSD the stake is short of what the shares require, plus a rounding margin; 0 when covered (exits
    /// open). The least Vetro's top-up should stake here; Vetro adds a week's gap on top as its buffer.
    function deficitSVusd() external view returns (uint256) {
        uint256 _balance = _sVusdBalance();
        uint256 _required = requiredSVusd();
        return _required > _balance ? _required + ROUNDING_MARGIN - _balance : 0;
    }

    /// @notice Wallets allowed to deposit and hold shares
    function getWhitelist() external view returns (address[] memory) {
        return _getStorage().whitelist.values();
    }

    /// @notice sVUSD the stake holds above what the shares require, plus a rounding margin; 0 when short. Includes what
    /// covers the spoke's deficit, which exits can use too.
    function headroomSVusd() external view returns (uint256) {
        uint256 _balance = _sVusdBalance();
        uint256 _requiredWithMargin = requiredSVusd() + ROUNDING_MARGIN;
        return _balance > _requiredWithMargin ? _balance - _requiredWithMargin : 0;
    }

    /// @notice Whether a wallet may deposit and hold shares
    function isWhitelisted(address account_) external view returns (bool) {
        return _getStorage().whitelist.contains(account_);
    }

    /// @notice The spoke this vault stakes and unstakes through
    function spoke() external view returns (address) {
        return address(_getStorage().spoke);
    }

    /// @notice sVUSD, which the vault holds as its stake
    function stakingVault() external view returns (address) {
        return address(_getStorage().sVusd);
    }

    /*/////////////////////////////////////////////////////////////
                        PUBLIC VIEW FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @notice ctDefiUSDT `emergencyWithdraw` pays for up to `shares_` now: what their pro rata part of the stake
    /// redeems to, capped at one per share and at what the spoke can pay (then fewer shares burn). Reverts where
    /// `emergencyWithdraw` does: while the spoke is shut down or doesn't whitelist this vault, or Concrete's share price
    /// is unreadable.
    function previewEmergencyWithdraw(uint256 shares_) public view returns (uint256 _assetsOut) {
        (,, _assetsOut) = _emergencyQuote(shares_);
    }

    /// @notice sVUSD all shares require to be paid one ctDefiUSDT each; reverts while Concrete's share price is
    /// unreadable
    function requiredSVusd() public view returns (uint256) {
        return _assetsToSVusd(totalSupply(), _getStorage().spoke.sharePrice());
    }

    /// @notice sVUSD above what the shares require (plus a rounding margin while shares are out) and what covers the
    /// spoke's deficit; 0 when short. After a Concrete loss the part covering the deficit stays here, so the loss is
    /// not dripped to stakers. Reverts while Concrete's share price is unreadable.
    function surplusSVusd() public view returns (uint256) {
        uint256 _balance = _sVusdBalance();
        uint256 _kept = _spokeDeficitSVusd();
        if (totalSupply() != 0) _kept += requiredSVusd() + ROUNDING_MARGIN;
        return _balance > _kept ? _balance - _kept : 0;
    }

    /*/////////////////////////////////////////////////////////////
                        ERC4626 OVERRIDES
    /////////////////////////////////////////////////////////////*/

    /// @inheritdoc ERC4626Upgradeable
    /// @dev 0 for a non-whitelisted or sanctioned receiver, while the spoke can't mint (shut down, ctDefiUSDT paused,
    /// in a loss, price unreadable, past its limit) or doesn't whitelist this vault, while sVUSD refuses this vault,
    /// while the vault is short, or while what the spoke can still mint is too little to mint a share
    function maxDeposit(address receiver_) public view override returns (uint256) {
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (!$.whitelist.contains(receiver_) || _isSanctioned($, receiver_)) return 0;
        IConcreteSpoke _spoke = $.spoke;
        if (!_spoke.isWhitelisted(address(this)) || $.sVusd.maxDeposit(address(this)) == 0) return 0;
        uint256 _mintable = _spoke.maxMint();
        if (_mintable == 0) return 0;
        // A nonzero maxMint read the share price, so it is readable and nonzero
        uint256 _price = _spoke.sharePrice();
        if (!_isCoveredAt(_price)) return 0;
        uint256 _max = _mintable.mulDiv($.assetUnit, _price);
        // A deposit that mints no share reverts: 0 when even the max mints none (`previewDeposit` at the same price)
        if (_sVusdToAssets(_spoke.previewMintAndStake(_max), _price) == 0) return 0;
        return _max;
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
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (_isSanctioned($, owner_)) return 0;
        IConcreteSpoke _spoke = $.spoke;
        if (_spoke.shutdown() || !_spoke.isWhitelisted(address(this))) return 0;
        try _spoke.sharePrice() returns (uint256 _price) {
            if (_price == 0 || !_isCoveredAt(_price)) return 0;
            // One ctDefiUSDT per share
            return Math.min(balanceOf(owner_), _spokePayableAt(_price));
        } catch {
            return 0;
        }
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Same as `maxRedeem`: one ctDefiUSDT per share
    function maxWithdraw(address owner_) public view override returns (uint256) {
        return maxRedeem(owner_);
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev One share per ctDefiUSDT the staked sVUSD redeems back to: never more than deposited. Reverts while
    /// Concrete's share price is unreadable, as `deposit` does.
    function previewDeposit(uint256 assets_) public view override returns (uint256) {
        IConcreteSpoke _spoke = _getStorage().spoke;
        return _sVusdToAssets(_spoke.previewMintAndStake(assets_), _spoke.sharePrice());
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Not supported
    function previewMint(uint256) public pure override returns (uint256) {
        revert NotSupported();
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev ctDefiUSDT the shares are worth together: one per share, or what the stake backs while short. Reverts
    /// while Concrete's share price is unreadable (no value to give), as do the conversions and previews built on it;
    /// the max functions return 0 instead.
    function totalAssets() public view override returns (uint256) {
        // What the stake redeems to through the spoke
        return Math.min(totalSupply(), _sVusdToAssets(_sVusdBalance(), _getStorage().spoke.sharePrice()));
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Assets from shares at the pro rata rate (one ctDefiUSDT per share while covered)
    function _convertToAssets(uint256 shares_, Math.Rounding rounding_) internal view override returns (uint256) {
        uint256 _supply = totalSupply();
        uint256 _total = totalAssets();
        // One ctDefiUSDT per share while covered
        if (_supply == 0 || _total >= _supply) return shares_;
        return shares_.mulDiv(_total, _supply, rounding_);
    }

    /// @inheritdoc ERC4626Upgradeable
    /// @dev Shares from assets at the pro rata rate (one per ctDefiUSDT while covered)
    function _convertToShares(uint256 assets_, Math.Rounding rounding_) internal view override returns (uint256) {
        uint256 _supply = totalSupply();
        uint256 _total = totalAssets();
        // One share per ctDefiUSDT while covered
        if (_supply == 0 || _total >= _supply) return assets_;
        return assets_.mulDiv(_supply, _total, rounding_);
    }

    /// @dev LP's ctDefiUSDT in, staked through the spoke into sVUSD held here, `shares_` (from `previewDeposit`) out.
    /// `maxDeposit`, checked before this, screens the receiver and keeps the vault covered.
    function _deposit(address caller_, address receiver_, uint256 assets_, uint256 shares_)
        internal
        override
        nonReentrant
    {
        if (assets_ == 0 || shares_ == 0) revert AmountIsZero();
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (!$.whitelist.contains(caller_)) revert NotWhitelisted(caller_);
        IConcreteSpoke _spoke = $.spoke;
        uint256 _price = _spoke.sharePrice();

        IERC20 _asset = IERC20(asset());
        _asset.safeTransferFrom(caller_, address(this), assets_);
        _asset.forceApprove(address(_spoke), assets_);
        uint256 _backing = _sVusdToAssets(_spoke.mintAndStake(assets_, 0, address(this)), _price);
        // One ctDefiUSDT per share
        if (_backing < shares_) revert SharesNotBacked(shares_, _backing);
        _mint(receiver_, shares_);

        emit Deposit(caller_, receiver_, assets_, shares_);
    }

    /// @dev Shares move only to whitelisted wallets; burns are always allowed so exits never depend on the whitelist.
    /// Screens the caller, sender and receiver of every move against the sanctions list, as sVUSD does.
    function _update(address from_, address to_, uint256 value_) internal override {
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (to_ != address(0) && !$.whitelist.contains(to_)) revert NotWhitelisted(to_);
        ITreasury _vusdTreasury = _treasury($);
        _vusdTreasury.checkNotSanctioned(msg.sender);
        if (from_ != address(0) && from_ != msg.sender) _vusdTreasury.checkNotSanctioned(from_);
        if (to_ != address(0) && to_ != msg.sender && to_ != from_) _vusdTreasury.checkNotSanctioned(to_);
        super._update(from_, to_, value_);
    }

    /// @dev Shares burned, the sVUSD that buys `assets_` back unstaked through the spoke, ctDefiUSDT paid to the
    /// receiver. `maxRedeem`/`maxWithdraw`, checked before this, keep the vault covered, so the stake holds it.
    function _withdraw(address caller_, address receiver_, address owner_, uint256 assets_, uint256 shares_)
        internal
        override
        nonReentrant
    {
        if (assets_ == 0) revert AmountIsZero();
        // The sVUSD is rounded in the payer's favour, so the spoke pays at least assets_
        _exit(caller_, receiver_, owner_, shares_, _assetsToSVusd(assets_, _getStorage().spoke.sharePrice()), assets_);

        emit Withdraw(caller_, receiver_, owner_, assets_, shares_);
    }

    /*/////////////////////////////////////////////////////////////
                        PRIVATE FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @dev ctDefiUSDT to sVUSD at share price `price_`: the sVUSD that redeems through the spoke to at least
    /// `assets_`, both steps rounded up (what a payer must give)
    function _assetsToSVusd(uint256 assets_, uint256 price_) private view returns (uint256) {
        if (assets_ == 0) return 0;
        ConcreteLPVaultStorage storage $ = _getStorage();
        return $.sVusd.previewWithdraw(assets_.mulDiv(price_, $.assetUnit, Math.Rounding.Ceil));
    }

    /**
     * @dev Shares `emergencyWithdraw` burns of `shares_`, the sVUSD it unstakes for them and the ctDefiUSDT the spoke
     * pays for it: their pro rata part of the stake, capped at one ctDefiUSDT per share and at what the spoke can pay
     * (as `maxRedeem` is). Reverts while the spoke is shut down or doesn't whitelist this vault, or Concrete's share
     * price is unreadable.
     */
    function _emergencyQuote(uint256 shares_)
        private
        view
        returns (uint256 _shares, uint256 _sVusdIn, uint256 _assetsOut)
    {
        ConcreteLPVaultStorage storage $ = _getStorage();
        IConcreteSpoke _spoke = $.spoke;
        if (_spoke.shutdown()) revert SpokeIsShutdown();
        // The spoke's unstake needs this vault on its whitelist
        if (!_spoke.isWhitelisted(address(this))) revert NotWhitelisted(address(this));
        uint256 _price = _spoke.sharePrice();
        uint256 _supply = totalSupply();
        if (_supply == 0) return (0, 0, 0);
        _shares = shares_;
        // One ctDefiUSDT per share
        _sVusdIn = Math.min(_sVusdBalance().mulDiv(shares_, _supply), _assetsToSVusd(shares_, _price));
        uint256 _burnable = _spokeBurnableAt(_price);
        if ($.sVusd.previewRedeem(_sVusdIn) > _burnable) {
            // Capped by what the spoke can burn and pay, rounded down so the redeem never asks for a wei more
            uint256 _capped = $.sVusd.previewDeposit(_burnable);
            // Only the shares paid for burn, rounded up so the shares left keep their full part
            _shares = shares_.mulDiv(_capped, _sVusdIn, Math.Rounding.Ceil);
            _sVusdIn = _capped;
        }
        // What the spoke pays for `_sVusdIn`, rounded down as it does
        _assetsOut = _sVusdToAssets(_sVusdIn, _price);
    }

    /**
     * @dev Burns `shares_` of `owner_` and unstakes `sVusd_` of the stake through the spoke, which pays the receiver
     * at least `minAssetsOut_` ctDefiUSDT directly. The burn screens the caller and owner; the Gateway screens the
     * receiver on the spoke's burn.
     */
    function _exit(
        address caller_,
        address receiver_,
        address owner_,
        uint256 shares_,
        uint256 sVusd_,
        uint256 minAssetsOut_
    ) private returns (uint256) {
        ConcreteLPVaultStorage storage $ = _getStorage();
        if (owner_ != caller_) _spendAllowance(owner_, caller_, shares_);
        _burn(owner_, shares_);
        IConcreteSpoke _spoke = $.spoke;
        IERC20(address($.sVusd)).forceApprove(address(_spoke), sVusd_);
        return _spoke.unstakeAndRedeem(sVusd_, minAssetsOut_, receiver_);
    }

    /// @dev Whether the stake holds at least what all shares need at share price `price_`
    function _isCoveredAt(uint256 price_) private view returns (bool) {
        // One ctDefiUSDT per share
        return _sVusdBalance() >= _assetsToSVusd(totalSupply(), price_);
    }

    function _isSanctioned(ConcreteLPVaultStorage storage $, address account_) private view returns (bool) {
        return _treasury($).isSanctioned(account_);
    }

    /**
     * @dev VUSD the spoke can burn now at share price `price_`: within its supply (its burns never exceed it) and
     * worth no more than the ctDefiUSDT it holds (short of the supply after a loss)
     */
    function _spokeBurnableAt(uint256 price_) private view returns (uint256) {
        ConcreteLPVaultStorage storage $ = _getStorage();
        IConcreteSpoke _spoke = $.spoke;
        uint256 _held = IERC20(asset()).balanceOf(address(_spoke));
        return Math.min(_spokeSupply(_spoke), _held.mulDiv(price_, $.assetUnit));
    }

    /// @dev sVUSD worth the VUSD the spoke has minted beyond what its ctDefiUSDT is worth, rounded up; 0 while healthy
    function _spokeDeficitSVusd() private view returns (uint256) {
        ConcreteLPVaultStorage storage $ = _getStorage();
        IConcreteSpoke _spoke = $.spoke;
        uint256 _supply = _spokeSupply(_spoke);
        uint256 _reserve = _spoke.reserve();
        return _supply > _reserve ? $.sVusd.previewWithdraw(_supply - _reserve) : 0;
    }

    /**
     * @dev ctDefiUSDT a withdraw can take through the spoke now at share price `price_`, exactly: the most whose
     * unstake stays within what the spoke can burn
     */
    function _spokePayableAt(uint256 price_) private view returns (uint256 _payable) {
        uint256 _burnable = _spokeBurnableAt(price_);
        _payable = _burnable.mulDiv(_getStorage().assetUnit, price_);
        // The withdraw unstakes a few wei more VUSD than `_payable` buys (sVUSD rounds up). For ctDefiUSDT one wei
        // less always fits (it is worth about 1e12 VUSD wei, far above that rounding), so this runs at most once.
        while (_payable != 0 && _getStorage().sVusd.previewRedeem(_assetsToSVusd(_payable, price_)) > _burnable) {
            --_payable;
        }
    }

    /// @dev VUSD the Gateway has minted against the spoke
    function _spokeSupply(IConcreteSpoke spoke_) private view returns (uint256) {
        return IGateway(spoke_.peggedToken().gateway()).spokeSupply(address(spoke_));
    }

    function _sVusdBalance() private view returns (uint256) {
        return IERC20(address(_getStorage().sVusd)).balanceOf(address(this));
    }

    /// @dev sVUSD to ctDefiUSDT at share price `price_`: what `sVusd_` redeems to through the spoke, rounded down as
    /// the spoke does (what a holder gets). 0 without a price.
    function _sVusdToAssets(uint256 sVusd_, uint256 price_) private view returns (uint256) {
        if (sVusd_ == 0 || price_ == 0) return 0;
        ConcreteLPVaultStorage storage $ = _getStorage();
        return $.sVusd.previewRedeem(sVusd_).mulDiv($.assetUnit, price_);
    }

    /// @dev The Treasury VUSD points to, read live so a Treasury swap brings its sanctions list
    function _treasury(ConcreteLPVaultStorage storage $) private view returns (ITreasury) {
        return ITreasury($.spoke.peggedToken().treasury());
    }

    function _getStorage() private pure returns (ConcreteLPVaultStorage storage $) {
        bytes32 _location = CONCRETE_LP_VAULT_STORAGE_LOCATION;
        assembly {
            $.slot := _location
        }
    }
}
