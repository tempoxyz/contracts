import { getAddress, zeroAddress, type Address, type PublicClient } from 'viem'

import { propAMMPoolAbi, zonePortalAbi } from '../../../abis/index.js'
import {
  zoneCallbackGatewayRegistered,
  zoneGatewayDepositsAdmitted,
  zonePortalRole,
} from '../../../chain/zone.js'
import { liveStateCheck, type LiveStateCheck, type LiveStateOptions } from '../../module.js'
import { poolAdmission } from './steps.js'

type Client = Pick<PublicClient, 'readContract'>

/**
 * Every address one output held in an earlier record that no committed record on the chain holds
 * now: the routers a later deployment replaced.
 */
export function replacedOutputs(
  options: Pick<LiveStateOptions, 'earlier' | 'current'>,
  key: string,
): Address[] {
  return recordedOutputs(options.earlier, key).filter((address) => !options.current.has(address))
}

/** Every distinct nonzero address one output holds across the given records. */
export function recordedOutputs(
  records: readonly Readonly<Record<string, Address | undefined>>[],
  key: string,
): Address[] {
  return [...new Set(records.flatMap((record) => nonzero(record[key]) ?? []))]
}

/**
 * Checks who a router's pool and Portal trust: the recorded router holds the pool admission and
 * Portal role its route needs, and each replaced router holds no admission on its own pool or the
 * configured one and no role on any recorded Portal, since replacing a router revokes nothing.
 * A failed read fails its own check.
 */
export function routerGrantChecks(
  client: Client,
  options: {
    /** Names the output in each check, such as `<profile> earnRouter`. */
    label: string
    /** The recorded router, if the profile still has one. */
    router: Address | undefined
    /** The pool the profile configures for the router, if it converts. */
    pool: Address | undefined
    /** The Portal of the recorded router's Zone. */
    portal: Address | undefined
    replaced: readonly Address[]
    /** Every Portal a current or earlier record names for the router. */
    portals: readonly Address[]
    /** The pool a router is bound to, zero for none. */
    boundPool(router: Address): Promise<Address>
  },
): Promise<LiveStateCheck[]> {
  const { label, replaced, portals } = options
  const router = nonzero(options.router)
  const pool = nonzero(options.pool)
  const portal = nonzero(options.portal)
  const checks: Promise<LiveStateCheck>[] = []
  if (router) {
    const subject = `${label} ${router}`
    if (pool)
      checks.push(
        liveStateCheck(
          subject,
          `pool ${pool} admits it as taker and its own recipient`,
          async () => {
            const { taker, recipient, resolved } = await poolAdmission(client, pool, router)
            return [
              ...(taker ? [] : ['not a taker']),
              ...(recipient ? [] : ['not a recipient']),
              ...(getAddress(resolved) === router ? [] : [`recipient resolves to ${resolved}`]),
            ]
          },
        ),
      )
    if (portal)
      checks.push(
        liveStateCheck(
          subject,
          `Portal ${portal} accepts its callbacks and return deposits`,
          async () => {
            const [gateway, deposits] = await Promise.all([
              zoneCallbackGatewayRegistered(client, portal, router),
              zoneGatewayDepositsAdmitted(client, portal, router),
            ])
            return [
              ...(gateway ? [] : ['not a callback gateway']),
              ...(deposits ? [] : ['not admitted for return deposits']),
            ]
          },
        ),
      )
  }
  // The problems of a pool that still admits `old`.
  const admission = async (venue: Address, old: Address) => {
    const [taker, recipient] = await Promise.all(
      (['takerAllowed', 'recipientAllowed'] as const).map((functionName) =>
        client.readContract({ address: venue, abi: propAMMPoolAbi, functionName, args: [old] }),
      ),
    )
    return [
      ...(taker ? [`allowed as taker on ${venue}`] : []),
      ...(recipient ? [`allowed as recipient on ${venue}`] : []),
    ]
  }
  for (const old of replaced) {
    const subject = `${label} ${old} (replaced)`
    for (const recorded of portals)
      checks.push(
        liveStateCheck(subject, `holds no role on Portal ${recorded}`, async () => {
          const [account, gateway] = await Promise.all(
            [zonePortalRole.account, zonePortalRole.callbackGateway].map((role) =>
              client.readContract({
                address: recorded,
                abi: zonePortalAbi,
                functionName: 'hasRole',
                args: [old, role],
              }),
            ),
          )
          return [
            ...(account ? ['holds the account role'] : []),
            ...(gateway ? ['holds the callback-gateway role'] : []),
          ]
        }),
      )
    if (pool)
      checks.push(
        liveStateCheck(subject, `holds no admission on pool ${pool}`, () => admission(pool, old)),
      )
    checks.push(
      liveStateCheck(subject, 'holds no admission on its own pool', async () => {
        const bound = nonzero(await options.boundPool(old))
        return bound && bound !== pool ? admission(bound, old) : []
      }),
    )
  }
  return Promise.all(checks)
}

function nonzero(address: Address | undefined) {
  return address && getAddress(address) !== zeroAddress ? getAddress(address) : undefined
}
