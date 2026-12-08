import chalk from 'chalk'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable} from '.'
import {getImplementation} from './eip1967'
import {queuedMultiSigTxs, saveForMultiSigBatchExecution} from './gnosis-safe'
import Address from './address'

const {log} = console

interface SanctionsListAliases {
  listAlias: string
  peggedTokenAlias: string
  treasuryAlias: string
  stakingVault: {alias: string; contract: string}
}

/**
 * The StakingVault screens only through the list, so the list must not go live while the vault still runs code that
 * ignores it.
 */
const assertVaultUpgraded = async (
  hre: HardhatRuntimeEnvironment,
  {alias, contract}: {alias: string; contract: string}
) => {
  const {get, fetchIfDifferent} = hre.deployments
  const {deployer} = await hre.getNamedAccounts()
  const sameAddress = (a: string, b: string) => a.toLowerCase() === b.toLowerCase()
  const {address: proxy} = await get(`${alias}_Proxy`)
  // The artifact can still record the live implementation when the vault script skipped, so it must also match the
  // compiled code
  const implementationAlias = `${contract}_Implementation`
  const {differences} = await fetchIfDifferent(implementationAlias, {contract, from: deployer})
  const {address: recorded} = await get(implementationAlias)
  if (!differences && sameAddress(await getImplementation(hre.ethers.provider, proxy), recorded)) return
  const {address: proxyAdmin} = await get(`${alias}_ProxyAdmin`)
  if (queuedMultiSigTxs().some(({to}) => sameAddress(to, proxyAdmin))) return
  throw Error(`${alias} still runs code without the sanctions check and this run did not queue its upgrade`)
}

/**
 * Deploys the SanctionsList for a PeggedToken (blacklist + RedStone oracle) and sets it on its Treasury, which the
 * Gateway and StakingVault check.
 *
 * They check the blacklist only through this list, so `updateSanctionsList` is queued in the same Safe batch as their
 * upgrade.
 */
export const deploySanctionsList = async (
  hre: HardhatRuntimeEnvironment,
  {listAlias, peggedTokenAlias, treasuryAlias, stakingVault}: SanctionsListAliases
): Promise<void> => {
  await assertVaultUpgraded(hre, stakingVault)

  const {get, read, execute, catchUnknownSigner} = hre.deployments
  const {getAddress} = hre.ethers.utils

  const oracle = Address.REDSTONE_SANCTIONS_ORACLE
  if (!oracle) throw Error('REDSTONE_SANCTIONS_ORACLE is not configured for this network in deploy/config.ts')

  const {address: peggedToken} = await get(peggedTokenAlias)
  const {address: list} = await deployNonUpgradeable(hre, listAlias, [peggedToken, oracle], 'SanctionsList')

  const current: string = await read(treasuryAlias, 'sanctionsList')
  if (getAddress(current) === getAddress(list)) {
    log(chalk.blue(`${treasuryAlias}: sanctions list already ${list}`))
    return
  }

  // owner() is the DEFAULT_ADMIN_ROLE holder (AccessControlDefaultAdminRules)
  const admin: string = await read(treasuryAlias, 'owner')
  const multiSigTx = await catchUnknownSigner(
    execute(treasuryAlias, {from: admin, log: true}, 'updateSanctionsList', list),
    {log: true}
  )
  if (multiSigTx) {
    await saveForMultiSigBatchExecution(multiSigTx)
    log(chalk.yellow(`  ⧗ ${treasuryAlias}.updateSanctionsList(${list}) queued for the Safe batch`))
  }
}
