// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {IPeggedToken} from "./interfaces/IPeggedToken.sol";
import {ITreasury} from "./interfaces/ITreasury.sol";
import {IGateway} from "./interfaces/IGateway.sol";

/// @title Gateway - Handles both minting and redeeming of PeggedToken
contract Gateway is IGateway, Initializable, ReentrancyGuardTransient {
    using SafeERC20 for IPeggedToken;
    using SafeERC20 for IERC20;
    using Math for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;

    /*/////////////////////////////////////////////////////////////
                        TYPE DECLARATIONS
    /////////////////////////////////////////////////////////////*/

    /// @notice User redeem request details
    struct RedeemRequest {
        uint256 amountLocked; // Amount of PeggedToken locked in Gateway contract
        uint256 claimableAt; // Timestamp when request can be claimed (0 = no active request)
    }

    // ERC-7201 namespace storage
    /// @custom:storage-location erc7201:vetro.storage.gateway
    struct GatewayStorage {
        string name;
        IPeggedToken peggedToken;
        uint8 peggedTokenDecimals;
        uint256 mintLimit;
        uint256 amoMintLimit;
        uint256 amoSupply;
        bool withdrawalDelayEnabled;
        uint256 withdrawalDelay;
        EnumerableSet.AddressSet instantRedeemWhitelist;
        mapping(address user => RedeemRequest) redeemRequests;
        // Unused since the peg band moved to the Treasury, kept so the fields after it keep their slots
        mapping(address token => uint256 pegBand) pegBand;
        mapping(address token => uint256 mintFeeBps) mintFee;
        mapping(address token => uint256 redeemFeeBps) redeemFee;
    }

    /*/////////////////////////////////////////////////////////////
                        STATE VARIABLES
    /////////////////////////////////////////////////////////////*/

    bytes32 private constant _GATEWAY_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("vetro.storage.gateway")) - 1)) & ~bytes32(uint256(0xff));

    string public constant VERSION = "2.0.0";
    uint256 public constant MAX_BPS = 10_000; // 10_000 = 100%
    uint256 public constant MAX_FEE_BPS = 500; // 500 = 5%
    uint256 public constant MAX_WITHDRAWAL_DELAY = 30 days;

    // Inlined role IDs matching Treasury's definitions to avoid chained external calls
    bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;
    bytes32 public constant UMM_ROLE = keccak256("UMM_ROLE");
    bytes32 public constant MAINTAINER_ROLE = keccak256("MAINTAINER_ROLE");

    /*/////////////////////////////////////////////////////////////
                            EVENTS
    /////////////////////////////////////////////////////////////*/

    event AddedToInstantRedeemWhitelist(address indexed account);
    event BurnedFromAMO(uint256 amountBurned, uint256 newAmoSupply);
    event Deposit(address indexed token, uint256 tokenAmount, uint256 peggedTokenAmount, address indexed receiver);
    event MintFeeUpdated(address indexed token, uint256 previousMintFee, uint256 newMintFee);
    event MintLimitUpdated(uint256 previousMintLimit, uint256 newMintLimit);
    event MintedToAMO(address indexed receiver, uint256 amountMinted, uint256 newAmoSupply);
    event RedeemFeeUpdated(address indexed token, uint256 previousRedeemFee, uint256 newRedeemFee);
    event RedeemRequestCancelled(address indexed user, uint256 amount);
    event RedeemRequested(address indexed user, uint256 amount, uint256 claimableAt);
    event RemovedFromInstantRedeemWhitelist(address indexed account);
    event UpdatedAmoMintLimit(uint256 previousLimit, uint256 newLimit);
    event Withdraw(address indexed token, uint256 tokenAmount, uint256 peggedTokenAmount, address indexed receiver);
    event WithdrawalDelayEnabled(bool enabled);
    event WithdrawalDelayUpdated(uint256 previousDelay, uint256 newDelay);

    /*/////////////////////////////////////////////////////////////
                            ERRORS
    /////////////////////////////////////////////////////////////*/

    error AccessControlUnauthorizedAccount(address account, bytes32 role);
    error AccountAlreadyWhitelisted(address account);
    error AccountNotWhitelisted(address account);
    error AddressIsZero();
    error AmoBurnExceedsSupply(uint256 requested, uint256 available);
    error AmountIsZero();
    error BurnBelowAmoSupply(uint256 totalSupply, uint256 amoSupply);
    error CallerNotWhitelisted(address caller);
    error ExceededMaxMint(uint256 requested, uint256 available);
    error ExceededMaxWithdraw(uint256 requested, uint256 available);
    error FeeOnTransferToken(address token);
    error InvalidAmoMintLimit(uint256 limit, uint256 constraint);
    error InvalidMintFee(uint256 fee);
    error InvalidRedeemFee(uint256 fee);
    error InvalidWithdrawalDelay();
    error MintableIsLessThanMinimum(uint256 peggedTokenOut, uint256 minPeggedTokenOut);
    error NoActiveWithdrawalRequest();
    error PeggedTokenToBurnIsHigherThanMax(uint256 peggedTokenIn, uint256 maxPeggedTokenIn);
    error RedeemableIsLessThanMinimum(uint256 tokenOut, uint256 minTokenOut);
    error TokenAmountIsHigherThanMax(uint256 tokenIn, uint256 maxTokenIn);
    error TokenNotWhitelisted(address token);
    error WithdrawalDelayFeatureNotEnabled();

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

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the Gateway contract
    /// @param peggedToken_ Address of the PeggedToken contract
    /// @param mintLimit_ Maximum mint limit for PeggedToken
    /// @param initialWithdrawalDelay_ Initial withdrawal delay period in seconds
    function initialize(address peggedToken_, uint256 mintLimit_, uint256 initialWithdrawalDelay_)
        external
        initializer
    {
        if (peggedToken_ == address(0)) revert AddressIsZero();

        GatewayStorage storage $ = _getGatewayStorage();
        $.peggedToken = IPeggedToken(peggedToken_);
        $.mintLimit = mintLimit_;
        $.peggedTokenDecimals = IERC20Metadata(peggedToken_).decimals();
        $.name = string.concat(IERC20Metadata(peggedToken_).symbol(), "-Gateway");

        // Initialize withdrawal delay settings
        $.withdrawalDelayEnabled = true; // Enabled by default
        if (initialWithdrawalDelay_ == 0 || initialWithdrawalDelay_ > MAX_WITHDRAWAL_DELAY) {
            revert InvalidWithdrawalDelay();
        }
        $.withdrawalDelay = initialWithdrawalDelay_; // e.g., 7 days (604800 seconds)
    }

    /*/////////////////////////////////////////////////////////////
                    EXTERNAL STATE-CHANGING FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @notice Add address to instant redeem whitelist
    /// @param account_ Address to whitelist
    function addToInstantRedeemWhitelist(address account_) external onlyRole(MAINTAINER_ROLE) {
        if (account_ == address(0)) revert AddressIsZero();
        GatewayStorage storage $ = _getGatewayStorage();
        if (!$.instantRedeemWhitelist.add(account_)) revert AccountAlreadyWhitelisted(account_);
        emit AddedToInstantRedeemWhitelist(account_);
    }

    /// @inheritdoc IGateway
    function burnFromAMO(uint256 amount_) external onlyRole(UMM_ROLE) {
        if (amount_ == 0) revert AmountIsZero();

        GatewayStorage storage $ = _getGatewayStorage();
        $.peggedToken.burnFrom(msg.sender, amount_);

        uint256 _currentAmoSupply = $.amoSupply;
        if (amount_ > _currentAmoSupply) revert AmoBurnExceedsSupply(amount_, _currentAmoSupply);
        uint256 _newSupply = _currentAmoSupply - amount_;
        $.amoSupply = _newSupply;
        emit BurnedFromAMO(amount_, _newSupply);
    }

    /// @notice Cancel redeem request and return locked peggedToken to user
    function cancelRedeemRequest() external nonReentrant {
        GatewayStorage storage $ = _getGatewayStorage();
        RedeemRequest memory _request = $.redeemRequests[msg.sender];
        if (_request.claimableAt == 0) revert NoActiveWithdrawalRequest();
        // Locked tokens of a sanctioned account stay frozen in the Gateway
        _checkNotSanctioned(msg.sender);

        uint256 _amountLocked = _request.amountLocked;
        delete $.redeemRequests[msg.sender];
        $.peggedToken.safeTransfer(msg.sender, _amountLocked);

        emit RedeemRequestCancelled(msg.sender, _amountLocked);
    }

    /// @inheritdoc IGateway
    function deposit(address tokenIn_, uint256 amountIn_, uint256 minPeggedTokenOut_, address receiver_)
        external
        nonReentrant
        returns (uint256)
    {
        uint256 _peggedTokenAmount = previewDeposit(tokenIn_, amountIn_);
        if (_peggedTokenAmount < minPeggedTokenOut_) {
            revert MintableIsLessThanMinimum(_peggedTokenAmount, minPeggedTokenOut_);
        }
        _executeDeposit(tokenIn_, amountIn_, _peggedTokenAmount, receiver_);
        return _peggedTokenAmount;
    }

    /// @inheritdoc IGateway
    function mint(address tokenIn_, uint256 peggedTokenOut_, uint256 maxAmountIn_, address receiver_)
        external
        nonReentrant
        returns (uint256)
    {
        uint256 _tokenAmount = previewMint(tokenIn_, peggedTokenOut_);
        if (_tokenAmount > maxAmountIn_) revert TokenAmountIsHigherThanMax(_tokenAmount, maxAmountIn_);
        _executeDeposit(tokenIn_, _tokenAmount, peggedTokenOut_, receiver_);
        return _tokenAmount;
    }

    /// @inheritdoc IGateway
    function mintToAMO(uint256 amount_, address receiver_) external onlyRole(UMM_ROLE) {
        if (receiver_ == address(0)) revert AddressIsZero();
        _checkNotSanctioned(msg.sender);
        if (receiver_ != msg.sender) _checkNotSanctioned(receiver_);

        uint256 _amoMintable = maxAmoMint();
        if (amount_ > _amoMintable) revert ExceededMaxMint(amount_, _amoMintable);

        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _supply = $.amoSupply + amount_;
        $.amoSupply = _supply;
        $.peggedToken.mint(receiver_, amount_);
        emit MintedToAMO(receiver_, amount_, _supply);
    }

    /// @inheritdoc IGateway
    function redeem(address tokenOut_, uint256 peggedTokenIn_, uint256 minAmountOut_, address receiver_)
        external
        nonReentrant
        returns (uint256)
    {
        uint256 _tokenAmount = previewRedeem(tokenOut_, peggedTokenIn_);
        if (_tokenAmount < minAmountOut_) revert RedeemableIsLessThanMinimum(_tokenAmount, minAmountOut_);

        _handleRedeemOrWithdraw(tokenOut_, peggedTokenIn_, _tokenAmount, receiver_);
        return _tokenAmount;
    }

    /// @notice Remove address from instant redeem whitelist
    /// @param account_ Address to remove from whitelist
    function removeFromInstantRedeemWhitelist(address account_) external onlyRole(MAINTAINER_ROLE) {
        GatewayStorage storage $ = _getGatewayStorage();
        if (!$.instantRedeemWhitelist.remove(account_)) revert AccountNotWhitelisted(account_);
        emit RemovedFromInstantRedeemWhitelist(account_);
    }

    /// @notice Request a redeem with delay period (locks peggedToken in contract)
    /// @param peggedTokenAmount_ Amount of peggedToken to lock in request
    function requestRedeem(uint256 peggedTokenAmount_) external nonReentrant {
        if (peggedTokenAmount_ == 0) revert AmountIsZero();

        GatewayStorage storage $ = _getGatewayStorage();
        if (!$.withdrawalDelayEnabled) revert WithdrawalDelayFeatureNotEnabled();
        _checkNotSanctioned(msg.sender);

        $.peggedToken.safeTransferFrom(msg.sender, address(this), peggedTokenAmount_);

        RedeemRequest storage _request = $.redeemRequests[msg.sender];
        uint256 _newAmount = _request.amountLocked + peggedTokenAmount_;
        uint256 _newClaimableAt = block.timestamp + $.withdrawalDelay;

        _request.amountLocked = _newAmount;
        _request.claimableAt = _newClaimableAt;

        emit RedeemRequested(msg.sender, _newAmount, _newClaimableAt);
    }

    /// @notice Set withdrawal delay feature enabled or disabled
    /// @dev When disabled, all users can instant redeem/withdraw
    /// @param enabled_ The intended state for withdrawal delay
    function setWithdrawalDelayEnabled(bool enabled_) external onlyRole(MAINTAINER_ROLE) {
        GatewayStorage storage $ = _getGatewayStorage();
        $.withdrawalDelayEnabled = enabled_;
        emit WithdrawalDelayEnabled(enabled_);
    }

    /// @inheritdoc IGateway
    function updateAmoMintLimit(uint256 newAmoMintLimit_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        GatewayStorage storage $ = _getGatewayStorage();
        // AMO mint limit cannot be less than current AMO supply
        uint256 _currentAmoSupply = $.amoSupply;
        if (newAmoMintLimit_ < _currentAmoSupply) {
            revert InvalidAmoMintLimit(newAmoMintLimit_, _currentAmoSupply);
        }

        emit UpdatedAmoMintLimit($.amoMintLimit, newAmoMintLimit_);
        $.amoMintLimit = newAmoMintLimit_;
    }

    /// @inheritdoc IGateway
    function updateMintFee(address token_, uint256 newMintFee_) external onlyRole(MAINTAINER_ROLE) {
        if (!ITreasury(treasury()).isWhitelistedToken(token_)) revert TokenNotWhitelisted(token_);
        if (newMintFee_ > MAX_FEE_BPS) revert InvalidMintFee(newMintFee_);
        GatewayStorage storage $ = _getGatewayStorage();
        emit MintFeeUpdated(token_, $.mintFee[token_], newMintFee_);
        $.mintFee[token_] = newMintFee_;
    }

    /// @inheritdoc IGateway
    function updateMintLimit(uint256 newMintLimit_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        GatewayStorage storage $ = _getGatewayStorage();
        emit MintLimitUpdated($.mintLimit, newMintLimit_);
        $.mintLimit = newMintLimit_;
    }

    /// @inheritdoc IGateway
    function updateRedeemFee(address token_, uint256 newRedeemFee_) external onlyRole(MAINTAINER_ROLE) {
        if (!ITreasury(treasury()).isWhitelistedToken(token_)) revert TokenNotWhitelisted(token_);
        if (newRedeemFee_ > MAX_FEE_BPS) revert InvalidRedeemFee(newRedeemFee_);
        GatewayStorage storage $ = _getGatewayStorage();
        emit RedeemFeeUpdated(token_, $.redeemFee[token_], newRedeemFee_);
        $.redeemFee[token_] = newRedeemFee_;
    }

    /// @notice Update the withdrawal delay period
    /// @param newDelay_ New delay period in seconds
    function updateWithdrawalDelay(uint256 newDelay_) external onlyRole(MAINTAINER_ROLE) {
        if (newDelay_ == 0 || newDelay_ > MAX_WITHDRAWAL_DELAY) revert InvalidWithdrawalDelay();
        GatewayStorage storage $ = _getGatewayStorage();
        emit WithdrawalDelayUpdated($.withdrawalDelay, newDelay_);
        $.withdrawalDelay = newDelay_;
    }

    /// @inheritdoc IGateway
    function withdraw(address tokenOut_, uint256 amountOut_, uint256 maxPeggedTokenIn_, address receiver_)
        external
        nonReentrant
        returns (uint256)
    {
        uint256 _peggedTokenToBurn = previewWithdraw(tokenOut_, amountOut_);
        if (_peggedTokenToBurn > maxPeggedTokenIn_) {
            revert PeggedTokenToBurnIsHigherThanMax(_peggedTokenToBurn, maxPeggedTokenIn_);
        }

        _handleRedeemOrWithdraw(tokenOut_, _peggedTokenToBurn, amountOut_, receiver_);
        return _peggedTokenToBurn;
    }

    /*/////////////////////////////////////////////////////////////
                    EXTERNAL VIEW/PURE FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /// @notice Returns the name of the Gateway
    function NAME() external view returns (string memory) {
        return _getGatewayStorage().name;
    }

    /// @inheritdoc IGateway
    function PEGGED_TOKEN() external view returns (IPeggedToken) {
        return _getGatewayStorage().peggedToken;
    }

    /// @inheritdoc IGateway
    function amoMintLimit() external view returns (uint256) {
        return _getGatewayStorage().amoMintLimit;
    }

    /// @inheritdoc IGateway
    function amoSupply() external view returns (uint256) {
        return _getGatewayStorage().amoSupply;
    }

    /// @notice Get all whitelisted addresses
    /// @return Array of whitelisted addresses
    function getInstantRedeemWhitelist() external view returns (address[] memory) {
        return _getGatewayStorage().instantRedeemWhitelist.values();
    }

    /// @notice Get redeem request details for a user
    /// @param user_ User address
    /// @return _amountLocked Amount of peggedToken locked in Gateway contract
    /// @return _claimableAt Timestamp when request can be claimed
    function getRedeemRequest(address user_) external view returns (uint256 _amountLocked, uint256 _claimableAt) {
        RedeemRequest memory _request = _getGatewayStorage().redeemRequests[user_];
        return (_request.amountLocked, _request.claimableAt);
    }

    /// @notice Check if address is whitelisted for instant redeem/withdraw
    /// @param account_ Address to check
    /// @return True if whitelisted
    function isInstantRedeemWhitelisted(address account_) external view returns (bool) {
        return _getGatewayStorage().instantRedeemWhitelist.contains(account_);
    }

    /// @inheritdoc IGateway
    function maxDeposit(address tokenIn_) external view returns (uint256) {
        ITreasury _treasury = ITreasury(treasury());
        uint256 _treasuryMax = _treasury.maxDeposit(tokenIn_);
        if (_treasuryMax == 0) return 0;
        uint256 _maxMint = maxMint();
        if (_maxMint == 0) return 0;

        try _treasury.getMintPrice(tokenIn_) returns (uint256 _mintPrice, uint256 _unitPrice) {
            if (_maxMint == type(uint256).max) return _treasuryMax;
            return Math.min(_treasuryMax, _tokenInput(tokenIn_, _maxMint, _mintPrice, _unitPrice, Math.Rounding.Floor));
        } catch {
            return 0;
        }
    }

    /// @inheritdoc IGateway
    /// @dev Capped at `totalSupply - amoSupply`: redemptions may not burn supply below outstanding AMO debt.
    ///      amoSupply is governed to stay a small fraction of totalSupply, so in practice this equals the balance.
    function maxRedeem(address owner_) external view returns (uint256) {
        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _totalSupply = $.peggedToken.totalSupply();
        uint256 _amoSupply = $.amoSupply;
        uint256 _redeemable = _totalSupply > _amoSupply ? _totalSupply - _amoSupply : 0;
        return Math.min($.peggedToken.balanceOf(owner_), _redeemable);
    }

    /// @inheritdoc IGateway
    /// @dev Capped at `previewRedeem(tokenOut_, totalSupply - amoSupply)`, the token-denominated equivalent of
    ///      the maxRedeem cap. Book value, not liquidity: it relies on `Treasury.withdrawable`, so a withdrawal within
    ///      it can still revert if the vault can't free that much at once.
    function maxWithdraw(address tokenOut_) external view returns (uint256) {
        ITreasury _treasury = ITreasury(treasury());
        (,,,, bool _withdrawActive,) = _treasury.tokenConfig(tokenOut_);
        if (!_withdrawActive) return 0;
        uint256 _redeemable = _redeemableSupply(_getGatewayStorage());
        if (_redeemable == 0) return 0;
        try _treasury.getRedeemPrice(tokenOut_) returns (uint256 _redeemPrice, uint256 _unitPrice) {
            return
                Math.min(
                    _treasury.withdrawable(tokenOut_), _tokenOutput(tokenOut_, _redeemable, _redeemPrice, _unitPrice)
                );
        } catch {
            return 0;
        }
    }

    /// @inheritdoc IGateway
    function mintFee(address token_) external view returns (uint256) {
        return _getGatewayStorage().mintFee[token_];
    }

    /// @inheritdoc IGateway
    function mintLimit() external view returns (uint256) {
        return _getGatewayStorage().mintLimit;
    }

    /// @inheritdoc IGateway
    function redeemFee(address token_) external view returns (uint256) {
        return _getGatewayStorage().redeemFee[token_];
    }

    /// @inheritdoc IGateway
    function withdrawalDelay() external view returns (uint256) {
        return _getGatewayStorage().withdrawalDelay;
    }

    /// @inheritdoc IGateway
    function withdrawalDelayEnabled() external view returns (bool) {
        return _getGatewayStorage().withdrawalDelayEnabled;
    }

    /*/////////////////////////////////////////////////////////////
                        PUBLIC VIEW FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /**
     * @inheritdoc IGateway
     * @dev Returns remaining AMO mint capacity
     */
    function maxAmoMint() public view returns (uint256) {
        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _amoSupply = $.amoSupply;
        uint256 _amoMintLimit = $.amoMintLimit;
        if (_amoMintLimit <= _amoSupply) return 0;
        unchecked {
            return _amoMintLimit - _amoSupply;
        }
    }

    /**
     * @inheritdoc IGateway
     * @dev Returns remaining mint capacity (excludes AMO supply from calculation)
     * @dev amoSupply <= totalSupply is enforced on every redemption burn (see _checkAmoBacking);
     *      the guard below is defensive only
     */
    function maxMint() public view returns (uint256) {
        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _totalSupply = $.peggedToken.totalSupply();
        uint256 _amoSupply = $.amoSupply;
        uint256 _userSupply = _totalSupply > _amoSupply ? _totalSupply - _amoSupply : 0;
        uint256 _mintLimit = $.mintLimit;
        if (_mintLimit <= _userSupply) return 0;
        unchecked {
            return _mintLimit - _userSupply;
        }
    }

    /// @inheritdoc IGateway
    function owner() public view returns (address) {
        return ITreasury(treasury()).owner();
    }

    /// @inheritdoc IGateway
    function previewDeposit(address tokenIn_, uint256 amountIn_) public view returns (uint256) {
        (uint256 _mintPrice, uint256 _unitPrice) = ITreasury(treasury()).getMintPrice(tokenIn_);
        return _peggedTokenOutput(tokenIn_, amountIn_, _mintPrice, _unitPrice);
    }

    /// @inheritdoc IGateway
    function previewMint(address tokenIn_, uint256 peggedTokenOut_) public view returns (uint256) {
        (uint256 _mintPrice, uint256 _unitPrice) = ITreasury(treasury()).getMintPrice(tokenIn_);
        return _tokenInput(tokenIn_, peggedTokenOut_, _mintPrice, _unitPrice, Math.Rounding.Ceil);
    }

    /// @inheritdoc IGateway
    function previewRedeem(address tokenOut_, uint256 peggedTokenIn_) public view returns (uint256) {
        (uint256 _redeemPrice, uint256 _unitPrice) = ITreasury(treasury()).getRedeemPrice(tokenOut_);
        return _tokenOutput(tokenOut_, peggedTokenIn_, _redeemPrice, _unitPrice);
    }

    /// @inheritdoc IGateway
    function previewWithdraw(address tokenOut_, uint256 amountOut_) public view returns (uint256) {
        (uint256 _redeemPrice, uint256 _unitPrice) = ITreasury(treasury()).getRedeemPrice(tokenOut_);
        return _peggedTokenInput(tokenOut_, amountOut_, _redeemPrice, _unitPrice);
    }

    /// @inheritdoc IGateway
    function treasury() public view returns (address) {
        return _peggedToken().treasury();
    }

    /*/////////////////////////////////////////////////////////////
                        PRIVATE FUNCTIONS
    /////////////////////////////////////////////////////////////*/

    /**
     * @dev Handle token deposit and PeggedToken minting
     * @custom:validation Checks mint limit and rejects zero amounts and fee-on-transfer tokens
     */
    function _executeDeposit(address tokenIn_, uint256 amountIn_, uint256 peggedTokenOut_, address receiver_) private {
        if (amountIn_ == 0) revert AmountIsZero();
        _checkNotSanctioned(msg.sender);
        if (receiver_ != msg.sender) _checkNotSanctioned(receiver_);
        uint256 _maxMintable = maxMint();
        if (peggedTokenOut_ > _maxMintable) revert ExceededMaxMint(peggedTokenOut_, _maxMintable);

        address _treasury = treasury();

        uint256 _balanceBefore = IERC20(tokenIn_).balanceOf(_treasury);
        IERC20(tokenIn_).safeTransferFrom(msg.sender, _treasury, amountIn_);
        uint256 _balanceAfter = IERC20(tokenIn_).balanceOf(_treasury);
        if ((_balanceAfter - _balanceBefore) != amountIn_) revert FeeOnTransferToken(tokenIn_);

        ITreasury(_treasury).deposit(tokenIn_, amountIn_);
        IPeggedToken _token = _peggedToken();
        _token.mint(receiver_, peggedTokenOut_);

        emit Deposit(tokenIn_, amountIn_, peggedTokenOut_, receiver_);
    }

    /**
     * @dev Handle PeggedToken burning and token withdrawal
     * @custom:validation Checks maximum withdrawable amount from treasury
     */
    function _executeWithdraw(address tokenOut_, uint256 amountOut_, uint256 peggedTokenIn_, address receiver_)
        private
    {
        uint256 _maxWithdraw = _maxWithdrawable(tokenOut_);
        if (amountOut_ > _maxWithdraw) revert ExceededMaxWithdraw(amountOut_, _maxWithdraw);
        IPeggedToken _token = _peggedToken();
        _token.burnFrom(msg.sender, peggedTokenIn_);
        _checkAmoBacking();
        ITreasury(treasury()).withdraw(tokenOut_, amountOut_, receiver_);

        emit Withdraw(tokenOut_, amountOut_, peggedTokenIn_, receiver_);
    }

    /**
     * @dev Handle redeem or withdraw operation with claimable request check
     * @param tokenOut_ Token to receive
     * @param peggedTokenAmount_ Amount of peggedToken to burn
     * @param tokenAmount_ Amount of token to receive
     * @param receiver_ Address to receive tokens
     */
    function _handleRedeemOrWithdraw(
        address tokenOut_,
        uint256 peggedTokenAmount_,
        uint256 tokenAmount_,
        address receiver_
    ) private {
        _checkNotSanctioned(msg.sender);
        if (receiver_ != msg.sender) _checkNotSanctioned(receiver_);
        GatewayStorage storage $ = _getGatewayStorage();
        RedeemRequest storage _request = $.redeemRequests[msg.sender];

        // Check if user has a claimable request
        if (_request.claimableAt > 0 && block.timestamp >= _request.claimableAt) {
            // Use locked balance (handles both partial and full+excess cases)
            _processLockedRedeem(tokenOut_, peggedTokenAmount_, tokenAmount_, receiver_);
            return;
        }

        // No claimable request - instant redeem/withdraw
        _checkInstantRedeemAllowed();
        _executeWithdraw(tokenOut_, tokenAmount_, peggedTokenAmount_, receiver_);
    }

    /**
     * @dev Process redeem using locked balance (handles both partial and full+excess cases)
     * @param tokenOut_ Token to redeem for
     * @param peggedTokenToBurn_ Total amount of peggedToken to burn
     * @param tokenAmountOut_ Token amount to receive
     * @param receiver_ Address to receive tokens
     */
    function _processLockedRedeem(
        address tokenOut_,
        uint256 peggedTokenToBurn_,
        uint256 tokenAmountOut_,
        address receiver_
    ) private {
        GatewayStorage storage $ = _getGatewayStorage();
        IPeggedToken _token = $.peggedToken;

        // Validate treasury has sufficient withdrawable amount
        uint256 _maxWithdraw = _maxWithdrawable(tokenOut_);
        if (tokenAmountOut_ > _maxWithdraw) revert ExceededMaxWithdraw(tokenAmountOut_, _maxWithdraw);

        RedeemRequest storage _request = $.redeemRequests[msg.sender];
        uint256 _lockedAmount = _request.amountLocked;

        if (peggedTokenToBurn_ <= _lockedAmount) {
            // Case 1: Use only locked balance
            unchecked {
                _lockedAmount = _lockedAmount - peggedTokenToBurn_;
            }

            if (_lockedAmount == 0) {
                delete $.redeemRequests[msg.sender];
            } else {
                _request.amountLocked = _lockedAmount;
            }

            _token.burnFrom(address(this), peggedTokenToBurn_);
        } else {
            // Case 2: Use locked + wallet (excess requires instant redeem permission)
            _checkInstantRedeemAllowed();

            uint256 _excessAmount;
            unchecked {
                _excessAmount = peggedTokenToBurn_ - _lockedAmount;
            }

            delete $.redeemRequests[msg.sender];

            // Burn from both sources
            _token.burnFrom(address(this), _lockedAmount);
            _token.burnFrom(msg.sender, _excessAmount);
        }
        _checkAmoBacking();

        // Withdraw tokens from treasury
        ITreasury(treasury()).withdraw(tokenOut_, tokenAmountOut_, receiver_);
        emit Withdraw(tokenOut_, tokenAmountOut_, peggedTokenToBurn_, receiver_);
    }

    /**
     * @dev Calculate PeggedToken output for a given token amount considering price and fees
     * @param tokenIn_ Input token address
     * @param amountIn_ Input token amount
     * @param mintPrice_ Mint price from `Treasury.getMintPrice`
     * @param unitPrice_ Price unit from `Treasury.getMintPrice`
     * @return _peggedTokenOut Amount of PeggedToken to mint after applying price and fees
     * @custom:formula peggedTokenOut = amountIn * mintPrice * (1 - mintFee), mintPrice being par from the Treasury's
     *                peg floor up, else the oracle price
     */
    function _peggedTokenOutput(address tokenIn_, uint256 amountIn_, uint256 mintPrice_, uint256 unitPrice_)
        private
        view
        returns (uint256 _peggedTokenOut)
    {
        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _mintFee = $.mintFee[tokenIn_];
        uint256 _amountInAfterFee = _mintFee > 0 ? amountIn_.mulDiv((MAX_BPS - _mintFee), MAX_BPS) : amountIn_;
        uint256 _rawPeggedTokenAmount = _amountInAfterFee.mulDiv(mintPrice_, unitPrice_);
        // convert _rawPeggedTokenAmount into peggedToken decimal
        uint8 _decimals = $.peggedTokenDecimals;
        return _rawPeggedTokenAmount * 10 ** (_decimals - IERC20Metadata(tokenIn_).decimals());
    }

    /**
     * @dev Inverse of `_tokenOutput`, rounded up: the least PeggedToken input whose redemption gives at least
     * `amountOut_`
     */
    function _peggedTokenInput(address tokenOut_, uint256 amountOut_, uint256 redeemPrice_, uint256 unitPrice_)
        private
        view
        returns (uint256 _peggedTokenIn)
    {
        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _rawTokenAmount = amountOut_ * 10 ** ($.peggedTokenDecimals - IERC20Metadata(tokenOut_).decimals());
        uint256 _peggedTokenInAfterFee = _rawTokenAmount.mulDiv(redeemPrice_, unitPrice_, Math.Rounding.Ceil);
        uint256 _redeemFee = $.redeemFee[tokenOut_];
        return _redeemFee > 0
            ? _peggedTokenInAfterFee.mulDiv(MAX_BPS, MAX_BPS - _redeemFee, Math.Rounding.Ceil)
            : _peggedTokenInAfterFee;
    }

    /**
     * @dev Inverse of `_peggedTokenOutput`. Rounded down, the result mints at most `peggedTokenOut_`; rounded up, it
     * is the least input that mints at least `peggedTokenOut_`. Returns `type(uint256).max` when the result does not
     * fit.
     */
    function _tokenInput(
        address tokenIn_,
        uint256 peggedTokenOut_,
        uint256 mintPrice_,
        uint256 unitPrice_,
        Math.Rounding rounding_
    ) private view returns (uint256 _tokenAmountIn) {
        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _scale = 10 ** ($.peggedTokenDecimals - IERC20Metadata(tokenIn_).decimals());
        uint256 _rawPeggedTokenAmount =
            rounding_ == Math.Rounding.Ceil ? Math.ceilDiv(peggedTokenOut_, _scale) : peggedTokenOut_ / _scale;
        uint256 _amountInAfterFee = _mulDivOrMax(_rawPeggedTokenAmount, unitPrice_, mintPrice_, rounding_);
        uint256 _mintFee = $.mintFee[tokenIn_];
        return
            _mintFee > 0 ? _mulDivOrMax(_amountInAfterFee, MAX_BPS, MAX_BPS - _mintFee, rounding_) : _amountInAfterFee;
    }

    /**
     * @dev Calculate token output for a given PeggedToken input considering price and fees
     * @param tokenOut_ Output token address
     * @param peggedTokenIn_ Input PeggedToken amount
     * @param redeemPrice_ Redeem price from `Treasury.getRedeemPrice`
     * @param unitPrice_ Price unit from `Treasury.getRedeemPrice`
     * @return _tokenAmountOut Token amount after price and fee adjustments
     * @custom:formula tokenOut = peggedTokenIn / redeemPrice * (1 - redeemFee), redeemPrice being par up to the
     *                Treasury's peg ceiling, else the oracle price
     */
    function _tokenOutput(address tokenOut_, uint256 peggedTokenIn_, uint256 redeemPrice_, uint256 unitPrice_)
        private
        view
        returns (uint256 _tokenAmountOut)
    {
        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _redeemFee = $.redeemFee[tokenOut_];
        uint256 _peggedTokenInAfterFee =
            _redeemFee > 0 ? peggedTokenIn_.mulDiv((MAX_BPS - _redeemFee), MAX_BPS) : peggedTokenIn_;
        uint256 _rawTokenAmount = _peggedTokenInAfterFee.mulDiv(unitPrice_, redeemPrice_);
        // convert _rawTokenAmount to token_ decimal
        uint8 _decimals = $.peggedTokenDecimals;
        return _rawTokenAmount / 10 ** (_decimals - IERC20Metadata(tokenOut_).decimals());
    }

    /// @dev `x_ * y_ / d_` saturated at `type(uint256).max`
    function _mulDivOrMax(uint256 x_, uint256 y_, uint256 d_, Math.Rounding rounding_) private pure returns (uint256) {
        (uint256 _high,) = Math.mul512(x_, y_);
        return _high >= d_ ? type(uint256).max : x_.mulDiv(y_, d_, rounding_);
    }

    /**
     * @dev Execution limit: book value from `Treasury.withdrawable`, reverts if the redeem price check fails
     */
    function _maxWithdrawable(address tokenOut_) private view returns (uint256) {
        uint256 _redeemable = _redeemableSupply(_getGatewayStorage());
        if (_redeemable == 0) return 0;
        return Math.min(ITreasury(treasury()).withdrawable(tokenOut_), previewRedeem(tokenOut_, _redeemable));
    }

    /**
     * @dev Reverts if a redemption burn left totalSupply below amoSupply. AMO-minted tokens are backed by the
     * AMO position, not the reserve, and are retired via burnFromAMO. Only the Gateway burns PeggedToken, so
     * checking every redemption keeps amoSupply <= totalSupply, which maxMint, Treasury and YieldManager rely on.
     * Note: amoSupply is meant to stay a very small fraction of totalSupply, and governance sizes amoMintLimit
     * (and unwinds the AMO via burnFromAMO) as totalSupply changes. Reaching this revert is therefore unlikely;
     * it guards the edge case where redemptions paid from unharvested yield would push supply below amoSupply.
     * Governor is supposed to react quickly as totalSupply approaches amoSupply.
     */
    function _checkAmoBacking() private view {
        GatewayStorage storage $ = _getGatewayStorage();
        uint256 _totalSupply = $.peggedToken.totalSupply();
        uint256 _amoSupply = $.amoSupply;
        if (_totalSupply < _amoSupply) revert BurnBelowAmoSupply(_totalSupply, _amoSupply);
    }

    /**
     * @dev Check if instant redeem is allowed for the caller
     * @dev Reverts if delay is enabled and caller is not whitelisted
     */
    function _checkInstantRedeemAllowed() private view {
        GatewayStorage storage $ = _getGatewayStorage();
        if ($.withdrawalDelayEnabled && !$.instantRedeemWhitelist.contains(msg.sender)) {
            revert CallerNotWhitelisted(msg.sender);
        }
    }

    /// @dev Reverts with Treasury's Sanctioned if `account_` is on the Treasury's sanctions list
    function _checkNotSanctioned(address account_) private view {
        ITreasury(treasury()).checkNotSanctioned(account_);
    }

    /// @dev Helper function to get peggedToken from storage
    function _peggedToken() private view returns (IPeggedToken) {
        return _getGatewayStorage().peggedToken;
    }

    /// @dev Supply redemptions may burn: totalSupply above outstanding AMO debt
    function _redeemableSupply(GatewayStorage storage $) private view returns (uint256) {
        uint256 _totalSupply = $.peggedToken.totalSupply();
        uint256 _amoSupply = $.amoSupply;
        return _totalSupply > _amoSupply ? _totalSupply - _amoSupply : 0;
    }

    function _requireRole(bytes32 role_) private view {
        if (!ITreasury(treasury()).hasRole(role_, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, role_);
        }
    }

    function _getGatewayStorage() private pure returns (GatewayStorage storage $) {
        bytes32 _location = _GATEWAY_STORAGE_LOCATION;
        assembly {
            $.slot := _location
        }
    }
}
