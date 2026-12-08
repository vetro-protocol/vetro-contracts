import {DeployFunction} from 'hardhat-deploy/types'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable, ContractAliases} from '../../../helpers'
import Address from '../../../helpers/address'

const {
  DerivedPriceFeedAdapter,
  FixedPriceFeedAdapter,
  CbBtcWbtcChainlinkFeed,
  CbBtcWbtcCurveEmaFeed,
  CbBtcWbtcPriceFeed,
} = ContractAliases

/**
 * Deploy the cbBTC/WBTC feed: min(Chainlink cbBTC/WBTC, Curve EMA cbBTC/WBTC). Reverts if the Curve leg is more than
 * 1.5% (150 bps) below the Chainlink leg. Measure the gap between the legs again before deploy.
 *
 * - Chainlink leg: the deployed cbBTC/BTC DerivedPriceFeedAdapter ÷ Chainlink WBTC/BTC
 * - Curve leg:     EMA of cbBTC (coin 1) in WBTC (coin 0), times the fixed 1.0 feed
 *
 * Deploy only. Wire it with `updateOracle(cbBTC, CbBtcWbtcPriceFeed, 90000)` from the Safe.
 */
const func: DeployFunction = async (hre: HardhatRuntimeEnvironment) => {
  if (['hardhat'].includes(hre.network.name)) {
    console.log('Skipping CbBtcWbtcPriceFeed on local network (mainnet addresses not available)')
    return
  }

  const {get} = hre.deployments
  const {address: cbBtcBtcFeed} = await get(DerivedPriceFeedAdapter)
  const {address: wbtcUnitFeed} = await get(FixedPriceFeedAdapter)

  const {address: chainlinkLeg} = await deployNonUpgradeable(
    hre,
    CbBtcWbtcChainlinkFeed,
    // maxAgeBase_: the cbBTC/BTC adapter checks each of its sources, so use its longest max age
    // maxAgeQuote_: WBTC/BTC, 24h heartbeat + 1h
    [cbBtcBtcFeed, Address.CHAINLINK_WBTC_BTC_FEED, 8, 25 * 3600, 25 * 3600],
    'DerivedPriceFeedAdapter'
  )

  const {address: curveLeg} = await deployNonUpgradeable(
    hre,
    CbBtcWbtcCurveEmaFeed,
    [Address.CURVE_WBTC_CBBTC_HEMIBTC_POOL, Address.CBBTC, 1, Address.WBTC, 0, wbtcUnitFeed],
    'CurveStableSwapNGEmaFeedAdapter'
  )

  await deployNonUpgradeable(hre, CbBtcWbtcPriceFeed, [chainlinkLeg, curveLeg, 18, 150], 'MinPriceFeedAdapter')
}

func.tags = [CbBtcWbtcPriceFeed]
func.dependencies = [DerivedPriceFeedAdapter, FixedPriceFeedAdapter]

export default func
