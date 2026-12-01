import { getAddress, zeroAddress, type Address } from 'viem'
import { describe, expect, test } from 'vitest'

import { zonePortalRole } from '../../../chain/zone.js'
import { recordedOutputs, replacedOutputs, routerGrantChecks } from './grants.js'

const address = (suffix: string) => getAddress(`0x${suffix.padStart(40, '0')}`)
const pool = address('a')
const portal = address('b')
const router = address('1')
const old = address('2')
const otherPool = address('c')

/** A read-only client answering \`<address>.<function>(<args>)\` keys; any other read reverts. */
function client(values: Record<string, unknown>) {
  return {
    readContract: async ({
      address: target,
      functionName,
      args,
    }: {
      address: Address
      functionName: string
      args?: readonly unknown[]
    }) => {
      const key = `${target}.${functionName}${args?.length ? `(${args.join(',')})` : ''}`
      if (!(key in values)) throw new Error(`execution reverted: ${key}`)
      return values[key]
    },
  } as never
}

/** The recorded router admitted on the pool and registered as the Portal's callback gateway. */
function admitted(overrides: Record<string, unknown> = {}) {
  return {
    [`${pool}.takerAllowed(${router})`]: true,
    [`${pool}.recipientAllowed(${router})`]: true,
    [`${pool}.resolveRecipient(${router})`]: router,
    [`${portal}.isGatewayOpen`]: false,
    [`${portal}.isAccessEnforced`]: false,
    [`${portal}.hasRole(${router},${zonePortalRole.callbackGateway})`]: true,
    ...revoked(old, pool),
    ...overrides,
  }
}

function revoked(target: Address, venue: Address) {
  return {
    [`${venue}.takerAllowed(${target})`]: false,
    [`${venue}.recipientAllowed(${target})`]: false,
    [`${portal}.hasRole(${target},${zonePortalRole.account})`]: false,
    [`${portal}.hasRole(${target},${zonePortalRole.callbackGateway})`]: false,
  }
}

const checks = (values: Record<string, unknown>, bound?: Address) =>
  routerGrantChecks(client(values), {
    label: 'p earnRouter',
    router,
    pool,
    portal,
    replaced: [old],
    portals: [portal],
    boundPool: async () => bound ?? zeroAddress,
  })

const failures = async (values: Record<string, unknown>, bound?: Address) =>
  (await checks(values, bound))
    .filter(({ ok }) => !ok)
    .map(({ subject, check, detail }) => `${subject} ${check}: ${detail}`)

describe('routerGrantChecks', () => {
  test('passes when only the recorded router holds the pool admission and Portal role', async () => {
    const results = await checks(admitted())
    expect(results.map(({ check, ok }) => [check, ok])).toMatchInlineSnapshot(`
      [
        [
          "pool 0x000000000000000000000000000000000000000A admits it as taker and its own recipient",
          true,
        ],
        [
          "Portal 0x000000000000000000000000000000000000000b accepts its callbacks and return deposits",
          true,
        ],
        [
          "holds no role on Portal 0x000000000000000000000000000000000000000b",
          true,
        ],
        [
          "holds no admission on pool 0x000000000000000000000000000000000000000A",
          true,
        ],
        [
          "holds no admission on its own pool",
          true,
        ],
      ]
    `)
  })

  test('reports a replaced router that kept its pool admission and Portal role', async () => {
    const kept = admitted({
      [`${pool}.takerAllowed(${old})`]: true,
      [`${pool}.recipientAllowed(${old})`]: true,
      [`${portal}.hasRole(${old},${zonePortalRole.callbackGateway})`]: true,
    })
    expect(await failures(kept)).toMatchInlineSnapshot(`
      [
        "p earnRouter 0x0000000000000000000000000000000000000002 (replaced) holds no role on Portal 0x000000000000000000000000000000000000000b: holds the callback-gateway role",
        "p earnRouter 0x0000000000000000000000000000000000000002 (replaced) holds no admission on pool 0x000000000000000000000000000000000000000A: allowed as taker on 0x000000000000000000000000000000000000000A; allowed as recipient on 0x000000000000000000000000000000000000000A",
      ]
    `)
  })

  test('also checks the pool the replaced router is bound to', async () => {
    const values = admitted({
      ...revoked(old, otherPool),
      [`${otherPool}.recipientAllowed(${old})`]: true,
    })
    expect(await failures(values, otherPool)).toMatchInlineSnapshot(`
      [
        "p earnRouter 0x0000000000000000000000000000000000000002 (replaced) holds no admission on its own pool: allowed as recipient on 0x000000000000000000000000000000000000000C",
      ]
    `)
  })

  test('reports a recorded router the pool and Portal do not trust', async () => {
    const values = admitted({
      [`${pool}.takerAllowed(${router})`]: false,
      [`${pool}.resolveRecipient(${router})`]: otherPool,
      [`${portal}.hasRole(${router},${zonePortalRole.callbackGateway})`]: false,
    })
    expect(await failures(values)).toMatchInlineSnapshot(`
      [
        "p earnRouter 0x0000000000000000000000000000000000000001 pool 0x000000000000000000000000000000000000000A admits it as taker and its own recipient: not a taker; recipient resolves to 0x000000000000000000000000000000000000000C",
        "p earnRouter 0x0000000000000000000000000000000000000001 Portal 0x000000000000000000000000000000000000000b accepts its callbacks and return deposits: not a callback gateway",
      ]
    `)
  })

  test('checks only the replaced routers when the profile no longer records one', async () => {
    const results = await routerGrantChecks(client(admitted()), {
      label: 'p zoneRouter',
      router: undefined,
      pool: undefined,
      portal: undefined,
      replaced: [old],
      portals: [portal],
      boundPool: async () => pool,
    })
    expect(results.map(({ check, ok }) => [check, ok])).toMatchInlineSnapshot(`
      [
        [
          "holds no role on Portal 0x000000000000000000000000000000000000000b",
          true,
        ],
        [
          "holds no admission on its own pool",
          true,
        ],
      ]
    `)
  })
})

describe('routerGrantChecks reads', () => {
  test('fails only the check whose read fails, with every other check still reported', async () => {
    const { [`${pool}.takerAllowed(${router})`]: _, ...values } = admitted()
    const results = await routerGrantChecks(client(values), {
      label: 'p earnRouter',
      router,
      pool,
      portal,
      replaced: [old],
      portals: [portal],
      boundPool: () => Promise.reject(new Error('request timed out')),
    })
    expect(results.map(({ check, ok, detail }) => [check, ok, detail])).toMatchInlineSnapshot(`
      [
        [
          "pool 0x000000000000000000000000000000000000000A admits it as taker and its own recipient",
          false,
          "read failed: execution reverted: 0x000000000000000000000000000000000000000A.takerAllowed(0x0000000000000000000000000000000000000001)",
        ],
        [
          "Portal 0x000000000000000000000000000000000000000b accepts its callbacks and return deposits",
          true,
          undefined,
        ],
        [
          "holds no role on Portal 0x000000000000000000000000000000000000000b",
          true,
          undefined,
        ],
        [
          "holds no admission on pool 0x000000000000000000000000000000000000000A",
          true,
          undefined,
        ],
        [
          "holds no admission on its own pool",
          false,
          "read failed: request timed out",
        ],
      ]
    `)
  })
})

describe('replacedOutputs', () => {
  test('lists earlier routers no current record holds', () => {
    const earlier: Record<string, Address>[] = [
      { earnRouter: router },
      { earnRouter: old },
      { earnRouter: old },
      {},
    ]
    expect(replacedOutputs({ earlier, current: new Set([router]) }, 'earnRouter')).toEqual([old])
    expect(recordedOutputs([{ zonePortal: portal }, { zonePortal: portal }], 'zonePortal')).toEqual(
      [portal],
    )
  })
})
