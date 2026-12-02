import {DeployFunction} from 'hardhat-deploy/types'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable, ContractAliases} from '../../../helpers'
import Address from '../../../helpers/address'

const {DerivedPriceFeedAdapter} = ContractAliases

const func: DeployFunction = async (hre: HardhatRuntimeEnvironment) => {
  // Deploy DerivedPriceFeedAdapter to derive cbBTC/BTC price from Chainlink feeds:
  // - baseFeed:  cbBTC/USD
  // - quoteFeed: BTC/USD
  // The live Treasury keeps the old adapter until the Safe calls `updateOracle()`.
  const previous = await hre.deployments.getOrNull(DerivedPriceFeedAdapter)
  const redeploy = !!previous && !previous.abi.some((f: {name?: string}) => f.name === 'maxAgeBase')

  await deployNonUpgradeable(
    hre,
    DerivedPriceFeedAdapter,
    [
      Address.CHAINLINK_CBBTC_USD_FEED,
      Address.CHAINLINK_BTC_USD_FEED,
      8, // decimals_  (output precision, min 8)
      25 * 3600, // maxAgeBase_  (cbBTC/USD: 24h heartbeat + 1h)
      4500, // maxAgeQuote_ (BTC/USD: 1h heartbeat + 15min)
    ],
    undefined,
    redeploy
  )
}

func.tags = [DerivedPriceFeedAdapter]

export default func
