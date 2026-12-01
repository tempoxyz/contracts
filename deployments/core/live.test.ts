import { getAddress, keccak256, type Address, type Hex } from 'viem'
import { Addresses } from 'viem/tempo'
import { cpSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, test } from 'vitest'

import { hostedEnvironments } from '../chain/tempo.js'
import {
  chainChecks,
  earlierRecordAddresses,
  liveStateSummary,
  loadLiveStateProfiles,
  main,
  networkRpc,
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
const block = 77n

/**
 * A read-only client answering \`<address>.<function>(<args>)\` keys; any other read reverts. Each
 * read's block goes into \`blocks\`.
 */
function client(
  values: Record<string, unknown>,
  codes: Record<string, Hex> = {},
  blocks: (bigint | undefined)[] = [],
): LiveStateClient {
  return {
    readContract: async ({
      address: target,
      functionName,
      args,
      blockNumber,
    }: {
      address: Address
      functionName: string
      args?: readonly unknown[]
      blockNumber?: bigint
    }) => {
      blocks.push(blockNumber)
      const key = `${target}.${functionName}${args?.length ? `(${args.join(',')})` : ''}`
      if (!(key in values)) throw new Error(`execution reverted: ${key}`)
      return values[key]
    },
    getCode: async ({ address: target }: { address: Address }) => codes[target] ?? '0x',
    getStorageAt: async ({ address: target }: { address: Address }) =>
      values[`${target}.implementationSlot`] as Hex | undefined,
    getChainId: async () => values.chainId as number,
    getBlock: async () => ({ hash: values.genesis }),
    getBlockNumber: async () => block,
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
  test('passes a vault holding its locked unit and EarnFees its claims plus one, all at one block', async () => {
    const blocks: (bigint | undefined)[] = []
    const checks = await Promise.all(vaultChecks(client(vault(), {}, blocks), 'p', record(), block))
    expect(checks.map(({ check, ok, detail }) => [check, ok, detail])).toMatchInlineSnapshot(`
      [
        [
          "isAccountingAligned()",
          true,
          undefined,
        ],
        [
          "locks 2 EarnShare out of its active supply, or none",
          true,
          undefined,
        ],
        [
          "asset held (reported only)",
          true,
          "0",
        ],
        [
          "holds at least its locked EarnShare unit",
          true,
          undefined,
        ],
        [
          "holds at least totalClaimableEarnShares() + its locked EarnShare unit",
          true,
          undefined,
        ],
      ]
    `)
    expect(new Set(blocks)).toEqual(new Set([block]))
  })

  test('passes EarnShare and asset anyone sent the vault or EarnFees, reporting the asset', async () => {
    const donated = vault({
      [`${contracts.asset}.balanceOf(${contracts.earnVault})`]: 1n,
      [`${contracts.earnShare}.balanceOf(${contracts.earnVault})`]: 5n,
      [`${contracts.earnShare}.balanceOf(${contracts.earnFees})`]: 9n,
    })
    const checks = await Promise.all(vaultChecks(client(donated), 'p', record(), block))
    expect(checks.every(({ ok }) => ok)).toBe(true)
    expect(checks.find(({ check }) => check.startsWith('asset held'))?.detail).toBe('1')
  })

  test('expects no locked units from an implementation that locks none', async () => {
    const old = vault({
      [`${contracts.earnShare}.totalSupply`]: 1000n,
      [`${contracts.earnShare}.balanceOf(${contracts.earnVault})`]: 0n,
      [`${contracts.earnShare}.balanceOf(${contracts.earnFees})`]: 7n,
    })
    expect(await failures(vaultChecks(client(old), 'p', record(), block))).toEqual([])
    // The same balances under a vault that locks two units leave each holder short.
    const short = { ...old, [`${contracts.earnShare}.totalSupply`]: 1002n }
    expect(await failures(vaultChecks(client(short), 'p', record(), block))).toMatchInlineSnapshot(`
      [
        "holds at least its locked EarnShare unit: holds 0, locked supply 2",
        "holds at least totalClaimableEarnShares() + its locked EarnShare unit: holds 7, claimable 7, locked supply 2",
      ]
    `)
  })

  test('reports misaligned accounting and a shortfall in EarnFees', async () => {
    const broken = vault({
      [`${contracts.earnVault}.isAccountingAligned`]: false,
      [`${contracts.earnShare}.balanceOf(${contracts.earnFees})`]: 7n,
    })
    expect(await failures(vaultChecks(client(broken), 'p', record(), block)))
      .toMatchInlineSnapshot(`
      [
        "isAccountingAligned(): not aligned",
        "holds at least totalClaimableEarnShares() + its locked EarnShare unit: holds 7, claimable 7, locked supply 2",
      ]
    `)
  })

  test('rejects any other amount of locked supply', async () => {
    const odd = vault({ [`${contracts.earnShare}.totalSupply`]: 1001n })
    expect(await failures(vaultChecks(client(odd), 'p', record(), block))).toContain(
      'locks 2 EarnShare out of its active supply, or none: locks 1',
    )
  })

  test('turns a reverted read into a failed check', async () => {
    const { [`${contracts.earnShare}.totalSupply`]: _, ...rest } = vault()
    expect(await failures(vaultChecks(client(rest), 'p', record(), block))).toMatchInlineSnapshot(`
      [
        "locks 2 EarnShare out of its active supply, or none: read failed: execution reverted: 0x000000000000000000000000000000000000000C.totalSupply",
        "holds at least its locked EarnShare unit: read failed: execution reverted: 0x000000000000000000000000000000000000000C.totalSupply",
        "holds at least totalClaimableEarnShares() + its locked EarnShare unit: read failed: execution reverted: 0x000000000000000000000000000000000000000C.totalSupply",
      ]
    `)
  })
})

describe('recordRuntimeChecks', () => {
  const vaultCode = '0x6001' as const
  const implementation = address('f')
  const implementationCode = '0x6002' as const
  const fees = address('d')
  const clone = (target: Address) =>
    `0x363d3d373d3d3d363d73${target.slice(2).toLowerCase()}5af43d82803e903d91602b57fd5bf3` as Hex
  const feesImplementation = address('1f')
  const proxied = record({
    runtimeCodeHashes: {
      earnVault: keccak256(vaultCode),
      earnFees: keccak256(clone(feesImplementation)),
    },
    addresses: { earnVault: contracts.earnVault, earnFees: fees },
    source: {
      contracts: {
        earnVault: {
          kind: 'erc1967-proxy',
          implementation,
          implementationCodeHash: keccak256(implementationCode),
        },
        earnFees: {
          kind: 'minimal-proxy',
          implementation: feesImplementation,
          implementationCodeHash: keccak256(implementationCode),
        },
      },
    } as unknown as EarnDeploymentRecord['source'],
  })
  const slot = (target: Address) => `0x${target.slice(2).padStart(64, '0').toLowerCase()}`

  test('passes recorded runtimes, a proxy at its recorded implementation, and a clone of its own', async () => {
    const live = client(
      { [`${contracts.earnVault}.implementationSlot`]: slot(implementation) },
      {
        [contracts.earnVault]: vaultCode,
        [implementation]: implementationCode,
        [fees]: clone(feesImplementation),
        [feesImplementation]: implementationCode,
      },
    )
    expect(await failures(recordRuntimeChecks(live, 'p', proxied))).toEqual([])
  })

  test('reports changed code, a moved proxy, a clone of another implementation, and missing code', async () => {
    const live = client(
      { [`${contracts.earnVault}.implementationSlot`]: slot(address('12')) },
      { [contracts.earnVault]: '0x6003', [fees]: clone(address('13')) },
    )
    expect(await failures(recordRuntimeChecks(live, 'p', proxied))).toMatchInlineSnapshot(`
      [
        "runs its recorded runtime: runtime hash 0x5f83c96b7241c72d34bb6445edea0d92e0670323a1f360a8cd31d982f713c687",
        "runs its recorded runtime: runtime hash 0x124787cd33af4a91148bc5521374b123cb0c5aaa5b0f02ff8d9bf1bb816791b8",
        "points at implementation 0x000000000000000000000000000000000000000F: points at 0x0000000000000000000000000000000000000012",
        "implementation 0x000000000000000000000000000000000000000F runs its recorded code: no runtime code",
        "delegates to implementation 0x000000000000000000000000000000000000001F: runtime is not an EIP-1167 clone of it",
        "implementation 0x000000000000000000000000000000000000001F runs its recorded code: no runtime code",
      ]
    `)
  })
})

describe('releaseRuntimeChecks', () => {
  const network = hostedEnvironments.mainnet
  const registry = networkReleases('mainnet')
  // PUSH32 <immutable> PUSH32 <immutable> PUSH1 1, with the immutable's two copies at bytes 1 and 34.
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
  const factory = (tip20Factory: Address) => ({
    [`${registry.earn}.tip20Factory`]: tip20Factory,
    [`${registry.earn}.earnVaultImplementation`]: address('21'),
    [`${registry.earn}.earnFeesImplementation`]: address('22'),
  })
  const released = [
    registry.earn,
    address('21'),
    address('22'),
    ...Object.entries(registry).flatMap(([key, value]) => (key !== 'earn' && value ? [value] : [])),
  ]
  const run = async (
    code: (target: Address) => Hex,
    tip20Factory: Address = Addresses.tip20Factory,
  ) => {
    const live = client(
      factory(tip20Factory),
      Object.fromEntries(released.map((target) => [target, code(target)])),
    )
    return Promise.all(await releaseRuntimeChecks(live, network, () => compiled))
  }

  test('checks every registry release, the core implementations and TIP-20 factory, ignoring immutable values', async () => {
    const checks = await run(() => runtime('ab'.repeat(32)))
    expect(checks.every(({ ok }) => ok)).toBe(true)
    expect(checks.map(({ subject, check }) => `${subject.split(' ')[2]}: ${check}`))
      .toMatchInlineSnapshot(`
        [
          "EarnFactory: runs this checkout's build",
          "EarnFactory: uses TIP-20 factory 0x20Fc000000000000000000000000000000000000",
          "EarnVault: runs this checkout's build",
          "EarnFees: runs this checkout's build",
          "EarnRewardsFactory: runs this checkout's build",
          "ERC4626EngineFactory: runs this checkout's build",
          "ZoneRouterFactory: runs this checkout's build",
          "SendSpender: runs this checkout's build",
        ]
      `)
  })

  test('reports changed code, missing code, disagreeing immutable copies, and another TIP-20 factory', async () => {
    const checks = await run(
      (target) =>
        target === registry.earn
          ? runtime('ab'.repeat(32), '6002')
          : target === address('21')
            ? '0x'
            : target === address('22')
              ? (`0x7f${'ab'.repeat(32)}7f${'cd'.repeat(32)}6001` as Hex)
              : runtime('00'.repeat(32)),
      address('99'),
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
          "EarnFactory",
          "uses 0x0000000000000000000000000000000000000099",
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
  const profiles = (hash: Hex) =>
    [
      {
        profile: { id: 'p' },
        record: record({ target: { chainId: 1, genesisHash: hash } as never }),
        earlier: [],
      },
    ] as never

  test('requires the network chain and each record genesis', async () => {
    const live = client({ chainId: 1, genesis: `0x${'11'.repeat(32)}` })
    expect(await failures(chainChecks(live, hostedEnvironments.moderato, profiles(genesisHash))))
      .toMatchInlineSnapshot(`
      [
        "RPC serves chain 42431: chain 1",
        "the chain has the recorded genesis: genesis 0x1111111111111111111111111111111111111111111111111111111111111111",
      ]
    `)
  })

  test('compares genesis hashes regardless of hex case', async () => {
    const live = client({
      chainId: hostedEnvironments.moderato.chainId,
      genesis: `0x${'ab'.repeat(32)}`,
    })
    expect(
      await failures(
        chainChecks(live, hostedEnvironments.moderato, profiles(`0x${'AB'.repeat(32)}`)),
      ),
    ).toEqual([])
  })
})

describe('earlierRecordAddresses', () => {
  const recordPath = '/repo/profiles/p/deployment.json'
  const target = { chainId: 42431, genesisHash }
  const version = (
    addresses: Record<string, string>,
    chainId = 42431,
    genesis: string = genesisHash,
  ) => JSON.stringify({ target: { chainId, genesisHash: genesis }, addresses })
  // Versions keyed by \`<commit>:<path>\`, newest first.
  const git =
    (shallow: string, versions: Record<string, string>, calls: (readonly string[])[] = []) =>
    (args: readonly string[]) => {
      calls.push(args)
      if (args[1] === '--is-shallow-repository') return shallow
      if (args[1] === '--show-toplevel') return '/repo\n'
      if (args[0] === 'log')
        return Object.keys(versions)
          .map((key) => `\0${key.split(':')[0]}\n\n${key.split(':')[1]}\n`)
          .join('')
      const content = versions[args[1]!]
      if (content === undefined) throw new Error('fatal: bad object')
      return content
    }

  test('reads every version across a rename, newest first, from the record chain only', () => {
    const calls: (readonly string[])[] = []
    const versions = {
      'c3:profiles/p/deployment.json': version({
        earnRouter: address('3').toLowerCase(),
        note: 'x',
      }),
      'c2:profiles/old/deployment.json': 'not json',
      'c1:profiles/old/deployment.json': version({ earnRouter: address('1') }),
      'c0:profiles/old/deployment.json': version({ earnRouter: address('9') }, 4217),
      'cg:profiles/old/deployment.json': version(
        { earnRouter: address('8') },
        42431,
        `0x${'11'.repeat(32)}`,
      ),
    }
    expect(earlierRecordAddresses(recordPath, target, git('false', versions, calls))).toEqual([
      { earnRouter: address('3') },
      { earnRouter: address('1') },
    ])
    expect(calls.find((args) => args[0] === 'log')).toEqual([
      'log',
      '--follow',
      '--diff-filter=d',
      '--format=%x00%H',
      '--name-only',
      '--',
      'profiles/p/deployment.json',
    ])
  })

  test('fails when git cannot read a version', () => {
    const log = git('false', { 'c1:profiles/p/deployment.json': version({}) })
    const broken = (args: readonly string[]) =>
      args[0] === 'show'
        ? (() => {
            throw new Error('fatal: bad object c1')
          })()
        : log(args)
    expect(() => earlierRecordAddresses(recordPath, target, broken)).toThrow(/bad object/)
  })

  test('refuses a shallow clone, which lacks the replaced routers', () => {
    expect(() => earlierRecordAddresses(recordPath, target, git('true\n', {}))).toThrow(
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

describe('networkRpc', () => {
  const network = hostedEnvironments.moderato
  const credentials = { TEMPO_RPC_USERNAME: 'user', TEMPO_RPC_PASSWORD: 'secret' }

  test('never sends RPC credentials to the public RPC', () => {
    const rpc = networkRpc(credentials, network)
    expect(rpc.headers).toBeUndefined()
    expect(rpc.url).toBe(new URL(network.rpcUrl).href)
  })

  test('sends them with the RPC they belong to', () => {
    const rpc = networkRpc({ ...credentials, TEMPO_RPC_URL: 'https://rpc.example/key' }, network)
    expect(rpc.url).toBe('https://rpc.example/key')
    expect(rpc.headers?.Authorization).toBe(
      `Basic ${Buffer.from('user:secret').toString('base64')}`,
    )
  })
})

describe('loadLiveStateProfiles', () => {
  test("never loads another network's records, so a broken one cannot stop this network", () => {
    const directory = mkdtempSync(join(tmpdir(), 'live-state-'))
    try {
      const source = fileURLToPath(new URL('../../profiles/e2e-moderato', import.meta.url))
      cpSync(source, join(directory, 'e2e-moderato'), { recursive: true })
      writeFileSync(join(directory, 'e2e-moderato', 'deployment.json'), '{}')
      expect(loadLiveStateProfiles(directory, hostedEnvironments.mainnet)).toEqual([])
      expect(() => loadLiveStateProfiles(directory, hostedEnvironments.moderato)).toThrow()
    } finally {
      rmSync(directory, { recursive: true, force: true })
    }
  })
})

describe('main', () => {
  test.each(['--profiles', '--summary', '--network'])('rejects an empty %s', async (flag) => {
    await expect(main([flag, ''])).rejects.toThrow(`${flag} requires a value`)
  })
})
