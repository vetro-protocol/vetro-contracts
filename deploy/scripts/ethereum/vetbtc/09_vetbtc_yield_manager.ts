import {DeployFunction} from 'hardhat-deploy/types'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable, grantRoleIfNeeded, ContractAliases} from '../../../helpers'
import {YieldManagerConfig} from '../../../config'

const {VetBTC, VetBTCTreasury, VetBTCYieldDistributor, VetBTCYieldManager, YieldManager} = ContractAliases

/**
 * Deploy YieldManager for vetBTC: non-upgradeable keeper periphery
 *
 * Replaces a deployment that predates the APR cap (no `maxAprBps` in its ABI) and keeps any other. Queues
 * UMM_ROLE (Treasury) and DISTRIBUTOR_ROLE (YieldDistributor) for it. Revoking both from a replaced deployment is a
 * manual step, for when the new one has them.
 *
 * Requires a YieldDistributor whose `distribute` pulls accrued yield first (else it reverts
 * DripExceedsCap), so deploy with its tags: `--tags YieldDistributor,VetBTCYieldDistributor,
 * YieldManager,VetBTCYieldManager`, then `--tags MultisigTxs`.
 */
const func: DeployFunction = async (hre: HardhatRuntimeEnvironment) => {
  const {deployments} = hre
  const {get, getOrNull, read} = deployments
  const {maxAprBps, absoluteCap} = YieldManagerConfig.vetBTC

  const {address: vetBTCAddress} = await get(VetBTC)
  const {address: yieldDistributorAddress} = await get(VetBTCYieldDistributor)
  const previous = await getOrNull(VetBTCYieldManager)
  const previousAddress = previous?.address
  const redeploy = !!previous && !previous.abi.some((f: {name?: string}) => f.name === 'maxAprBps')

  // alias differs from the contract name, so pass the artifact explicitly
  const {address: yieldManagerAddress} = await deployNonUpgradeable(
    hre,
    VetBTCYieldManager,
    [vetBTCAddress, yieldDistributorAddress, maxAprBps, absoluteCap],
    YieldManager,
    redeploy
  )

  const ummRole = await read(VetBTCTreasury, 'UMM_ROLE')
  const distributorRole = await read(VetBTCYieldDistributor, 'DISTRIBUTOR_ROLE')
  await grantRoleIfNeeded(hre, VetBTCTreasury, ummRole, yieldManagerAddress)
  await grantRoleIfNeeded(hre, VetBTCYieldDistributor, distributorRole, yieldManagerAddress)

  if (previousAddress && previousAddress !== yieldManagerAddress) {
    // Not revoked here: that would be instant, while the grants above may be delayed, and yield stops in between
    console.log(`Once ${yieldManagerAddress} has both roles, revoke them from ${previousAddress}:`)
    console.log(`  UMM_ROLE on ${VetBTCTreasury}, DISTRIBUTOR_ROLE on ${VetBTCYieldDistributor}`)
  }
}

// No `dependencies`: this is an incremental script; running dependency scripts would redeploy
// drifted contracts. `get()` reads the existing artifacts instead.
func.tags = [VetBTCYieldManager]

export default func
