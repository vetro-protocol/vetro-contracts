// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AggregatorV2V3Interface} from "@chainlink/contracts/interfaces/feeds/AggregatorV2V3Interface.sol";
import {CurveStableSwapNGEmaFeedAdapter} from "src/CurveStableSwapNGEmaFeedAdapter.sol";
import {DerivedPriceFeedAdapter} from "src/DerivedPriceFeedAdapter.sol";
import {MinPriceFeedAdapter} from "src/MinPriceFeedAdapter.sol";
import {ICurveStableSwapNG} from "src/interfaces/curve/ICurveStableSwapNG.sol";
import {Gateway} from "src/Gateway.sol";
import {Treasury} from "src/Treasury.sol";
import {
    BTC_USD_FEED,
    CBBTC_USD_FEED,
    USDC,
    USDC_USD_FEED,
    VETRO_GOVERNOR,
    VUSD_TREASURY,
    VUSD_GATEWAY,
    VETBTC_TREASURY,
    VETBTC_GATEWAY
} from "test/helpers/Address.ethereum.sol";

/// @dev The oracle switch for both live stacks, with the feeds built as the deploy scripts build them:
///      vetBTC: WBTC at a fixed 1.0, cbBTC and hemiBTC on WBTC-priced min feeds (vetbtc scripts 01, 10 and 11);
///      VUSD: USDT, USDC and frxUSD on min(Chainlink, Curve EMA x Chainlink quote) with a 100 bps bound
///      (vusd scripts 10 to 12), all at a 90000 s stale period.
contract PriceFeedSwitchForkTest is Test {
    using SafeERC20 for IERC20;

    /// @dev Every feed answers here: the cbBTC Chainlink leg is below its EMA, the VUSD gaps are under 10 bps
    uint256 constant FORK_BLOCK = 26586505;
    uint256 constant STALE_PERIOD = 90000;
    uint256 constant VUSD_MAX_DEVIATION = 100; // bps

    // Tokens
    address constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address constant PYUSD = 0x6c3ea9036406852006290770BEdFcAbA0e23A0e8;
    address constant FRXUSD = 0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29;
    address constant CRVUSD = 0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E;
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant HEMIBTC = 0x06ea695B91700071B161A434fED42D1DcbAD9f00;

    // Chainlink
    AggregatorV2V3Interface constant USDT_USD = AggregatorV2V3Interface(0x3E7d1eAB13ad0104d2750B8863b489D65364e32D);
    AggregatorV2V3Interface constant USDC_USD = AggregatorV2V3Interface(USDC_USD_FEED);
    AggregatorV2V3Interface constant PYUSD_USD = AggregatorV2V3Interface(0x8f1dF6D7F2db73eECE86a18b4381F4707b918FB1);
    AggregatorV2V3Interface constant FRXUSD_USD = AggregatorV2V3Interface(0x9B4a96210bc8D9D55b1908B465D8B0de68B7fF83);
    AggregatorV2V3Interface constant CRVUSD_USD = AggregatorV2V3Interface(0xEEf0C605546958c1f899b6fB336C20671f9cD49F);
    AggregatorV2V3Interface constant WBTC_BTC = AggregatorV2V3Interface(0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23);
    AggregatorV2V3Interface constant HEMIBTC_BTC_RATE =
        AggregatorV2V3Interface(0x7Ff41654D1551F01E622e2b1050EA027a3A6C9dc);
    AggregatorV2V3Interface constant WBTC_UNIT = AggregatorV2V3Interface(0x032A35daDA672B394525881f789a3B4E7734C76C);

    // Curve StableSwap-NG pools
    ICurveStableSwapNG constant USDC_USDT_POOL = ICurveStableSwapNG(0x4f493B7dE8aAC7d55F71853688b1F7C8F0243C85);
    ICurveStableSwapNG constant PYUSD_USDC_POOL = ICurveStableSwapNG(0x383E6b4437b59fff47B619CBA855CA29342A8559);
    ICurveStableSwapNG constant FRXUSD_CRVUSD_POOL = ICurveStableSwapNG(0x13e12BB0E6A2f1A3d6901a59a9d585e89A6243e1);
    ICurveStableSwapNG constant BTC_POOL = ICurveStableSwapNG(0x66039342C66760874047c36943B1e2d8300363BB);

    Treasury constant VUSD_T = Treasury(VUSD_TREASURY);
    Gateway constant VUSD_G = Gateway(VUSD_GATEWAY);
    Treasury constant VETBTC_T = Treasury(VETBTC_TREASURY);
    Gateway constant VETBTC_G = Gateway(VETBTC_GATEWAY);

    MinPriceFeedAdapter usdtFeed;
    MinPriceFeedAdapter usdcFeed;
    MinPriceFeedAdapter frxUsdFeed;
    MinPriceFeedAdapter cbBtcFeed;
    MinPriceFeedAdapter hemiBtcFeed;

    address alice = makeAddr("alice");

    function setUp() public {
        vm.createSelectFork("ethereum", FORK_BLOCK);

        // vusd scripts 10 to 12
        usdtFeed = new MinPriceFeedAdapter(
            USDT_USD,
            new CurveStableSwapNGEmaFeedAdapter(USDC_USDT_POOL, USDT, 1, USDC, 0, USDC_USD),
            18,
            VUSD_MAX_DEVIATION
        );
        usdcFeed = new MinPriceFeedAdapter(
            USDC_USD,
            new CurveStableSwapNGEmaFeedAdapter(PYUSD_USDC_POOL, USDC, 1, PYUSD, 0, PYUSD_USD),
            18,
            VUSD_MAX_DEVIATION
        );
        frxUsdFeed = new MinPriceFeedAdapter(
            FRXUSD_USD,
            new CurveStableSwapNGEmaFeedAdapter(FRXUSD_CRVUSD_POOL, FRXUSD, 0, CRVUSD, 1, CRVUSD_USD),
            18,
            VUSD_MAX_DEVIATION
        );

        // vetbtc scripts 01, 10 and 11. Script 01 replaces the live cbBTC/BTC adapter, which predates per-source
        // max ages, so the cbBTC Chainlink leg wraps a new one.
        AggregatorV2V3Interface _cbBtcBtc = new DerivedPriceFeedAdapter(
            AggregatorV2V3Interface(CBBTC_USD_FEED), AggregatorV2V3Interface(BTC_USD_FEED), 8, 25 hours, 4500
        );
        cbBtcFeed = new MinPriceFeedAdapter(
            new DerivedPriceFeedAdapter(_cbBtcBtc, WBTC_BTC, 8, 25 hours, 25 hours),
            new CurveStableSwapNGEmaFeedAdapter(BTC_POOL, CBBTC, 1, WBTC, 0, WBTC_UNIT),
            18,
            200
        );
        hemiBtcFeed = new MinPriceFeedAdapter(
            new DerivedPriceFeedAdapter(HEMIBTC_BTC_RATE, WBTC_BTC, 18, 25 hours, 25 hours),
            new CurveStableSwapNGEmaFeedAdapter(BTC_POOL, HEMIBTC, 2, WBTC, 0, WBTC_UNIT),
            18,
            250
        );
    }

    function _answer(AggregatorV2V3Interface feed_) private view returns (int256 _price, uint256 _updatedAt) {
        (, _price,, _updatedAt,) = feed_.latestRoundData();
    }

    /// @dev Chainlink answer scaled from 8 to 18 decimals
    function _chainlink18(AggregatorV2V3Interface feed_) private view returns (int256) {
        (int256 _price,) = _answer(feed_);
        return _price * 1e10;
    }

    function _switchAll() private {
        vm.startPrank(VETRO_GOVERNOR);
        VETBTC_T.updateOracle(WBTC, address(WBTC_UNIT), STALE_PERIOD);
        VETBTC_T.updateOracle(CBBTC, address(cbBtcFeed), STALE_PERIOD);
        VETBTC_T.updateOracle(HEMIBTC, address(hemiBtcFeed), STALE_PERIOD);
        VUSD_T.updateOracle(USDT, address(usdtFeed), STALE_PERIOD);
        VUSD_T.updateOracle(USDC, address(usdcFeed), STALE_PERIOD);
        VUSD_T.updateOracle(FRXUSD, address(frxUsdFeed), STALE_PERIOD);
        // Test-only: lets the redeem leg run without waiting out the withdrawal delay
        VETBTC_G.addToInstantRedeemWhitelist(alice);
        VUSD_G.addToInstantRedeemWhitelist(alice);
        vm.stopPrank();
    }

    /// @dev Deposits `amount_`, redeems half the minted tokens, and checks neither leg pays more than par
    function _roundTrip(Gateway gateway_, address token_, uint256 amount_, uint256 toPegged_) private {
        deal(token_, alice, amount_);
        vm.startPrank(alice);
        IERC20(token_).forceApprove(address(gateway_), amount_);
        uint256 _minted = gateway_.deposit(token_, amount_, 0, alice);
        uint256 _out = gateway_.redeem(token_, _minted / 2, 0, alice);
        vm.stopPrank();

        assertGt(_minted, 0, "minted");
        assertLe(_minted, amount_ * toPegged_, "minted above par");
        assertGt(_out, 0, "redeemed");
        assertLe(_out, amount_ / 2, "redeemed more than deposited");
    }

    /// @notice Each VUSD feed returns the lower of Chainlink and its Curve leg
    function test_vusdFeeds_returnLowerOfLegs() public view {
        MinPriceFeedAdapter[3] memory _feeds = [usdtFeed, usdcFeed, frxUsdFeed];
        for (uint256 i; i < 3; ++i) {
            (int256 _chainlink,) = _answer(_feeds[i].feedA());
            (int256 _curve,) = _answer(_feeds[i].feedB());
            (int256 _price,) = _answer(_feeds[i]);
            int256 _chainlinkScaled = _chainlink * 1e10;
            assertEq(_price, _chainlinkScaled < _curve ? _chainlinkScaled : _curve);
            // Both legs are near par
            assertApproxEqRel(_price, 1e18, 0.002e18);
        }
    }

    /// @notice Each Chainlink address is the feed it is named for: every USD stablecoin feed reads about 1.0, so the
    ///         price checks alone would not catch a swapped address
    function test_chainlinkFeeds_identity() public view {
        assertEq(USDT_USD.description(), "USDT / USD");
        assertEq(USDC_USD.description(), "USDC / USD");
        assertEq(PYUSD_USD.description(), "PYUSD / USD");
        assertEq(FRXUSD_USD.description(), "frxUSD / USD");
        assertEq(CRVUSD_USD.description(), "CRVUSD / USD");
    }

    /// @notice The Curve leg prices the base coin through the quote feed: EMA(base/quote) x quote/USD
    function test_vusdFeeds_curveLegs() public view {
        // USDT is coin 1 of USDC/USDT: EMA(USDT/USDC) = price_oracle(0)
        (int256 _usdt,) = _answer(usdtFeed.feedB());
        assertEq(uint256(_usdt), USDC_USDT_POOL.price_oracle(0) * uint256(_chainlink18(USDC_USD)) / 1e18);

        // USDC is coin 1 of PYUSD/USDC: EMA(USDC/PYUSD) = price_oracle(0)
        (int256 _usdc,) = _answer(usdcFeed.feedB());
        assertEq(uint256(_usdc), PYUSD_USDC_POOL.price_oracle(0) * uint256(_chainlink18(PYUSD_USD)) / 1e18);

        // frxUSD is coin 0 of frxUSD/crvUSD: EMA(frxUSD/crvUSD) = 1 / price_oracle(0)
        (int256 _frxUsd,) = _answer(frxUsdFeed.feedB());
        uint256 _ratio = 1e36 / FRXUSD_CRVUSD_POOL.price_oracle(0);
        assertEq(uint256(_frxUsd), _ratio * uint256(_chainlink18(CRVUSD_USD)) / 1e18);
    }

    /// @notice A Chainlink premium of up to 100 bps over the Curve leg prices at the Curve leg; past it the feed stops
    function test_vusdFeeds_boundAt100Bps() public {
        (int256 _curve,) = _answer(usdtFeed.feedB());
        (uint80 _roundId,,, uint256 _updatedAt, uint80 _answeredInRound) = USDT_USD.latestRoundData();

        // Chainlink exactly 100 bps above the Curve leg (8 decimals, rounded down so the gap stays inside)
        int256 _atBound = (_curve * 10_000 / int256(10_000 - VUSD_MAX_DEVIATION)) / 1e10;
        vm.mockCall(
            address(USDT_USD),
            abi.encodeWithSelector(USDT_USD.latestRoundData.selector),
            abi.encode(_roundId, _atBound, _updatedAt, _updatedAt, _answeredInRound)
        );
        (int256 _price,) = _answer(usdtFeed);
        assertEq(_price, _curve);

        // One more bps past it
        int256 _pastBound = (_curve * 10_000 / int256(10_000 - VUSD_MAX_DEVIATION - 1)) / 1e10;
        vm.mockCall(
            address(USDT_USD),
            abi.encodeWithSelector(USDT_USD.latestRoundData.selector),
            abi.encode(_roundId, _pastBound, _updatedAt, _updatedAt, _answeredInRound)
        );
        vm.expectRevert(MinPriceFeedAdapter.MaxDeviationExceeded.selector);
        usdtFeed.latestRoundData();
    }

    /// @notice A min feed is as old as its older source, so 90000 s covers both 24 h heartbeats
    function test_vusdFeeds_staleAfter90000() public {
        _switchAll();
        (, uint256 _updatedAt) = _answer(usdcFeed);
        (, uint256 _chainlinkAt) = _answer(USDC_USD);
        (, uint256 _quoteAt) = _answer(PYUSD_USD);
        assertEq(_updatedAt, _chainlinkAt < _quoteAt ? _chainlinkAt : _quoteAt);

        vm.warp(_updatedAt + STALE_PERIOD - 1);
        VUSD_T.getPrice(USDC);
        vm.warp(_updatedAt + STALE_PERIOD);
        vm.expectRevert(abi.encodeWithSelector(Treasury.StalePrice.selector, address(usdcFeed)));
        VUSD_T.getPrice(USDC);
    }

    /// @notice After the switch both reserves price, and every token mints and redeems without paying above par
    function test_switchAll_mintAndRedeem() public {
        _switchAll();
        VUSD_T.reserve();
        VETBTC_T.reserve();

        _roundTrip(VUSD_G, USDT, 100e6, 1e12);
        _roundTrip(VUSD_G, USDC, 100e6, 1e12);
        _roundTrip(VUSD_G, FRXUSD, 100e18, 1);
        _roundTrip(VETBTC_G, WBTC, 0.01e8, 1e10);
        _roundTrip(VETBTC_G, CBBTC, 0.01e8, 1e10);
        _roundTrip(VETBTC_G, HEMIBTC, 0.01e8, 1e10);
    }

    /// @notice The Treasuries hold the oracles, stale period and bounds the batch sets. The feeds here mirror the
    ///         deploy scripts by hand, so this does not catch drift between the two.
    function test_switchAll_config() public {
        _switchAll();
        address[3] memory _vusdTokens = [USDT, USDC, FRXUSD];
        address[3] memory _vusdFeeds = [address(usdtFeed), address(usdcFeed), address(frxUsdFeed)];
        for (uint256 i; i < 3; ++i) {
            (, address _oracle, uint256 _stalePeriod,,,) = VUSD_T.tokenConfig(_vusdTokens[i]);
            assertEq(_oracle, _vusdFeeds[i]);
            assertEq(_stalePeriod, STALE_PERIOD);
            assertEq(MinPriceFeedAdapter(_oracle).maxDeviation(), VUSD_MAX_DEVIATION);
        }
        (, address _wbtcOracle,,,,) = VETBTC_T.tokenConfig(WBTC);
        assertEq(_wbtcOracle, address(WBTC_UNIT));
        assertEq(cbBtcFeed.maxDeviation(), 200);
        assertEq(hemiBtcFeed.maxDeviation(), 250);
    }
}
