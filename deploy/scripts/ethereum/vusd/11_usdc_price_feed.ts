import {DeployFunction} from 'hardhat-deploy/types'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable, ContractAliases} from '../../../helpers'
import Address from '../../../helpers/address'

const {UsdcCurveEmaFeed, UsdcPriceFeed} = ContractAliases

/**
 * Deploy the USDC/USD feed: min(Chainlink USDC/USD, Curve EMA USDC/PYUSD x Chainlink PYUSD/USD).
 * Reverts if the Curve leg is more than 1% (100 bps) below the Chainlink leg.
 *
 * - Chainlink leg: Chainlink USDC/USD
 * - Curve leg:     EMA of USDC (coin 1) in PYUSD (coin 0) from the PYUSD/USDC pool, times Chainlink PYUSD/USD
 *
 * Deploy only. Wire it with `updateOracle(USDC, UsdcPriceFeed, 90000)` from the Safe.
 */
const func: DeployFunction = async (hre: HardhatRuntimeEnvironment) => {
  if (['hardhat'].includes(hre.network.name)) {
    console.log('Skipping UsdcPriceFeed on local network (mainnet addresses not available)')
    return
  }

  const {address: curveLeg} = await deployNonUpgradeable(
    hre,
    UsdcCurveEmaFeed,
    [Address.CURVE_PYUSD_USDC_POOL, Address.USDC, 1, Address.PYUSD, 0, Address.CHAINLINK_PYUSD_USD_FEED],
    'CurveStableSwapNGEmaFeedAdapter'
  )

  await deployNonUpgradeable(
    hre,
    UsdcPriceFeed,
    [Address.CHAINLINK_USDC_USD_FEED, curveLeg, 18, 100],
    'MinPriceFeedAdapter'
  )
}

func.tags = [UsdcPriceFeed]

export default func
