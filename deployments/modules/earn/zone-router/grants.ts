import { getAddress, zeroAddress, type Address, type PublicClient } from 'viem'

import { propAMMPoolAbi, zonePortalAbi } from '../../../abis/index.js'
import {
  zoneCallbackGatewayRegistered,
  zoneGatewayDepositsAdmitted,
  zonePortalRole,
} from '../../../chain/zone.js'
import type { LiveStateCheck, LiveStateOptions } from '../../module.js'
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
 */
export async function routerGrantChecks(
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
    /** The pool a router is bound to; a router without one, or without the getter, has none. */
    boundPool(router: Address): Promise<Address | undefined>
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
        poolAdmission(client, pool, router).then(({ taker, recipient, resolved }) =>
          result(subject, `pool ${pool} admits it as taker and its own recipient`, [
            ...(taker ? [] : ['not a taker']),
            ...(recipient ? [] : ['not a recipient']),
            ...(getAddress(resolved) === router ? [] : [`recipient resolves to ${resolved}`]),
          ]),
        ),
      )
    if (portal)
      checks.push(
        Promise.all([
          zoneCallbackGatewayRegistered(client, portal, router),
          zoneGatewayDepositsAdmitted(client, portal, router),
        ]).then(([gateway, deposits]) =>
          result(subject, `Portal ${portal} accepts its callbacks and return deposits`, [
            ...(gateway ? [] : ['not a callback gateway']),
            ...(deposits ? [] : ['not admitted for return deposits']),
          ]),
        ),
      )
  }
  for (const old of replaced) {
    const subject = `${label} ${old} (replaced)`
    for (const recorded of portals)
      checks.push(
        Promise.all(
          [zonePortalRole.account, zonePortalRole.callbackGateway].map((role) =>
            client.readContract({
              address: recorded,
              abi: zonePortalAbi,
              functionName: 'hasRole',
              args: [old, role],
            }),
          ),
        ).then(([account, gateway]) =>
          result(subject, `holds no role on Portal ${recorded}`, [
            ...(account ? ['holds the account role'] : []),
            ...(gateway ? ['holds the callback-gateway role'] : []),
          ]),
        ),
      )
    const bound = nonzero(await options.boundPool(old).catch(() => undefined))
    for (const venue of new Set([pool, bound].flatMap((address) => address ?? [])))
      checks.push(
        Promise.all(
          (['takerAllowed', 'recipientAllowed'] as const).map((functionName) =>
            client.readContract({ address: venue, abi: propAMMPoolAbi, functionName, args: [old] }),
          ),
        ).then(([taker, recipient]) =>
          result(subject, `holds no admission on pool ${venue}`, [
            ...(taker ? ['allowed as taker'] : []),
            ...(recipient ? ['allowed as recipient'] : []),
          ]),
        ),
      )
  }
  return Promise.all(checks)
}

function nonzero(address: Address | undefined) {
  return address && getAddress(address) !== zeroAddress ? getAddress(address) : undefined
}

function result(subject: string, check: string, problems: readonly string[]): LiveStateCheck {
  return problems.length === 0
    ? { subject, check, ok: true }
    : { subject, check, ok: false, detail: problems.join('; ') }
}
