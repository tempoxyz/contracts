import { parseAbi, parseEventLogs, isAddressEqual, type Address, type Log, type Hex } from 'viem'
import { assert } from './utils.js'

export const portalEventsAbi = parseAbi([
  'event WithdrawalProcessed(address indexed to, bytes32 indexed senderTag, address token, uint128 amount, bool callbackSuccess)',
])

/** The callback logs ending at the canonical Portal event for exactly this source withdrawal. */
export function withdrawalLogs(
  logs: readonly Log[],
  portal: Address,
  request: { to: Address; senderTag: Hex; token: Address; amount: bigint },
  success: boolean,
) {
  const processed = parseEventLogs({
    abi: portalEventsAbi,
    eventName: 'WithdrawalProcessed',
    logs: logs.filter((log) => isAddressEqual(log.address, portal)),
  })
  const matches = processed.filter((event) => event.args.senderTag === request.senderTag)
  assert(matches.length === 1, 'one canonical Portal event for the source withdrawal')
  const event = matches[0]!
  assert(
    isAddressEqual(event.args.to, request.to) &&
      isAddressEqual(event.args.token, request.token) &&
      event.args.amount === request.amount &&
      event.args.callbackSuccess === success,
    'the Portal processed the expected withdrawal and callback outcome',
  )
  assert(event.logIndex !== null, 'the Portal event has a mined log index')
  const previous = processed
    .filter((other) => other.logIndex !== null && other.logIndex < event.logIndex!)
    .at(-1)
  return logs.filter(
    (log) =>
      log.logIndex !== null &&
      log.logIndex > (previous?.logIndex ?? -1) &&
      log.logIndex < event.logIndex!,
  )
}
