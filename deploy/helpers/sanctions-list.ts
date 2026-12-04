import chalk from 'chalk'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable} from '.'
import {getImplementation} from './eip1967'
import {queuedMultiSigTxs, saveForMultiSigBatchExecution} from './gnosis-safe'
import {isTreasuryMigratedOrQueued} from './treasury-migration'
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
 * ignores it. Its script skips when it runs before the migration script, as with an explicit StakingVault tag.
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
  throw Error(
    `${alias} still runs code without the sanctions check and this run did not queue its upgrade. Run the migration ` +
      'with the sanctions list tags only: an explicit StakingVault tag runs the vault script before the migration.'
  )
}

/**
 * Deploys the SanctionsList for a PeggedToken (blacklist + RedStone oracle) and sets it on its Treasury, which the
 * Gateway and StakingVault check.
 *
 * They check the blacklist only through this list, so `updateSanctionsList` is queued in the same Safe batch as their
 * upgrade. A Treasury from before the migration has no list: the setter then goes to the new Treasury, in the run that
 * queues the migration, so it executes in the same transaction.
 */
export const deploySanctionsList = async (
  hre: HardhatRuntimeEnvironment,
  {listAlias, peggedTokenAlias, treasuryAlias, stakingVault}: SanctionsListAliases
): Promise<void> => {
  if (!(await isTreasuryMigratedOrQueued(hre, {peggedTokenAlias, treasuryAlias}))) {
    log(
      chalk.yellow(
        `${listAlias}: the live Treasury predates the migration, the list ships in the run that queues the migration`
      )
    )
    return
  }

  await assertVaultUpgraded(hre, stakingVault)

  const {get, read, execute, catchUnknownSigner} = hre.deployments
  const {getAddress} = hre.ethers.utils

  const oracle = Address.REDSTONE_SANCTIONS_ORACLE
  if (!oracle) throw Error('REDSTONE_SANCTIONS_ORACLE is not configured for this network in deploy/config.ts')

  const {address: peggedToken} = await get(peggedTokenAlias)
  const {address: list} = await deployNonUpgradeable(hre, listAlias, [peggedToken, oracle], 'SanctionsList')

  let current: string | undefined
  try {
    current = await read(treasuryAlias, 'sanctionsList')
  } catch {
    // Live implementation predates the list: its upgrade is queued earlier in this batch
  }
  if (current && getAddress(current) === getAddress(list)) {
    log(chalk.blue(`${treasuryAlias}: sanctions list already ${list}`))
    return
  }

  // owner() is the DEFAULT_ADMIN_ROLE holder (AccessControlDefaultAdminRules)
  const admin: string = await read(treasuryAlias, 'owner')
  // `execute` estimates gas before it checks the signer, and the estimate reverts while the live implementation has no
  // setter yet. A fixed limit skips it so the setter is queued right after the upgrade.
  const options = current === undefined ? {from: admin, log: true, gasLimit: 100_000} : {from: admin, log: true}
  const multiSigTx = await catchUnknownSigner(execute(treasuryAlias, options, 'updateSanctionsList', list), {
    log: true,
  })
  if (multiSigTx) {
    await saveForMultiSigBatchExecution(multiSigTx)
    log(chalk.yellow(`  ⧗ ${treasuryAlias}.updateSanctionsList(${list}) queued for the Safe batch`))
  }
}
