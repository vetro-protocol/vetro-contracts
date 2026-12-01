// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IConcreteLPVault} from "./interfaces/IConcreteLPVault.sol";
import {IGateway} from "./interfaces/IGateway.sol";
import {IPeggedToken} from "./interfaces/IPeggedToken.sol";
import {ISpoke} from "./interfaces/ISpoke.sol";
import {ITreasury} from "./interfaces/ITreasury.sol";
import {IYieldDistributor} from "./interfaces/IYieldDistributor.sol";

/// @title YieldManager: Buffered, rate-targeted staker yield
/// @notice Harvests yield (the core's and each spoke's) into a pegged token buffer; the keeper pays stakers from
/// it, capped by an admin-set APR and a weekly token amount.
/// @dev Harvesting mints through the Gateway without moving collateral, so it keeps earning while the buffer waits.
/// Needs UMM_ROLE (Treasury, checked by the Gateway) and DISTRIBUTOR_ROLE (YieldDistributor).
///
/// LP VAULT
/// The drip runs at the lowest source's rate (the keeper sizes it), so the Concrete LP vault's sVUSD earns less than
/// ctDefiUSDT whenever Concrete earns more. `rebalanceLpVault` covers that from the buffer: it brings the vault's sVUSD
/// to what its shares require plus `lpVaultBufferBps` of that, about a week's gap kept ahead. Below it, the buffer
/// stakes the difference to the vault; above it, the vault releases the surplus back into the buffer (this contract
/// holds the vault's `releaseSurplus` role). Nothing moves while the vault's spoke is
/// shut down: its exits are closed, so a top-up would sit idle there. Weekly: harvest, rebalance, distribute
/// (`harvestRebalanceAndDistribute`), so the vault is topped up before the drip is sized.
contract YieldManager is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using SafeERC20 for IPeggedToken;
    using SafeCast for uint256;

    /*/////////////////////////////////////////////////////////////
                        STATE VARIABLES
    /////////////////////////////////////////////////////////////*/

    string public constant VERSION = "2.0.0";

    // Inlined role IDs matching Treasury's definitions to avoid chained external calls
    bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");

    /// @notice Guards against a mistyped `maxAprBps`
    uint256 public constant MAX_APR_BPS = 5_000;
    uint256 public constant MAX_BPS = 10_000;
    /// @notice Guards against a mistyped `lpVaultBufferBps`
    uint256 public constant MAX_LP_VAULT_BUFFER_BPS = 1_000;
    /// @dev Window `absoluteCap` is expressed in, independent of the distributor's `yieldDuration`
    uint256 private constant CAP_WINDOW = 7 days;
    /// @dev YieldDistributor's `rewardRate` scale
    uint256 private constant RATE_PRECISION = 1e18;
    uint256 private constant YEAR = 365 days;

    /// @notice Pegged token
    IPeggedToken public immutable PEGGED_TOKEN;

    /// @notice Yield distributor
    IYieldDistributor public immutable YIELD_DISTRIBUTOR;

    /// @notice Max pegged tokens dripped per 7 days, whatever `totalAssets` or `yieldDuration` do
    uint256 public absoluteCap;

    /// @notice Concrete LP vault rebalanced from the buffer (zero when off)
    IConcreteLPVault public lpVault;

    /// @notice sVUSD the LP vault keeps above what its shares need, in BPS of that need
    uint256 public lpVaultBufferBps;

    /// @notice Max staker APR in BPS (simple) on the staking vault's `totalAssets` the drip may run at
    uint256 public maxAprBps;

    /*/////////////////////////////////////////////////////////////
                            EVENTS
    /////////////////////////////////////////////////////////////*/

    event AbsoluteCapUpdated(uint256 previousCap, uint256 newCap);
    event Distributed(address indexed caller, uint256 amount, uint256 bufferLeft);
    event Harvested(address indexed source, uint256 amount);
    /// @notice Positive released from the LP vault into the buffer, negative staked from the buffer into the vault
    event LpVaultRebalanced(int256 sVusdDelta, int256 peggedTokenDelta);
    event LpVaultUpdated(address indexed previousVault, address indexed newVault, uint256 bufferBps);
    event MaxAprUpdated(uint256 previousAprBps, uint256 newAprBps);
    event Swept(address indexed token, uint256 amount, address indexed receiver);

    /*/////////////////////////////////////////////////////////////
                            ERRORS
    /////////////////////////////////////////////////////////////*/

    error AbsoluteCapIsZero();
    error AccessControlUnauthorizedAccount(address account, bytes32 role);
    error AddressIsZero();
    error AmountIsZero();
    error AssetMismatch();
    error DripExceedsCap(uint256 drip, uint256 cap);
    error LengthMismatch(uint256 sources, uint256 amounts);
    error LpVaultBufferTooHigh(uint256 bufferBps, uint256 maxBufferBps);
    error LpVaultNotSet();
    error LpVaultStakingVaultMismatch();
    error MaxAprTooHigh(uint256 aprBps, uint256 maxAprBps);

    /*/////////////////////////////////////////////////////////////
                            MODIFIERS
    /////////////////////////////////////////////////////////////*/

    modifier onlyRole(bytes32 role_) {
        _requireRole(role_);
        _;
    }

    /*/////////////////////////////////////////////////////////////
                            FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @param peggedToken_ Pegged token
    /// @param yieldDistributor_ Yield distributor (its asset must be `peggedToken_`)
    /// @param maxAprBps_ Initial max APR in BPS
    /// @param absoluteCap_ Initial max pegged tokens dripped per 7 days
    constructor(
        IPeggedToken peggedToken_,
        IYieldDistributor yieldDistributor_,
        uint256 maxAprBps_,
        uint256 absoluteCap_
    ) {
        if (address(peggedToken_) == address(0) || address(yieldDistributor_) == address(0)) {
            revert AddressIsZero();
        }
        if (address(yieldDistributor_.asset()) != address(peggedToken_)) revert AssetMismatch();

        PEGGED_TOKEN = peggedToken_;
        YIELD_DISTRIBUTOR = yieldDistributor_;
        _updateMaxApr(maxAprBps_);
        _updateAbsoluteCap(absoluteCap_);
    }

    /*/////////////////////////////////////////////////////////////
                    EXTERNAL FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /**
     * @notice KEEPER_ROLE: Send up to `amount_` from the buffer to the YieldDistributor, clamped to `maxDistribute`.
     * @dev A fixed amount can't be inflated by a deposit front-running this call; see `amountForApr`. Clamping keeps
     * a stale amount from reverting when `totalAssets` drops before inclusion. Each call re-spreads the remaining
     * drip over a fresh `yieldDuration`, so an amount short of the target lowers the current rate, and a keeper can
     * delay payouts but not raise them past the caps.
     * @param amount_ Max pegged tokens to send, nonzero
     * @return _distributed Pegged tokens sent to the YieldDistributor
     */
    function distribute(uint256 amount_) external nonReentrant onlyRole(KEEPER_ROLE) returns (uint256 _distributed) {
        return _distribute(amount_);
    }

    /**
     * @notice KEEPER_ROLE: Harvest up to `amount_` of a source's yield into the buffer
     * @param source_ `address(0)` for the core, else a registered spoke
     * @param amount_ Most to harvest; `type(uint256).max` for all of it
     * @return _minted Pegged tokens added to the buffer
     */
    function harvest(address source_, uint256 amount_)
        external
        nonReentrant
        onlyRole(KEEPER_ROLE)
        returns (uint256 _minted)
    {
        return _harvest(source_, amount_);
    }

    /**
     * @notice KEEPER_ROLE: `harvestBatch` then one `distribute`
     * @dev Does not rebalance the LP vault: while one is set, use `harvestRebalanceAndDistribute`, and this only while
     * the rebalance can't run.
     * @param sources_ `address(0)` for the core, else registered spokes
     * @param amounts_ Most to harvest from each source, matching `sources_`; `type(uint256).max` for all of it
     * @param distributeAmount_ Max pegged tokens to send to the YieldDistributor, nonzero
     * @return _minted Pegged tokens added to the buffer
     * @return _distributed Pegged tokens sent to the YieldDistributor
     */
    function harvestAndDistribute(address[] calldata sources_, uint256[] calldata amounts_, uint256 distributeAmount_)
        external
        nonReentrant
        onlyRole(KEEPER_ROLE)
        returns (uint256 _minted, uint256 _distributed)
    {
        _minted = _harvestBatch(sources_, amounts_);
        _distributed = _distribute(distributeAmount_);
    }

    /**
     * @notice KEEPER_ROLE: Harvest several sources into the buffer in one call
     * @dev All or nothing: any source that fails (cannot be valued, role, sanctions) reverts the whole call, so
     * simulate it first and leave out a source that cannot be valued. A shut down spoke harvests 0. An amount of 0
     * does not skip a source: it is still valued.
     * @param sources_ `address(0)` for the core, else registered spokes
     * @param amounts_ Most to harvest from each source, matching `sources_`; `type(uint256).max` for all of it
     * @return _minted Pegged tokens added to the buffer
     */
    function harvestBatch(address[] calldata sources_, uint256[] calldata amounts_)
        external
        nonReentrant
        onlyRole(KEEPER_ROLE)
        returns (uint256 _minted)
    {
        return _harvestBatch(sources_, amounts_);
    }

    /**
     * @notice KEEPER_ROLE: `harvestBatch`, then `rebalanceLpVault`, then one `distribute`
     * @dev Rebalancing first funds the LP vault before the drip takes the buffer. Reverts where `rebalanceLpVault`
     * does (Concrete's share price unreadable): use `harvestAndDistribute` then.
     * @param sources_ `address(0)` for the core, else registered spokes
     * @param amounts_ Most to harvest from each source, matching `sources_`; `type(uint256).max` for all of it
     * @param distributeAmount_ Max pegged tokens to send to the YieldDistributor, nonzero
     * @return _minted Pegged tokens added to the buffer
     * @return _lpVaultDelta Pegged tokens the LP vault moved into the buffer: positive released into it, negative
     * staked from it
     * @return _distributed Pegged tokens sent to the YieldDistributor
     */
    function harvestRebalanceAndDistribute(
        address[] calldata sources_,
        uint256[] calldata amounts_,
        uint256 distributeAmount_
    )
        external
        nonReentrant
        onlyRole(KEEPER_ROLE)
        returns (uint256 _minted, int256 _lpVaultDelta, uint256 _distributed)
    {
        _minted = _harvestBatch(sources_, amounts_);
        _lpVaultDelta = _rebalanceLpVault();
        _distributed = _distribute(distributeAmount_);
    }

    /**
     * @notice KEEPER_ROLE: Bring the LP vault's sVUSD to what its shares require plus its buffer, staking the
     * difference from this contract's buffer or releasing the surplus into it
     * @dev A top-up is limited by the buffer. No-op while the vault's spoke is shut down, unless the vault is empty.
     * Reverts while Concrete's share price is unreadable. After a Concrete loss only the stake above what covers the
     * spoke's deficit is released.
     * @return Pegged tokens the LP vault moved into the buffer: positive released into it, negative staked from it
     */
    function rebalanceLpVault() external nonReentrant onlyRole(KEEPER_ROLE) returns (int256) {
        if (address(lpVault) == address(0)) revert LpVaultNotSet();
        return _rebalanceLpVault();
    }

    /**
     * @notice DEFAULT_ADMIN_ROLE: Update the max pegged tokens dripped per 7 days.
     * @param absoluteCap_ New cap, nonzero
     */
    function setAbsoluteCap(uint256 absoluteCap_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _updateAbsoluteCap(absoluteCap_);
    }

    /**
     * @notice DEFAULT_ADMIN_ROLE: Set the Concrete LP vault rebalanced from the buffer, and the buffer it keeps
     * @param lpVault_ LP vault holding this distributor's staking vault shares; zero turns squaring off
     * @param bufferBps_ sVUSD it keeps above what its shares need, in BPS of that need (about a week's gap); at most
     * `MAX_LP_VAULT_BUFFER_BPS`
     */
    function setLpVault(IConcreteLPVault lpVault_, uint256 bufferBps_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bufferBps_ > MAX_LP_VAULT_BUFFER_BPS) revert LpVaultBufferTooHigh(bufferBps_, MAX_LP_VAULT_BUFFER_BPS);
        if (address(lpVault_) != address(0) && lpVault_.stakingVault() != YIELD_DISTRIBUTOR.vault()) {
            revert LpVaultStakingVaultMismatch();
        }
        emit LpVaultUpdated(address(lpVault), address(lpVault_), bufferBps_);
        lpVault = lpVault_;
        lpVaultBufferBps = bufferBps_;
    }

    /**
     * @notice DEFAULT_ADMIN_ROLE: Update the max staker APR.
     * @dev Lowering it does not claw back what is already dripping.
     * @param maxAprBps_ New max APR in BPS, at most `MAX_APR_BPS`; 0 pauses distribution
     */
    function setMaxApr(uint256 maxAprBps_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _updateMaxApr(maxAprBps_);
    }

    /**
     * @notice DEFAULT_ADMIN_ROLE: Sweep tokens from this contract, including the buffer.
     * @param token_ Token to sweep
     * @param receiver_ Address to receive the swept tokens
     */
    function sweep(address token_, address receiver_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (receiver_ == address(0)) revert AddressIsZero();
        uint256 _amount = IERC20(token_).balanceOf(address(this));
        IERC20(token_).safeTransfer(receiver_, _amount);
        emit Swept(token_, _amount, receiver_);
    }

    /*/////////////////////////////////////////////////////////////
                    EXTERNAL VIEW FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @notice Returns the name of the YieldManager
    function NAME() external view returns (string memory) {
        return string.concat(IERC20Metadata(address(PEGGED_TOKEN)).symbol(), "-YieldManager");
    }

    /*/////////////////////////////////////////////////////////////
                        PUBLIC VIEW FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /**
     * @notice Pegged tokens to `distribute` now so the drip runs at `aprBps_`, limited by the buffer
     * @dev Not capped: above `maxDistribute`, `distribute` clamps instead.
     */
    function amountForApr(uint256 aprBps_) public view returns (uint256) {
        return _previewDistribute(_dripPerPeriod(aprBps_));
    }

    /// @notice Pegged tokens held for future distributions
    function buffer() public view returns (uint256) {
        return PEGGED_TOKEN.balanceOf(address(this));
    }

    /**
     * @notice APR in BPS the YieldDistributor drips at now, on the staking vault's `totalAssets`
     * @dev Unbounded at dust share supply, where a small `totalAssets` still receives the whole drip.
     */
    function currentAprBps() public view returns (uint256) {
        IYieldDistributor _distributor = YIELD_DISTRIBUTOR;
        if (block.timestamp >= _distributor.periodFinish()) return 0;
        IERC4626 _vault = IERC4626(_distributor.vault());
        if (_vault.totalSupply() == 0) return 0;
        uint256 _totalAssets = _vault.totalAssets();
        if (_totalAssets == 0) return 0;
        return Math.mulDiv(_distributor.rewardRate(), YEAR * MAX_BPS, RATE_PRECISION * _totalAssets);
    }

    /// @notice Returns the gateway
    function gateway() public view returns (IGateway) {
        return IGateway(PEGGED_TOKEN.gateway());
    }

    /// @notice Yield of a source (`address(0)` for the core, else a registered spoke), before this contract's own role
    /// and screening checks. Reverts when the source cannot be valued.
    function harvestable(address source_) public view returns (uint256) {
        return gateway().harvestable(source_);
    }

    /// @notice Most `distribute` sends now: the headroom under both caps, limited by the buffer
    function maxDistribute() public view returns (uint256) {
        return _previewDistribute(_maxDripPerPeriod());
    }

    /**
     * @notice sVUSD `rebalanceLpVault` moves out of the LP vault now, keeping `lpVaultBufferBps` of what its shares
     * require as a target: positive releases the surplus above that target, negative tops the stake up to what the
     * shares require plus that target
     * @dev 0 while no LP vault is set or its spoke is shut down (its exits and release are closed, so a top-up would
     * sit idle there). An empty vault needs no exits or top-up, so its surplus is released even then. After a Concrete
     * loss the stake covering the spoke's deficit is never released but counts as cover for exits, so it is not topped
     * up either: between the two nothing moves. A top-up is not limited by the buffer here.
     */
    function previewRebalanceLpVault() public view returns (int256) {
        IConcreteLPVault _vault = lpVault;
        if (address(_vault) == address(0)) return 0;
        if (IERC20(address(_vault)).totalSupply() == 0) return _vault.surplusSVusd().toInt256();
        if (ISpoke(_vault.spoke()).shutdown()) return 0;
        uint256 _target = Math.mulDiv(_vault.requiredSVusd(), lpVaultBufferBps, MAX_BPS);
        // The surplus is above what the shares require and what covers the spoke's deficit
        uint256 _surplus = _vault.surplusSVusd();
        if (_surplus > _target) return (_surplus - _target).toInt256();
        // The headroom includes what covers the spoke's deficit (exits can use it), so a top-up does not fund that
        uint256 _topUp = _target + _vault.deficitSVusd();
        uint256 _headroom = _vault.headroomSVusd();
        return _topUp > _headroom ? -(_topUp - _headroom).toInt256() : int256(0);
    }

    /// @notice Returns the treasury
    function treasury() public view returns (ITreasury) {
        return ITreasury(PEGGED_TOKEN.treasury());
    }

    /**
     * @notice Yield `YieldDistributor.distribute` will roll into its next period
     * @dev Mirrors its pull-then-rollover; rounds up so a repeat call tops up at most 1 wei.
     */
    function undistributed() public view returns (uint256) {
        IYieldDistributor _distributor = YIELD_DISTRIBUTOR;
        uint256 _rewardRate = _distributor.rewardRate();
        uint256 _lastUpdateTime = _distributor.lastUpdateTime();
        if (_rewardRate == 0 || _lastUpdateTime == 0) return 0;
        if (_distributor.pendingYield() > 0) _lastUpdateTime = block.timestamp;

        uint256 _periodFinish = _distributor.periodFinish();
        if (_lastUpdateTime >= _periodFinish) return 0;
        return Math.mulDiv(_periodFinish - _lastUpdateTime, _rewardRate, RATE_PRECISION, Math.Rounding.Ceil);
    }

    /*/////////////////////////////////////////////////////////////
                        PRIVATE FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @dev A clamped zero is a no-op, not a revert, so `harvestAndDistribute` keeps its harvest when the caps are
    /// full. The drip check reverts on a distributor that does not pull accrued yield before rescheduling, as it rolls
    /// over more than `undistributed()` predicts.
    function _distribute(uint256 amount_) private returns (uint256 _distributed) {
        if (amount_ == 0) revert AmountIsZero();

        uint256 _cap = _maxDripPerPeriod();
        _distributed = Math.min(amount_, _previewDistribute(_cap));
        if (_distributed == 0) return 0;

        IYieldDistributor _distributor = YIELD_DISTRIBUTOR;
        PEGGED_TOKEN.forceApprove(address(_distributor), _distributed);
        _distributor.distribute(_distributed);

        uint256 _drip = ((_distributor.periodFinish() - block.timestamp) * _distributor.rewardRate()) / RATE_PRECISION;
        if (_drip > _cap) revert DripExceedsCap(_drip, _cap);

        emit Distributed(msg.sender, _distributed, buffer());
    }

    function _harvest(address source_, uint256 amount_) private returns (uint256 _minted) {
        _minted = gateway().harvest(source_, address(this), amount_);
        if (_minted > 0) emit Harvested(source_, _minted);
    }

    function _harvestBatch(address[] calldata sources_, uint256[] calldata amounts_) private returns (uint256 _minted) {
        uint256 _len = sources_.length;
        if (amounts_.length != _len) revert LengthMismatch(_len, amounts_.length);
        for (uint256 i; i < _len; ++i) {
            _minted += _harvest(sources_[i], amounts_[i]);
        }
    }

    /// @dev Releases the LP vault's surplus into the buffer, or stakes its top-up from the buffer. No-op while unset.
    function _rebalanceLpVault() private returns (int256) {
        IConcreteLPVault _vault = lpVault;
        if (address(_vault) == address(0)) return 0;
        int256 _sVusdDelta = previewRebalanceLpVault();
        if (_sVusdDelta > 0) {
            (uint256 _sVusdIn, uint256 _released) = _vault.releaseSurplus(uint256(_sVusdDelta), address(this));
            emit LpVaultRebalanced(_sVusdIn.toInt256(), _released.toInt256());
            return _released.toInt256();
        }
        if (_sVusdDelta < 0) {
            IERC4626 _sVusd = IERC4626(YIELD_DISTRIBUTOR.vault());
            uint256 _staked = Math.min(_sVusd.previewMint(uint256(-_sVusdDelta)), buffer());
            if (_staked == 0) return 0;
            PEGGED_TOKEN.forceApprove(address(_sVusd), _staked);
            uint256 _sVusdOut = _sVusd.deposit(_staked, address(_vault));
            emit LpVaultRebalanced(-_sVusdOut.toInt256(), -_staked.toInt256());
            return -_staked.toInt256();
        }
        return 0;
    }

    function _updateAbsoluteCap(uint256 absoluteCap_) private {
        if (absoluteCap_ == 0) revert AbsoluteCapIsZero();
        emit AbsoluteCapUpdated(absoluteCap, absoluteCap_);
        absoluteCap = absoluteCap_;
    }

    function _updateMaxApr(uint256 maxAprBps_) private {
        if (maxAprBps_ > MAX_APR_BPS) revert MaxAprTooHigh(maxAprBps_, MAX_APR_BPS);
        emit MaxAprUpdated(maxAprBps, maxAprBps_);
        maxAprBps = maxAprBps_;
    }

    /// @dev Pegged tokens dripped over one period at `aprBps_`; 0 without shares, else a distribution would pile
    /// up for the next depositor. Spot `totalAssets` makes the realized APR drift between top-ups: deposits dilute
    /// it, exits raise it until the drip runs out (never clawed back).
    function _dripPerPeriod(uint256 aprBps_) private view returns (uint256) {
        IYieldDistributor _distributor = YIELD_DISTRIBUTOR;
        IERC4626 _vault = IERC4626(_distributor.vault());
        if (_vault.totalSupply() == 0) return 0;
        return Math.mulDiv(_vault.totalAssets(), aprBps_ * _distributor.yieldDuration(), MAX_BPS * YEAR);
    }

    /// @dev `absoluteCap` bounds what a keeper-timed deposit can add to spot `totalAssets` before a distribution.
    /// It caps the drip outstanding, so a buffer can pre-fund up to one more period on top of what it pays.
    function _maxDripPerPeriod() private view returns (uint256) {
        uint256 _cap = Math.mulDiv(absoluteCap, YIELD_DISTRIBUTOR.yieldDuration(), CAP_WINDOW);
        return Math.min(_dripPerPeriod(maxAprBps), _cap);
    }

    function _previewDistribute(uint256 target_) private view returns (uint256) {
        uint256 _undistributed = undistributed();
        if (target_ <= _undistributed) return 0;
        return Math.min(target_ - _undistributed, buffer());
    }

    /// @dev Reverts unless `msg.sender` holds `role_` on the Treasury
    function _requireRole(bytes32 role_) private view {
        if (!treasury().hasRole(role_, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, role_);
        }
    }
}
