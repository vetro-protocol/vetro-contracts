import chalk from 'chalk'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployNonUpgradeable} from '.'
import {saveForMultiSigBatchExecution} from './gnosis-safe'
import Address from './address'

const {log} = console

interface SanctionsListAliases {
  listAlias: string
  peggedTokenAlias: string
  treasuryAlias: string
}

/**
 * Deploys the SanctionsList for a PeggedToken (blacklist + RedStone oracle) and sets it on its Treasury, which the
 * Gateway and StakingVault check.
 */
export const deploySanctionsList = async (
  hre: HardhatRuntimeEnvironment,
  {listAlias, peggedTokenAlias, treasuryAlias}: SanctionsListAliases
): Promise<void> => {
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
    log(chalk.yellow(`  ⧗ ${treasuryAlias}.updateSanctionsList(${list}) goes through the Safe (see above)`))
  }
}
