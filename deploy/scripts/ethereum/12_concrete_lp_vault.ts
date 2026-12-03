import chalk from 'chalk'
import {DeployFunction} from 'hardhat-deploy/types'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {deployUpgradable, ContractAliases, UpgradableContracts} from '../../helpers'
import {saveForMultiSigBatchExecution} from '../../helpers/gnosis-safe'
import {SpokeConfig} from '../../config'

const {Treasury, StakingVault, YieldManager, ConcreteSpoke, ConcreteLPVault} = ContractAliases

const {log} = console

/**
 * Deploy the Concrete LP vault (CsVUSD) over the ctDefiUSDT ConcreteSpoke
 *
 * The vault takes the spoke's AccessManager as its authority. Queues for the Safe: the vault on sVUSD's instant
 * withdraw whitelist (it unstakes its surplus itself) and `YieldManager.setLpVault(vault, bufferBps)`. The vault's
 * AccessManager roles and its place on the spoke's whitelist (behind the whitelist delay) are set up on the
 * AccessManager, not here (docs/OPERATIONS.md 8.4).
 *
 * Runs after the spoke (11) and a YieldManager with LP vault support (08).
 */
const func: DeployFunction = async (hre: HardhatRuntimeEnvironment) => {
  // Concrete is on mainnet only
  if (hre.network.name === 'hardhat') {
    log(`Skipping ${ConcreteLPVault} on local network (mainnet addresses not available)`)
    return
  }

  const {deployments} = hre
  const {getOrNull, read, execute, catchUnknownSigner} = deployments
  const {name, symbol, bufferBps} = SpokeConfig.ctDefiUSDT.lpVault

  const spokeDeployment = await getOrNull(ConcreteSpoke)
  if (!spokeDeployment) {
    log(chalk.yellow(`${ConcreteLPVault}: ${ConcreteSpoke} is not deployed yet, skipping`))
    return
  }
  const spoke = spokeDeployment.address
  const accessManager: string = await read(ConcreteSpoke, 'authority')

  const {address: vault} = await deployUpgradable({
    hre,
    contractConfig: UpgradableContracts.ConcreteLPVault,
    initializeArgs: [
      accessManager, // authority_
      spoke, // spoke_
      name, // name_
      symbol, // symbol_
    ],
  })
  // On a re-run the proxy already exists and ignores the spoke's current AccessManager
  const authority: string = await read(ConcreteLPVault, 'authority')
  if (authority.toLowerCase() !== accessManager.toLowerCase()) {
    throw Error(`${ConcreteLPVault}: authority is ${authority}, expected the spoke's AccessManager ${accessManager}`)
  }

  const queue = async (alias: string, from: string, method: string, ...args: unknown[]) => {
    const multiSigTx = await catchUnknownSigner(execute(alias, {from, log: true}, method, ...args), {log: true})
    if (multiSigTx) {
      await saveForMultiSigBatchExecution(multiSigTx)
      log(chalk.yellow(`  ⧗ ${alias}.${method}(${args.join(', ')}) queued for the Safe batch`))
    }
  }

  if (!(await read(StakingVault, 'instantWithdrawWhitelist', vault))) {
    await queue(StakingVault, await read(StakingVault, 'owner'), 'updateInstantWithdrawWhitelist', vault, true)
  }

  const yieldManager = await getOrNull(YieldManager)
  if (!yieldManager?.abi.some((f: {name?: string}) => f.name === 'setLpVault')) {
    log(chalk.yellow(`${YieldManager}: no LP vault support yet, run 08 first and then this again`))
    return
  }
  const currentVault: string = await read(YieldManager, 'lpVault')
  const currentBufferBps = await read(YieldManager, 'lpVaultBufferBps')
  if (currentVault.toLowerCase() === vault.toLowerCase() && currentBufferBps.eq(bufferBps)) {
    log(chalk.blue(`${YieldManager}: LP vault already ${vault} with buffer ${bufferBps} bps`))
    return
  }
  // YieldManager roles live on the Treasury; owner() is its DEFAULT_ADMIN_ROLE holder, the Safe
  await queue(YieldManager, await read(Treasury, 'owner'), 'setLpVault', vault, bufferBps)
}

// No `dependencies`: this is an incremental script; running dependency scripts would redeploy
// drifted contracts. `get()` reads the existing artifacts instead.
func.tags = [ConcreteLPVault]

export default func
