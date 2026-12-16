import {ethers} from 'hardhat'
import Address from './address'

// The part of the OpenZeppelin AccessManager the scripts use
export const ACCESS_MANAGER_ABI = [
  'event OperationScheduled(bytes32 indexed operationId, uint32 indexed nonce, uint48 schedule, address caller, address target, bytes data)',
  'function canCall(address caller, address target, bytes4 selector) view returns (bool immediate, uint32 delay)',
  'function execute(address target, bytes data) payable returns (uint32)',
  'function expiration() view returns (uint32)',
  'function getNonce(bytes32 id) view returns (uint32)',
  'function getSchedule(bytes32 id) view returns (uint48)',
  'function hashOperation(address caller, address target, bytes data) view returns (bytes32)',
  'function schedule(address target, bytes data, uint48 when) returns (bytes32 operationId, uint32 nonce)',
]

type Call = {to: string; data: string; value: string}

type ManagedCall =
  // The tx the Safe sends to the AccessManager. `delay` is 0 for a call that runs as soon as the Safe executes
  | {tx: Call; delay: number}
  // The same call is already scheduled, so there is nothing to send until `readyAt`
  | {scheduledFor: number}

/** Whether the calls of `account` go through the AccessManager. */
export const isAccessManager = (account: string): boolean =>
  !!Address.ACCESS_MANAGER && ethers.utils.getAddress(account) === ethers.utils.getAddress(Address.ACCESS_MANAGER)

/**
 * Turn a call the AccessManager makes as owner into the one the Safe sends to it: `execute`, or `schedule` when the
 * Safe has to wait for this function. The AccessManager decides which, so no delay is configured here.
 */
export const routeThroughAccessManager = async ({to, data, value}: Call): Promise<ManagedCall> => {
  const {ACCESS_MANAGER, GNOSIS_SAFE_ADDRESS} = Address
  const accessManager = new ethers.Contract(ACCESS_MANAGER, ACCESS_MANAGER_ABI, ethers.provider)
  const selector = ethers.utils.hexDataSlice(data, 0, 4)

  // 0 when it was never scheduled, or was executed, canceled or left to expire. Checked first because `execute`
  // reverts on an operation that is still waiting, even if the Safe no longer has a delay
  const operationId: string = await accessManager.hashOperation(GNOSIS_SAFE_ADDRESS, to, data)
  const scheduledFor: number = await accessManager.getSchedule(operationId)
  if (scheduledFor > 0) return {scheduledFor}

  const {immediate, delay}: {immediate: boolean; delay: number} = await accessManager.canCall(
    GNOSIS_SAFE_ADDRESS,
    to,
    selector
  )
  if (immediate) {
    const wrapped = accessManager.interface.encodeFunctionData('execute', [to, data])
    return {tx: {to: ACCESS_MANAGER, data: wrapped, value}, delay: 0}
  }
  if (delay === 0) {
    throw Error(`The AccessManager does not let the Safe call ${selector} on ${to}: check the function's role.`)
  }
  // ETH is sent with `execute`, after the delay, so scheduling the call would silently drop it
  if (!ethers.BigNumber.from(value).isZero()) {
    throw Error(`Can not schedule ${selector} on ${to} with a value of ${value} wei.`)
  }
  // `when` 0 is the earliest time allowed
  const wrapped = accessManager.interface.encodeFunctionData('schedule', [to, data, 0])
  return {tx: {to: ACCESS_MANAGER, data: wrapped, value}, delay}
}
