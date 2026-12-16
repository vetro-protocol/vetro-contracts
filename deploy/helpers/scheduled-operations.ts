import {Result} from 'ethers/lib/utils'
import {ethers} from 'hardhat'
import {setStorageAt} from '@nomicfoundation/hardhat-network-helpers'
import Address from './address'
import {ACCESS_MANAGER_ABI} from './access-manager'

const {hexZeroPad, keccak256, defaultAbiCoder, getAddress} = ethers.utils

// Node providers commonly cap `eth_getLogs` at this many blocks
const LOG_RANGE = 10_000

// `mapping(bytes32 operationId => Schedule) private _schedules` in AccessManager
const SCHEDULES_SLOT = 2

export type ScheduledOperation = {
  id: string
  to: string
  data: string
  // When it can be executed, or 0 if it no longer can: it was executed, canceled or left to expire
  readyAt: number
  expiresAt: number
}

/** The operations one Safe tx scheduled, in the order it made them. */
export type OperationGroup = {txHash: string; operations: ScheduledOperation[]}

const accessManager = () => new ethers.Contract(Address.ACCESS_MANAGER, ACCESS_MANAGER_ABI, ethers.provider)

/** What the Safe scheduled from `fromBlock` on and can still execute, grouped by tx, oldest first. */
export const readOpenGroups = async (fromBlock: number): Promise<OperationGroup[]> => {
  const manager = accessManager()
  const toBlock = await ethers.provider.getBlockNumber()
  const groups = new Map<string, Omit<ScheduledOperation, 'expiresAt'>[]>()
  for (let from = fromBlock; from <= toBlock; from += LOG_RANGE) {
    const to = Math.min(from + LOG_RANGE - 1, toBlock)
    for (const {args, transactionHash} of await manager.queryFilter(manager.filters.OperationScheduled(), from, to)) {
      const {operationId: id, nonce, caller, target, data} = args as Result
      // Only the account that scheduled an operation can execute it
      if (getAddress(caller) !== getAddress(Address.GNOSIS_SAFE_ADDRESS)) continue
      // The same call scheduled again has the same id but a higher nonce, and belongs to the later tx
      const readyAt: number = (await manager.getNonce(id)) === nonce ? await manager.getSchedule(id) : 0
      groups.set(transactionHash, [...(groups.get(transactionHash) ?? []), {id, to: target, data, readyAt}])
    }
  }
  // Also the case on a fork from before the AccessManager was deployed, where calling it would fail
  if (groups.size === 0) return []

  const expiration: number = await manager.expiration()
  return [...groups]
    .map(([txHash, ops]) => ({txHash, operations: ops.map((o) => ({...o, expiresAt: o.readyAt + expiration}))}))
    .filter(({operations}) => operations.some(({readyAt}) => readyAt > 0))
}

/** The Safe's call that executes a scheduled operation: the calldata must be exactly what was scheduled. */
export const executeTx = ({to, data}: ScheduledOperation) => {
  const manager = accessManager()
  return {to: manager.address, data: manager.interface.encodeFunctionData('execute', [to, data]), value: '0'}
}

/**
 * Local forks only: let an operation be executed now. Moving the clock past its delay instead would make the forked
 * Chainlink prices stale.
 */
export const skipDelay = async ({id}: ScheduledOperation): Promise<void> => {
  const manager = accessManager()
  const {timestamp} = await ethers.provider.getBlock('latest')
  const nonce: number = await manager.getNonce(id)
  // struct Schedule {uint48 timepoint; uint32 nonce}
  const schedule = ethers.BigNumber.from(nonce).shl(48).or(timestamp)
  const slot = keccak256(defaultAbiCoder.encode(['bytes32', 'uint256'], [id, SCHEDULES_SLOT]))
  await setStorageAt(manager.address, slot, hexZeroPad(schedule.toHexString(), 32))
  if ((await manager.getSchedule(id)) !== timestamp || (await manager.getNonce(id)) !== nonce) {
    throw Error(`Could not skip the delay of ${id}: the AccessManager has another storage layout.`)
  }
}
