import {DeployFunction} from 'hardhat-deploy/types'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable, ContractAliases} from '../../../helpers'
import Address from '../../../helpers/address'

const {FrxUsdCurveEmaFeed, FrxUsdPriceFeed} = ContractAliases

/**
 * Deploy the frxUSD/USD feed: min(Chainlink frxUSD/USD, Curve EMA frxUSD/crvUSD x Chainlink crvUSD/USD).
 * Reverts if the Curve leg is more than 1% (100 bps) below the Chainlink leg.
 *
 * - Chainlink leg: Chainlink frxUSD/USD
 * - Curve leg:     EMA of frxUSD (coin 0) in crvUSD (coin 1) from the frxUSD/crvUSD pool, times Chainlink crvUSD/USD
 *
 * Deploy only. Wire it with `updateOracle(frxUSD, FrxUsdPriceFeed, 90000)` from the Safe.
 */
const func: DeployFunction = async (hre: HardhatRuntimeEnvironment) => {
  if (['hardhat'].includes(hre.network.name)) {
    console.log('Skipping FrxUsdPriceFeed on local network (mainnet addresses not available)')
    return
  }

  const {address: curveLeg} = await deployNonUpgradeable(
    hre,
    FrxUsdCurveEmaFeed,
    [Address.CURVE_FRXUSD_CRVUSD_POOL, Address.FRXUSD, 0, Address.CRVUSD, 1, Address.CHAINLINK_CRVUSD_USD_FEED],
    'CurveStableSwapNGEmaFeedAdapter'
  )

  await deployNonUpgradeable(
    hre,
    FrxUsdPriceFeed,
    [Address.CHAINLINK_FRXUSD_USD_FEED, curveLeg, 18, 100],
    'MinPriceFeedAdapter'
  )
}

func.tags = [FrxUsdPriceFeed]

export default func
