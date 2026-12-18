import {DeployFunction} from 'hardhat-deploy/types'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable, grantRoleIfNeeded, ContractAliases} from '../../../helpers'
import {YieldManagerConfig} from '../../../config'

const {PeggedToken, Treasury, YieldDistributor, YieldManager} = ContractAliases

/**
 * Deploy YieldManager for VUSD: non-upgradeable keeper periphery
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
  const {maxAprBps, absoluteCap} = YieldManagerConfig.vusd

  const {address: peggedTokenAddress} = await get(PeggedToken)
  const {address: yieldDistributorAddress} = await get(YieldDistributor)
  const previous = await getOrNull(YieldManager)
  const previousAddress = previous?.address
  const redeploy = !!previous && !previous.abi.some((f: {name?: string}) => f.name === 'maxAprBps')

  const {address: yieldManagerAddress} = await deployNonUpgradeable(
    hre,
    YieldManager,
    [peggedTokenAddress, yieldDistributorAddress, maxAprBps, absoluteCap],
    undefined,
    redeploy
  )

  const ummRole = await read(Treasury, 'UMM_ROLE')
  const distributorRole = await read(YieldDistributor, 'DISTRIBUTOR_ROLE')
  await grantRoleIfNeeded(hre, Treasury, ummRole, yieldManagerAddress)
  await grantRoleIfNeeded(hre, YieldDistributor, distributorRole, yieldManagerAddress)

  if (previousAddress && previousAddress !== yieldManagerAddress) {
    // Not revoked here: that would be instant, while the grants above may be delayed, and yield stops in between
    console.log(`Once ${yieldManagerAddress} has both roles, revoke them from ${previousAddress}:`)
    console.log(`  UMM_ROLE on ${Treasury}, DISTRIBUTOR_ROLE on ${YieldDistributor}`)
  }
}

// No `dependencies`: this is an incremental script; running dependency scripts would redeploy
// drifted contracts. `get()` reads the existing artifacts instead.
func.tags = [YieldManager]

export default func
