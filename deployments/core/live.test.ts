import { getAddress, keccak256, type Address, type Hex } from 'viem'
import { describe, expect, test } from 'vitest'

import { hostedEnvironments } from '../chain/tempo.js'
import {
  chainChecks,
  earlierRecordAddresses,
  liveStateSummary,
  recordRuntimeChecks,
  releaseRuntimeChecks,
  vaultChecks,
  type LiveStateClient,
} from './live.js'
import type { EarnDeploymentRecord } from './record.js'
import { networkReleases } from './releases.js'

const address = (suffix: string) => getAddress(`0x${suffix.padStart(40, '0')}`)
const contracts = {
  asset: address('a'),
  earnVault: address('b'),
  earnShare: address('c'),
  earnFees: address('d'),
  engine: address('e'),
}
const genesisHash = `0x${'99'.repeat(32)}` as const

/** A read-only client answering \`<address>.<function>(<args>)\` keys; any other read reverts. */
function client(values: Record<string, unknown>, codes: Record<string, Hex> = {}): LiveStateClient {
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
    getCode: async ({ address: target }: { address: Address }) => codes[target] ?? '0x',
    getStorageAt: async ({ address: target }: { address: Address }) =>
      values[`${target}.implementationSlot`] as Hex | undefined,
    getChainId: async () => values.chainId as number,
    getBlock: async () => ({ hash: values.genesis }),
  } as unknown as LiveStateClient
}

function record(overrides: Partial<EarnDeploymentRecord> = {}) {
  return {
    target: { chainId: hostedEnvironments.moderato.chainId, genesisHash },
    addresses: { ...contracts },
    runtimeCodeHashes: {},
    source: { contracts: {} },
    ...overrides,
  } as unknown as EarnDeploymentRecord
}

/** A vault with the locked units: supply 1002, two of them locked, one each in vault and EarnFees. */
function vault(overrides: Record<string, unknown> = {}) {
  return {
    [`${contracts.earnVault}.isAccountingAligned`]: true,
    [`${contracts.earnVault}.totalEarnShares`]: 1000n,
    [`${contracts.earnShare}.totalSupply`]: 1002n,
    [`${contracts.asset}.balanceOf(${contracts.earnVault})`]: 0n,
    [`${contracts.earnShare}.balanceOf(${contracts.earnVault})`]: 1n,
    [`${contracts.earnShare}.balanceOf(${contracts.earnFees})`]: 8n,
    [`${contracts.earnFees}.totalClaimableEarnShares`]: 7n,
    ...overrides,
  }
}

const failures = async (
  checks: readonly Promise<{ ok: boolean; check: string; detail?: string | undefined }>[],
) =>
  (await Promise.all(checks))
    .filter(({ ok }) => !ok)
    .map(({ check, detail }) => `${check}: ${detail}`)

describe('vaultChecks', () => {
  test('passes a vault holding exactly its locked unit and EarnFees its claims plus one', async () => {
    const checks = await Promise.all(vaultChecks(client(vault()), 'p', record()))
    expect(checks.map(({ check, ok }) => [check, ok])).toMatchInlineSnapshot(`
      [
        [
          "isAccountingAligned()",
          true,
        ],
        [
          "locks 2 EarnShare out of its active supply, or none",
          true,
        ],
        [
          "holds no asset",
          true,
        ],
        [
          "holds exactly its locked EarnShare unit",
          true,
        ],
        [
          "holds totalClaimableEarnShares() + its locked EarnShare unit",
          true,
        ],
      ]
    `)
  })

  test('expects no locked units from an implementation that locks none', async () => {
    const old = vault({
      [`${contracts.earnShare}.totalSupply`]: 1000n,
      [`${contracts.earnShare}.balanceOf(${contracts.earnVault})`]: 0n,
      [`${contracts.earnShare}.balanceOf(${contracts.earnFees})`]: 7n,
    })
    expect(await failures(vaultChecks(client(old), 'p', record()))).toEqual([])
    // The same balances under a vault that locks two units leave each holder short.
    const short = { ...old, [`${contracts.earnShare}.totalSupply`]: 1002n }
    expect(await failures(vaultChecks(client(short), 'p', record()))).toMatchInlineSnapshot(`
      [
        "holds exactly its locked EarnShare unit: holds 0, locked supply 2",
        "holds totalClaimableEarnShares() + its locked EarnShare unit: holds 7, claimable 7, locked supply 2",
      ]
    `)
  })

  test('reports misaligned accounting, held asset, extra EarnShare, and a shortfall in EarnFees', async () => {
    const broken = vault({
      [`${contracts.earnVault}.isAccountingAligned`]: false,
      [`${contracts.asset}.balanceOf(${contracts.earnVault})`]: 5n,
      [`${contracts.earnShare}.balanceOf(${contracts.earnVault})`]: 2n,
      [`${contracts.earnShare}.balanceOf(${contracts.earnFees})`]: 7n,
    })
    expect(await failures(vaultChecks(client(broken), 'p', record()))).toMatchInlineSnapshot(`
      [
        "isAccountingAligned(): not aligned",
        "holds no asset: holds 5",
        "holds exactly its locked EarnShare unit: holds 2, locked supply 2",
        "holds totalClaimableEarnShares() + its locked EarnShare unit: holds 7, claimable 7, locked supply 2",
      ]
    `)
  })

  test('rejects any other amount of locked supply', async () => {
    const odd = vault({ [`${contracts.earnShare}.totalSupply`]: 1001n })
    expect(await failures(vaultChecks(client(odd), 'p', record()))).toContain(
      'locks 2 EarnShare out of its active supply, or none: locks 1',
    )
  })

  test('turns a reverted read into a failed check', async () => {
    const { [`${contracts.earnFees}.totalClaimableEarnShares`]: _, ...rest } = vault()
    const [failure] = await failures(vaultChecks(client(rest), 'p', record()))
    expect(failure).toMatch(
      /^holds totalClaimableEarnShares\(\) \+ its locked EarnShare unit: read failed: execution reverted/,
    )
  })
})

describe('recordRuntimeChecks', () => {
  const vaultCode = '0x6001' as const
  const implementation = address('f')
  const implementationCode = '0x6002' as const
  const proxied = record({
    runtimeCodeHashes: { earnVault: keccak256(vaultCode) },
    addresses: { earnVault: contracts.earnVault },
    source: {
      contracts: {
        earnVault: {
          kind: 'erc1967-proxy',
          implementation,
          implementationCodeHash: keccak256(implementationCode),
        },
      },
    } as unknown as EarnDeploymentRecord['source'],
  })
  const slot = (target: Address) => `0x${target.slice(2).padStart(64, '0').toLowerCase()}`

  test('passes recorded runtimes and a proxy at its recorded implementation', async () => {
    const live = client(
      { [`${contracts.earnVault}.implementationSlot`]: slot(implementation) },
      { [contracts.earnVault]: vaultCode, [implementation]: implementationCode },
    )
    expect(await failures(recordRuntimeChecks(live, 'p', proxied))).toEqual([])
  })

  test('reports changed code, a moved proxy, and a missing implementation', async () => {
    const live = client(
      { [`${contracts.earnVault}.implementationSlot`]: slot(address('12')) },
      { [contracts.earnVault]: '0x6003' },
    )
    expect(await failures(recordRuntimeChecks(live, 'p', proxied))).toMatchInlineSnapshot(`
      [
        "runs its recorded runtime: runtime hash 0x124787cd33af4a91148bc5521374b123cb0c5aaa5b0f02ff8d9bf1bb816791b8",
        "points at implementation 0x000000000000000000000000000000000000000F: points at 0x0000000000000000000000000000000000000012",
        "implementation 0x000000000000000000000000000000000000000F runs its recorded code: no runtime code",
      ]
    `)
  })
})

describe('releaseRuntimeChecks', () => {
  const network = hostedEnvironments.mainnet
  const registry = networkReleases('mainnet')
  // PUSH32 <immutable> PUSH1 1, with the immutable's two copies at bytes 1 and 35.
  const runtime = (immutable: string, tail = '6001') =>
    `0x7f${immutable}7f${immutable}${tail}` as Hex
  const compiled = {
    bytecode: runtime('00'.repeat(32)),
    references: [
      { start: 1, length: 32 },
      { start: 34, length: 32 },
    ],
    referenceGroups: [
      [
        { start: 1, length: 32 },
        { start: 34, length: 32 },
      ],
    ],
  }
  const implementations = {
    [`${registry.earn}.tip20Factory`]: address('20'),
    [`${registry.earn}.earnVaultImplementation`]: address('21'),
    [`${registry.earn}.earnFeesImplementation`]: address('22'),
  }
  const released = [
    registry.earn,
    address('21'),
    address('22'),
    ...Object.entries(registry).flatMap(([key, value]) => (key !== 'earn' && value ? [value] : [])),
  ]
  const run = async (code: (target: Address) => Hex) => {
    const live = client(
      implementations,
      Object.fromEntries(released.map((target) => [target, code(target)])),
    )
    return Promise.all(await releaseRuntimeChecks(live, network, () => compiled))
  }

  test('checks every registry release and the core implementations, ignoring immutable values', async () => {
    const checks = await run(() => runtime('ab'.repeat(32)))
    expect(checks.every(({ ok }) => ok)).toBe(true)
    expect(checks.map(({ subject }) => subject.split(' ')[2])).toMatchInlineSnapshot(`
      [
        "EarnFactory",
        "EarnVault",
        "EarnFees",
        "EarnRewardsFactory",
        "ERC4626EngineFactory",
        "ZoneRouterFactory",
        "SendSpender",
      ]
    `)
  })

  test('reports changed code, missing code, and disagreeing copies of one immutable', async () => {
    const checks = await run((target) =>
      target === registry.earn
        ? runtime('ab'.repeat(32), '6002')
        : target === address('21')
          ? '0x'
          : target === address('22')
            ? (`0x7f${'ab'.repeat(32)}7f${'cd'.repeat(32)}6001` as Hex)
            : runtime('00'.repeat(32)),
    )
    expect(
      checks.filter(({ ok }) => !ok).map(({ subject, detail }) => [subject.split(' ')[2], detail]),
    ).toMatchInlineSnapshot(`
        [
          [
            "EarnFactory",
            "runtime differs apart from immutables and metadata",
          ],
          [
            "EarnVault",
            "no runtime code",
          ],
          [
            "EarnFees",
            "read failed: Existing engine runtime has inconsistent immutable values",
          ],
        ]
      `)
  })
})

describe('chainChecks', () => {
  test('requires the network chain and each record genesis', async () => {
    const live = client({ chainId: 1, genesis: `0x${'11'.repeat(32)}` })
    const profiles = [{ profile: { id: 'p' }, record: record(), earlier: [] }] as never
    expect(await failures(chainChecks(live, hostedEnvironments.moderato, profiles)))
      .toMatchInlineSnapshot(`
      [
        "RPC serves chain 42431: chain 1",
        "the chain has the recorded genesis: genesis 0x1111111111111111111111111111111111111111111111111111111111111111",
      ]
    `)
  })
})

describe('earlierRecordAddresses', () => {
  const recordPath = '/repo/profiles/p/deployment.json'
  const git = (shallow: string, versions: Record<string, string>) => (args: readonly string[]) => {
    if (args[1] === '--is-shallow-repository') return shallow
    if (args[1] === '--show-toplevel') return '/repo\n'
    if (args[0] === 'log') return Object.keys(versions).join('\n')
    const version = versions[args[1]!.split(':')[0]!]
    if (version === undefined) throw new Error('missing')
    return version
  }

  test('reads every committed version of the record, newest first', () => {
    const versions = {
      c2: JSON.stringify({ addresses: { earnRouter: address('2').toLowerCase(), note: 'x' } }),
      c1: 'not json',
      c0: JSON.stringify({ addresses: { earnRouter: address('1') } }),
    }
    expect(earlierRecordAddresses(recordPath, git('false', versions))).toEqual([
      { earnRouter: address('2') },
      { earnRouter: address('1') },
    ])
  })

  test('refuses a shallow clone, which lacks the replaced routers', () => {
    expect(() => earlierRecordAddresses(recordPath, git('true\n', {}))).toThrow(
      /fetch the full history/,
    )
  })
})

describe('liveStateSummary', () => {
  test('lists failures first and escapes table cells', () => {
    expect(
      liveStateSummary('moderato', [
        { subject: 'a', check: 'passes', ok: true },
        { subject: 'b|c', check: 'fails', ok: false, detail: 'one\ntwo' },
      ]),
    ).toMatchInlineSnapshot(`
      "## Live state · moderato

      2 checks: 1 passed, 1 failed

      | Status | Subject | Check | Detail |
      | --- | --- | --- | --- |
      | FAIL | b\\|c | fails | one two |
      | PASS | a | passes |  |
      "
    `)
  })
})
