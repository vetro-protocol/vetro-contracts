import {DeployFunction} from 'hardhat-deploy/types'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable, ContractAliases} from '../../../helpers'
import Address from '../../../helpers/address'

const {UsdtCurveEmaFeed, UsdtPriceFeed} = ContractAliases

/**
 * Deploy the USDT/USD feed: min(Chainlink USDT/USD, Curve EMA USDT/USDC x Chainlink USDC/USD).
 * Reverts if the Curve leg is more than 1% (100 bps) below the Chainlink leg.
 *
 * - Chainlink leg: Chainlink USDT/USD
 * - Curve leg:     EMA of USDT (coin 1) in USDC (coin 0) from the USDC/USDT pool, times Chainlink USDC/USD
 *
 * Deploy only. Wire it with `updateOracle(USDT, UsdtPriceFeed, 90000)` from the Safe.
 */
const func: DeployFunction = async (hre: HardhatRuntimeEnvironment) => {
  if (['hardhat'].includes(hre.network.name)) {
    console.log('Skipping UsdtPriceFeed on local network (mainnet addresses not available)')
    return
  }

  const {address: curveLeg} = await deployNonUpgradeable(
    hre,
    UsdtCurveEmaFeed,
    [Address.CURVE_USDC_USDT_POOL, Address.USDT, 1, Address.USDC, 0, Address.CHAINLINK_USDC_USD_FEED],
    'CurveStableSwapNGEmaFeedAdapter'
  )

  await deployNonUpgradeable(
    hre,
    UsdtPriceFeed,
    [Address.CHAINLINK_USDT_USD_FEED, curveLeg, 18, 100],
    'MinPriceFeedAdapter'
  )
}

func.tags = [UsdtPriceFeed]

export default func
