import {task, types} from 'hardhat/config'
import {HardhatRuntimeEnvironment} from 'hardhat/types'
import {Interface} from 'ethers/lib/utils'
import chalk from 'chalk'
import type {ScheduledOperation} from '../deploy/helpers/scheduled-operations'

// An operation is open for its delay (24h today) plus the AccessManager's expiration (7 days)
const LOOKBACK_BLOCKS = (30 * 24 * 60 * 60) / 12

const {log} = console

/** Shows calls as `Alias.method(args)`, from the deployment artifacts. */
const callDecoder = async (hre: HardhatRuntimeEnvironment) => {
  const known = new Map<string, {alias: string; abi: Interface}>()
  for (const [alias, {address, abi}] of Object.entries(await hre.deployments.all())) {
    // A proxy is also saved under its own name, with the ABI of its implementation
    if (!alias.endsWith('_Proxy')) known.set(address.toLowerCase(), {alias, abi: new Interface(abi)})
  }
  return ({to, data}: ScheduledOperation) => {
    const contract = known.get(to.toLowerCase())
    try {
      if (!contract) throw Error()
      const {name, args} = contract.abi.parseTransaction({data})
      return `${contract.alias}.${name}(${args.join(', ')})  [${to}]`
    } catch {
      return `${contract?.alias ?? 'unknown contract'} ${data}  [${to}]`
    }
  }
}

task('execute-scheduled', 'List the calls the Safe scheduled in the AccessManager, or propose the execution of some')
  .addOptionalParam('tx', 'Propose the execution of everything this tx scheduled')
  .addFlag('skipDelay', 'Local forks only: execute everything that is scheduled, without waiting for the delay')
  .addOptionalParam(
    'fromBlock',
    'Ignore what was scheduled before this block (default: 30 days ago)',
    undefined,
    types.int
  )
  .setAction(async ({tx, skipDelay, fromBlock}, hre) => {
    // The in-process network has no AccessManager, and is thrown away when the task exits
    if (hre.network.name === 'hardhat') throw Error('Pass the network, e.g. `--network ethereum`.')
    if (skipDelay && hre.network.name !== 'localhost') throw Error('--skip-delay only works on a local fork.')

    // Loaded here, not at config load: the helpers read network addresses through the hardhat runtime
    const helpers = await import('../deploy/helpers/scheduled-operations')
    const {proposeSafeTransaction} = await import('../deploy/helpers/gnosis-safe')

    const {number, timestamp: now} = await hre.ethers.provider.getBlock('latest')
    const from = fromBlock ?? Math.max(number - LOOKBACK_BLOCKS, 0)
    const groups = await helpers.readOpenGroups(from)
    const execute = (operations: ScheduledOperation[]) => proposeSafeTransaction(hre, operations.map(helpers.executeTx))

    if (skipDelay) {
      for (const {operations} of groups) {
        const open = operations.filter(({readyAt}) => readyAt > 0)
        for (const operation of open) await helpers.skipDelay(operation)
        await execute(open)
      }
      log(chalk.green(`Executed the calls of ${groups.length} txs.`))
      return
    }

    if (tx) {
      const group = groups.find(({txHash}) => txHash.toLowerCase() === tx.toLowerCase())
      if (!group) throw Error(`${tx} scheduled nothing that can still be executed (looked from block ${from} on).`)
      // They were scheduled as one tx, e.g. an upgrade and the setters that need it, so they also run as one
      if (!group.operations.every(({readyAt}) => readyAt > 0 && readyAt <= now)) {
        throw Error(`Not everything ${tx} scheduled can be executed now: run the task without --tx to see why.`)
      }
      await execute(group.operations)
      return
    }

    log(
      chalk.blue(`${groups.length} txs scheduled calls that can still be executed, since block ${from} (--from-block)`)
    )
    log('Expired calls are not listed: re-run the deploy to schedule them again.')
    const decode = await callDecoder(hre)
    const date = (timestamp: number) => new Date(timestamp * 1000).toISOString()
    for (const {txHash, operations} of groups) {
      log(`\n--tx ${txHash}`)
      for (const operation of operations) {
        const {readyAt, expiresAt} = operation
        if (readyAt === 0) log(`  ${chalk.red('closed')}   ${decode(operation)} (executed, canceled or expired)`)
        else if (readyAt > now) log(`  ${chalk.yellow('waiting')}  ${decode(operation)}, ready at ${date(readyAt)}`)
        else log(`  ${chalk.green('ready')}    ${decode(operation)}, expires at ${date(expiresAt)}`)
      }
    }
  })

module.exports = {}
