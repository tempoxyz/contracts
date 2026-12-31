import { describe, expect, test, vi } from 'vitest'
import {
  encodeAbiParameters,
  encodeEventTopics,
  getAbiItem,
  getAddress,
  keccak256,
  stringToBytes,
  type Abi,
  type Address,
  type Log,
  type Hex,
} from 'viem'
import {
  cardFactoryAbi,
  earnFactoryAbi,
  erc4626EngineFactoryAbi,
  zoneRouterFactoryAbi,
} from '../abis/index.js'

import { parseEarnDeploymentProfile } from './profile.js'
import type { EarnDeploymentRecord } from './record.js'
import {
  VerifierUnavailableError,
  verifyContractSource,
  verifyDeploymentSources,
  verifyRecordedDeploymentSources,
  verifyRecordedStepCreation,
  type VerificationDependencies,
} from './verify.js'

const address = (suffix: string) => `0x${suffix.padStart(40, '0')}` as const
const transaction = `0x${'1'.repeat(64)}` as const
const engine = address('1')
const earnFees = address('2')
const earnShare = address('3')
const earnVault = address('4')
const coreFactory = address('5')
const tip20Factory = address('6')
const vaultImplementation = address('7')
const feesImplementation = address('8')
const implementationRuntime = '0x6000' as const
const implementationCodeHash = keccak256(implementationRuntime)

const profile = parseEarnDeploymentProfile(
  {
    version: 1,
    id: 'source-verification-test',
    chainId: 42431,
    owner: address('a'),
    engine: { kind: 'veda', address: engine },
  },
  { deployer: address('9'), factories: { earn: coreFactory, erc4626Engine: address('c') } },
)
const actions = {
  'deploy-core': {
    completedAt: '2026-01-01T00:00:00.000Z',
    verification: 'broadcast' as const,
    transactions: [transaction],
  },
  'bind-core': {
    completedAt: '2026-01-01T00:00:00.000Z',
    verification: 'chain' as const,
    transactions: [],
  },
}
const addresses = { asset: address('b'), engine, earnFees, earnShare, earnVault }
const contracts = {
  ERC1967Proxy: 'lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy',
  ERC4626Engine: 'src/earn/engines/erc4626/ERC4626Engine.sol:ERC4626Engine',
  VedaEngine: 'src/earn/engines/veda/VedaEngine.sol:VedaEngine',
  PropAMMEngine: 'src/earn/engines/propamm/PropAMMEngine.sol:PropAMMEngine',
} as const

function verifiedContract(verifiedAddress: string, name: keyof typeof contracts) {
  const fullyQualifiedName = contracts[name]
  const sourcePath = fullyQualifiedName.slice(0, fullyQualifiedName.lastIndexOf(':'))
  return {
    address: verifiedAddress,
    fullyQualifiedName,
    match: 'exact_match',
    name,
    sources: { [sourcePath]: { content: `canonical:${sourcePath}` } },
    transactionHash: name === 'ERC1967Proxy' ? transaction : undefined,
  }
}

function dependencies(engineName = 'VedaEngine') {
  const names = new Map([
    [engine.toLowerCase(), engineName],
    [earnVault.toLowerCase(), 'ERC1967Proxy'],
  ])
  return {
    fetch: vi.fn(async (input) => {
      const url = String(input)
      const matched = [...names].find(([candidate]) => url.toLowerCase().includes(candidate))
      if (!matched) return new Response('{}', { status: 404 })
      const [verifiedAddress, name] = matched as [string, keyof typeof contracts]
      return Response.json(verifiedContract(verifiedAddress, name))
    }) as unknown as typeof fetch,
    pause: vi.fn(async () => undefined),
    readSource: vi.fn((path: string) => `canonical:${path.replace('/repo/', '')}`),
    spawn: vi.fn(),
    compilerArguments: vi.fn((): string[] => []),
    sourcePaths: vi.fn((_root: string, contract: string) => [
      contract.slice(0, contract.lastIndexOf(':')),
    ]),
  } satisfies VerificationDependencies
}

function creationLog(
  abi: Abi,
  name: string,
  emitter: Address,
  args: Record<string, Address | string>,
  values: unknown[],
): Log {
  const event = getAbiItem({ abi, name })
  if (event?.type !== 'event') throw new Error('Expected event ABI')
  return {
    address: emitter,
    topics: encodeEventTopics({ abi, eventName: name, args }) as Log['topics'],
    data: encodeAbiParameters(
      event.inputs.filter((input) => !input.indexed),
      values,
    ),
    removed: false,
  } as Log
}

function client() {
  return {
    getTransactionReceipt: vi.fn(async () => ({
      status: 'success' as const,
      transactionHash: transaction,
      contractAddress: null,
      logs: [
        creationLog(
          earnFactoryAbi,
          'EarnStackDeployed',
          coreFactory,
          { earnVault, earnShare, earnFees },
          [
            engine,
            address('b'),
            address('a'),
            transaction,
            address('0'),
            address('0'),
            0n,
            0,
            0n,
            transaction,
            transaction,
            transaction,
            transaction,
          ],
        ),
        creationLog(
          erc4626EngineFactoryAbi,
          'ERC4626EngineDeployed',
          address('c'),
          { engine, vault: address('d'), owner: address('1') },
          [address('b'), transaction, transaction],
        ),
        creationLog(
          zoneRouterFactoryAbi,
          'RouterDeployed',
          address('fac'),
          { router: address('70'), modeHash: transaction },
          [
            {
              zoneId: 7,
              enabledOps: 1,
              earnVault,
              privateAsset: address('b'),
              pool: address('0'),
              customerId: transaction,
              spenders: [],
            },
          ],
        ),
      ],
    })),
    getCode: vi.fn(async ({ address: requested }: { address: string }) =>
      requested.toLowerCase() === earnFees.toLowerCase()
        ? `0x363d3d373d3d3d363d73${feesImplementation.slice(2)}5af43d82803e903d91602b57fd5bf3`
        : implementationRuntime,
    ),
    getStorageAt: vi.fn(async () => `0x${'0'.repeat(24)}${vaultImplementation.slice(2)}`),
    readContract: vi.fn(async ({ functionName }: { functionName: string }) => {
      if (functionName === 'tip20Factory') return tip20Factory
      if (functionName === 'earnVaultImplementation') return vaultImplementation
      if (functionName === 'earnFeesImplementation') return feesImplementation
      throw new Error(`Unexpected read ${functionName}`)
    }),
  }
}

type RecordedOptions = Parameters<typeof verifyRecordedDeploymentSources>[0]

/** Source verification options over the fixture record; `source` makes it a recorded record. */
function run(
  overrides: Partial<Omit<RecordedOptions, 'record'>> & { record?: object; source?: object } = {},
): RecordedOptions {
  const { record, source, ...rest } = overrides
  return {
    client: client() as never,
    environment: {},
    profile,
    record: (record ??
      (source ? { source, actions, addresses } : { actions, addresses })) as EarnDeploymentRecord,
    root: '/repo',
    rpcUrl: 'https://rpc.example',
    ...rest,
  }
}

/** A router created through the released ZoneRouterFactory, recorded as its external address. */
function releasedFactoryRun() {
  const factory = address('fac')
  const router = address('70')
  const runtime = dependencies()
  const factoryContract = {
    address: factory,
    name: 'ZoneRouterFactory',
    fullyQualifiedName: 'src/zone/ZoneRouterFactory.sol:ZoneRouterFactory',
    match: 'exact_match',
    sources: {
      'src/zone/ZoneRouterFactory.sol': { content: 'canonical:src/zone/ZoneRouterFactory.sol' },
    },
  }
  runtime.readSource = vi.fn((path: string) => `canonical:${path.replace(/^\/checkout\//, '')}`)
  runtime.fetch = vi.fn(async (input) => {
    const url = String(input).toLowerCase()
    if (url.includes(factory.toLowerCase())) return Response.json(factoryContract)
    if (url.includes(router.toLowerCase()))
      return Response.json({
        address: router,
        name: 'ZoneRouter',
        fullyQualifiedName: 'src/zone/ZoneRouter.sol:ZoneRouter',
        match: 'exact_match',
        transactionHash: transaction,
        sources: { 'src/zone/ZoneRouter.sol': { content: 'canonical:src/zone/ZoneRouter.sol' } },
      })
    return dependencies().fetch(input)
  }) as unknown as typeof fetch
  const options = run({
    root: '/checkout',
    profile: {
      ...profile,
      zoneRouter: { zoneId: 7, ops: ['spend'], spenders: [address('5e')] },
    },
    record: {
      actions: {
        ...actions,
        'deploy-zone-router': {
          completedAt: '2026-01-01T00:00:00.000Z',
          verification: 'broadcast',
          transactions: [transaction],
        },
      },
      addresses: { ...addresses, zoneRouterFactory: factory, zoneRouter: router },
    },
  })
  return { options, runtime, factoryContract }
}

function directControllerRun() {
  const controller = address('c0')
  const hash = `0x${'c'.repeat(64)}` as const
  const sourcePath = 'src/earn/rewards/EarnContributionController.sol'
  const constructorArgs = encodeAbiParameters(
    [{ type: 'address' }, { type: 'address' }],
    [earnVault, profile.owner],
  )
  const contract = {
    address: controller,
    fullyQualifiedName: `${sourcePath}:EarnContributionController`,
    match: 'exact_match',
    name: 'EarnContributionController',
    sources: { [sourcePath]: { content: `canonical:${sourcePath}` } },
    transactionHash: hash,
    creationBytecode: { bytecode: '0x60016003556001601160003960016000f300' },
  }
  const minedTransaction = {
    hash: hash as Hex,
    from: profile.deployer,
    to: null as Address | null,
    input: `${contract.creationBytecode.bytecode}${constructorArgs.slice(2)}` as Hex,
  }
  const rpc = {
    ...client(),
    getTransaction: vi.fn(async () => minedTransaction),
  }
  const receipt = rpc.getTransactionReceipt
  rpc.getTransactionReceipt = vi.fn(async (parameters?: { hash: Hex }) =>
    parameters?.hash === hash
      ? { status: 'success' as const, transactionHash: hash, contractAddress: controller, logs: [] }
      : receipt(),
  ) as typeof receipt
  const runtime = dependencies()
  const fetch = runtime.fetch
  runtime.fetch = vi.fn(async (input) =>
    String(input).toLowerCase().includes(controller.toLowerCase())
      ? Response.json(contract)
      : fetch(input),
  ) as unknown as typeof fetch
  const options = run({
    client: rpc as never,
    profile: {
      ...profile,
      targetYield: {
        startTimestamp: 1_800_000_000,
        endTimestamp: 1_800_086_400,
        intervalSeconds: 86_400,
        annualRate: { bps: 500 },
        funding: [{ wallet: address('f'), remainder: true }],
      },
    },
    record: {
      addresses: { ...addresses, earnContributionController: controller },
      actions: {
        ...actions,
        'deploy-contribution-controller': {
          ...actions['deploy-core'],
          transactions: [hash],
        },
      },
    },
  })
  return { options, runtime, rpc, contract, minedTransaction, constructorArgs }
}

// Terminal Solidity 0.8.36 metadata captured from Tempo verifier match 29712 (testnet router).
// Its creationBytecode.cborAuxdata is null; the compiler bytes themselves supply the trailer boundary.
const solidityMetadata =
  'a26469706673582212204c899a1ea253fbc50fb0b72b2713033892383111d799842d3d02bb6dc73c1f8c64736f6c63430008240033'

async function partialControllerRun() {
  const fixture = directControllerRun()
  const { contract, minedTransaction, constructorArgs, options, runtime } = fixture
  contract.match = 'match'
  contract.creationBytecode.bytecode += `fe${solidityMetadata}`
  Object.assign(contract.creationBytecode, { cborAuxdata: null })
  Object.assign(contract, {
    compiler: 'solc',
    compilerVersion: '0.8.36+commit.8a079791',
    language: 'Solidity',
    compilerSettings: { metadata: { bytecodeHash: 'ipfs', appendCBOR: true } },
  })
  minedTransaction.input = `${contract.creationBytecode.bytecode}${constructorArgs.slice(2)}` as Hex
  options.record.source = (await verifyDeploymentSources(
    options,
    runtime,
  )) as EarnDeploymentRecord['source']
  // The original compiler metadata digest differs from the verifier's recompilation; code and args do not.
  contract.creationBytecode.bytecode = contract.creationBytecode.bytecode.replace(
    '4c899a1ea253fbc50fb0b72b2713033892383111d799842d3d02bb6dc73c1f8c',
    '11'.repeat(32),
  )
  return fixture
}

describe('deployment source verification', () => {
  test('hashes source inputs in the same order under any operator locale', async () => {
    const runtime = dependencies()
    const engineSources = {
      'lib/forge-std/src/check.sol': { content: 'canonical:lib/forge-std/src/check.sol' },
      'lib/forge-std/src/hash.sol': { content: 'canonical:lib/forge-std/src/hash.sol' },
      'src/earn/engines/veda/VedaEngine.sol': {
        content: 'canonical:src/earn/engines/veda/VedaEngine.sol',
      },
    }
    runtime.sourcePaths = vi.fn((_root: string, contract: string) =>
      contract.endsWith(':VedaEngine')
        ? Object.keys(engineSources)
        : [contract.slice(0, contract.lastIndexOf(':'))],
    )
    runtime.fetch = vi.fn(async (input) => {
      const url = String(input)
      if (url.toLowerCase().includes(engine.toLowerCase())) {
        return Response.json({ ...verifiedContract(engine, 'VedaEngine'), sources: engineSources })
      }
      return dependencies().fetch(input)
    }) as unknown as typeof fetch
    const hash = async () =>
      (await verifyDeploymentSources(run(), runtime)).contracts.engine as {
        sourceInputsHash: string
      }
    const expected = (await hash()).sourceInputsHash
    // Czech collation sorts 'ch' after 'h', so check.sol would follow hash.sol under the default.
    const compare = String.prototype.localeCompare
    const czech = vi.spyOn(String.prototype, 'localeCompare').mockImplementation(function (
      this: string,
      that: string,
      locales?: Intl.LocalesArgument,
      options?: Intl.CollatorOptions,
    ) {
      return compare.call(this, that, locales ?? 'cs', options)
    })
    try {
      expect((await hash()).sourceInputsHash).toBe(expected)
    } finally {
      czech.mockRestore()
    }
  })

  test('reports an unreachable verifier as unavailable, and a refusal as definitive', async () => {
    const unreachable = dependencies()
    unreachable.fetch = vi.fn(
      async () => new Response('', { status: 503 }),
    ) as unknown as typeof fetch
    await expect(verifyDeploymentSources(run(), unreachable)).rejects.toBeInstanceOf(
      VerifierUnavailableError,
    )

    const offline = dependencies()
    offline.fetch = vi.fn(async () => {
      throw new TypeError('fetch failed')
    }) as unknown as typeof fetch
    await expect(verifyDeploymentSources(run(), offline)).rejects.toBeInstanceOf(
      VerifierUnavailableError,
    )

    const refused = dependencies()
    refused.fetch = vi.fn(async () => new Response('', { status: 403 })) as unknown as typeof fetch
    const error = await verifyDeploymentSources(run(), refused).catch((caught: unknown) => caught)
    expect(error).toBeInstanceOf(Error)
    expect(error).not.toBeInstanceOf(VerifierUnavailableError)
    expect(refused.fetch).toHaveBeenCalledTimes(1)
  })

  test('treats a non-canonical source as definitive, not unavailable', async () => {
    const runtime = dependencies()
    runtime.readSource = vi.fn(() => 'something else')
    const error = await verifyDeploymentSources(
      run({ submitMissing: true } as never),
      runtime,
    ).catch((caught: unknown) => caught)
    expect(error).toBeInstanceOf(Error)
    expect(error).not.toBeInstanceOf(VerifierUnavailableError)
  })

  test('requires canonical existing PropAMM source and records its verification', async () => {
    const verification = await verifyDeploymentSources(
      run({ profile: { ...profile, engine: { kind: 'propamm', address: engine } } }),
      dependencies('PropAMMEngine'),
    )
    expect(verification.contracts.engine).toMatchObject({ name: 'PropAMMEngine' })
  })

  test('records exact source, ERC-1967, minimal-proxy, and protocol-native provenance', async () => {
    const runtime = dependencies()
    const verification = await verifyDeploymentSources(run(), runtime)

    expect(verification).toEqual({
      contractVerification: 'verified',
      verifierUrl: 'https://contracts.tempo.xyz',
      contracts: {
        engine: {
          kind: 'source',
          name: 'VedaEngine',
          match: 'exact_match',
          sourceInputsHash: expect.stringMatching(/^0x[0-9a-f]{64}$/),
        },
        earnVault: {
          kind: 'erc1967-proxy',
          name: 'ERC1967Proxy',
          match: 'exact_match',
          sourceInputsHash: expect.stringMatching(/^0x[0-9a-f]{64}$/),
          implementation: vaultImplementation,
          implementationCodeHash,
        },
        earnFees: {
          kind: 'minimal-proxy',
          implementation: feesImplementation,
          implementationCodeHash,
        },
        earnShare: { kind: 'protocol-native', factory: tip20Factory },
      },
    })
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('submits a missing factory-created contract and records only an exact match', async () => {
    const erc4626Profile = parseEarnDeploymentProfile(
      {
        version: 1,
        id: 'source-submission-test',
        chainId: 42431,
        owner: address('9'),
        engine: {
          kind: 'erc4626',
          venue: address('d'),
        },
      },
      { deployer: address('1'), factories: { earn: coreFactory, erc4626Engine: address('c') } },
    )
    const runtime = dependencies()
    let engineLookups = 0
    runtime.fetch = vi.fn(async (input) => {
      const url = String(input)
      if (url.endsWith('/v2/verify/job')) {
        return Response.json({
          isJobCompleted: true,
          contract: { address: engine, match: 'exact_match', name: 'ERC4626Engine' },
          error: null,
        })
      }
      if (url.toLowerCase().includes(engine.toLowerCase())) {
        engineLookups++
        return engineLookups === 1
          ? new Response('{}', { status: 404 })
          : Response.json({
              ...verifiedContract(engine, 'ERC4626Engine'),
              transactionHash: transaction,
            })
      }
      return dependencies().fetch(input)
    }) as unknown as typeof fetch
    runtime.spawn = vi.fn(() => ({
      status: 0,
      stdout: '',
      stderr: 'Verification Job ID: `job`',
    })) as unknown as typeof runtime.spawn

    await expect(
      verifyDeploymentSources(
        run({
          environment: {
            PATH: '/bin',
            DEPLOYER_PRIVATE_KEY: 'must-not-leak',
            ZONE_ADMIN_PRIVATE_KEY: 'must-not-leak',
          },
          profile: erc4626Profile,
          record: {
            actions: {
              ...actions,
              'deploy-engine': {
                completedAt: '2026-01-01T00:00:00.000Z',
                verification: 'broadcast',
                transactions: [transaction],
              },
            },
            addresses,
          },
        }),
        runtime,
      ),
    ).resolves.toMatchObject({
      contracts: { engine: { name: 'ERC4626Engine', match: 'exact_match' } },
    })
    expect(runtime.spawn).toHaveBeenCalledTimes(1)
    const [, arguments_, spawnOptions] = runtime.spawn.mock.calls[0]!
    expect(arguments_).toEqual(
      expect.arrayContaining([
        'verify-contract',
        engine,
        'src/earn/engines/erc4626/ERC4626Engine.sol:ERC4626Engine',
        '--creation-transaction-hash',
        transaction,
      ]),
    )
    expect(spawnOptions?.env).toEqual({
      PATH: '/bin',
      FOUNDRY_PROFILE: 'deploy',
      FOUNDRY_ETH_RPC_URL: 'https://rpc.example',
    })
    expect(arguments_).not.toContain('--rpc-url')
  })

  test('retries a submission the verifier failed, and fails a compile error at once', async () => {
    const erc4626Profile = parseEarnDeploymentProfile(
      {
        version: 1,
        id: 'source-submission-failure-test',
        chainId: 42431,
        owner: address('9'),
        engine: { kind: 'erc4626', venue: address('d') },
      },
      { deployer: address('1'), factories: { earn: coreFactory, erc4626Engine: address('c') } },
    )
    const submitting = (stderr: string) => {
      const runtime = dependencies()
      runtime.fetch = vi.fn(async (input) =>
        String(input).toLowerCase().includes(engine.toLowerCase())
          ? new Response('{}', { status: 404 })
          : dependencies().fetch(input),
      ) as unknown as typeof fetch
      runtime.spawn = vi.fn(() => ({
        status: 1,
        stdout: '',
        stderr,
      })) as unknown as typeof runtime.spawn
      return runtime
    }
    const options = run({
      profile: erc4626Profile,
      record: {
        actions: {
          ...actions,
          'deploy-engine': {
            completedAt: '2026-01-01T00:00:00.000Z',
            verification: 'broadcast',
            transactions: [transaction],
          },
        },
        addresses,
      },
    })

    const rateLimited = submitting('Error: request failed with status code 429 Too Many Requests')
    await expect(verifyDeploymentSources(options, rateLimited)).rejects.toBeInstanceOf(
      VerifierUnavailableError,
    )
    expect(rateLimited.spawn).toHaveBeenCalledTimes(6)

    const failedJob = submitting('')
    failedJob.spawn = vi.fn(() => ({
      status: 0,
      stdout: '',
      stderr: 'Verification Job ID: `job`',
    })) as unknown as typeof failedJob.spawn
    const lookup = failedJob.fetch
    failedJob.fetch = vi.fn(async (input) =>
      String(input).endsWith('/v2/verify/job')
        ? Response.json({
            isJobCompleted: true,
            contract: { address: engine, chainId: '42431', match: null },
            error: { customCode: 'internal_error', message: 'try again' },
          })
        : lookup(input),
    ) as unknown as typeof fetch
    await expect(verifyDeploymentSources(options, failedJob)).rejects.toBeInstanceOf(
      VerifierUnavailableError,
    )
    expect(failedJob.spawn).toHaveBeenCalledTimes(6)

    const timedOut = submitting('')
    timedOut.fetch = vi.fn(async () => new Response('', { status: 408 })) as unknown as typeof fetch
    await expect(verifyDeploymentSources(options, timedOut)).rejects.toBeInstanceOf(
      VerifierUnavailableError,
    )

    const compileError = submitting('Error: Compiler run failed')
    const error = await verifyDeploymentSources(options, compileError).catch(
      (caught: unknown) => caught,
    )
    expect(error).toBeInstanceOf(Error)
    expect(error).not.toBeInstanceOf(VerifierUnavailableError)
    expect(compileError.spawn).toHaveBeenCalledTimes(1)
  })

  test('submits with the solar build the deploy profile compiles with', async () => {
    const erc4626Profile = parseEarnDeploymentProfile(
      {
        version: 1,
        id: 'source-submission-test',
        chainId: 42431,
        owner: address('9'),
        engine: {
          kind: 'erc4626',
          venue: address('d'),
        },
      },
      { deployer: address('1'), factories: { earn: coreFactory, erc4626Engine: address('c') } },
    )
    const runtime = dependencies()
    let engineLookups = 0
    runtime.fetch = vi.fn(async (input) => {
      const url = String(input)
      if (url.endsWith('/v2/verify/job')) {
        return Response.json({
          isJobCompleted: true,
          contract: { address: engine, match: 'exact_match', name: 'ERC4626Engine' },
          error: null,
        })
      }
      if (url.toLowerCase().includes(engine.toLowerCase())) {
        engineLookups++
        return engineLookups === 1
          ? new Response('{}', { status: 404 })
          : Response.json({
              ...verifiedContract(engine, 'ERC4626Engine'),
              transactionHash: transaction,
            })
      }
      return dependencies().fetch(input)
    }) as unknown as typeof fetch
    runtime.compilerArguments = vi.fn(() => [
      '--compiler-version',
      '0.8.36+commit.d83529b.solar.0.2.0',
      '--compilation-profile',
      'default',
    ])
    runtime.spawn = vi.fn(() => ({
      status: 0,
      stdout: '',
      stderr: 'Verification Job ID: `job`',
    })) as unknown as typeof runtime.spawn

    await expect(
      verifyDeploymentSources(
        run({
          environment: {
            PATH: '/bin',
            DEPLOYER_PRIVATE_KEY: 'must-not-leak',
            ZONE_ADMIN_PRIVATE_KEY: 'must-not-leak',
          },
          profile: erc4626Profile,
          record: {
            actions: {
              ...actions,
              'deploy-engine': {
                completedAt: '2026-01-01T00:00:00.000Z',
                verification: 'broadcast',
                transactions: [transaction],
              },
            },
            addresses,
          },
        }),
        runtime,
      ),
    ).resolves.toMatchObject({
      contracts: { engine: { name: 'ERC4626Engine', match: 'exact_match' } },
    })
    expect(runtime.spawn).toHaveBeenCalledTimes(1)
    const [, arguments_, spawnOptions] = runtime.spawn.mock.calls[0]!
    expect(arguments_).toEqual(
      expect.arrayContaining([
        '--compiler-version',
        '0.8.36+commit.d83529b.solar.0.2.0',
        '--compilation-profile',
        'default',
      ]),
    )
    expect(runtime.compilerArguments).toHaveBeenCalledWith('/repo', expect.any(Object))
    expect(spawnOptions?.env).toEqual({
      PATH: '/bin',
      FOUNDRY_PROFILE: 'deploy',
      FOUNDRY_ETH_RPC_URL: 'https://rpc.example',
    })
    expect(arguments_).not.toContain('--rpc-url')
  })

  test('verifies a Zone router contract from the repository root with Earn imports', async () => {
    const router = address('70')
    const routerProfile = parseEarnDeploymentProfile(
      {
        version: 1,
        id: 'router-source-test',
        chainId: 42431,
        owner: address('a'),
        engine: { kind: 'veda', address: engine },
        zoneRouter: { zoneId: 7, ops: ['spend'], spenders: [address('5e')] },
      },
      { deployer: address('9'), factories: { earn: coreFactory, erc4626Engine: address('c') } },
    )
    const verifiedRouter = (sources: Record<string, string>) => ({
      address: router,
      fullyQualifiedName: 'src/zone/ZoneRouter.sol:ZoneRouter',
      match: 'match',
      name: 'ZoneRouter',
      sources: Object.fromEntries(
        Object.entries(sources).map(([path, content]) => [path, { content }]),
      ),
      transactionHash: transaction,
    })
    const verify = (sources: Record<string, string>) => {
      const runtime = dependencies()
      runtime.sourcePaths = vi.fn((_root: string, contract: string) =>
        contract.endsWith(':ZoneRouter')
          ? ['src/zone/ZoneRouter.sol', 'src/interfaces/earn/IEarnVault.sol']
          : [contract.slice(0, contract.lastIndexOf(':'))],
      )
      let routerLookups = 0
      runtime.fetch = vi.fn(async (input) => {
        const url = String(input)
        if (url.endsWith('/v2/verify/job')) {
          return Response.json({
            isJobCompleted: true,
            contract: { address: router, match: 'exact_match' },
            error: null,
          })
        }
        if (url.toLowerCase().includes(address('fac').toLowerCase())) {
          return Response.json({
            address: address('fac'),
            fullyQualifiedName: 'src/zone/ZoneRouterFactory.sol:ZoneRouterFactory',
            name: 'ZoneRouterFactory',
            match: 'exact_match',
            sources: {
              'src/zone/ZoneRouterFactory.sol': {
                content: 'canonical:src/zone/ZoneRouterFactory.sol',
              },
            },
          })
        }
        if (url.toLowerCase().includes(router.toLowerCase())) {
          return ++routerLookups === 1
            ? new Response('{}', { status: 404 })
            : Response.json(verifiedRouter(sources))
        }
        return dependencies().fetch(input)
      }) as unknown as typeof fetch
      runtime.readSource = vi.fn((path: string) => `canonical:${path.replace(/^\/checkout\//, '')}`)
      runtime.spawn = vi.fn(() => ({
        status: 0,
        stdout: '',
        stderr: 'Verification Job ID: `job`',
      })) as unknown as typeof runtime.spawn
      const result = verifyDeploymentSources(
        run({
          root: '/checkout',
          profile: routerProfile,
          record: {
            actions: {
              ...actions,
              'deploy-zone-router': {
                completedAt: '2026-01-01T00:00:00.000Z',
                verification: 'broadcast',
                transactions: [transaction],
              },
            },
            addresses: { ...addresses, zoneRouterFactory: address('fac'), zoneRouter: router },
          },
        }),
        runtime,
      )
      return { result, runtime }
    }

    const { result, runtime } = verify({
      'src/zone/ZoneRouter.sol': 'canonical:src/zone/ZoneRouter.sol',
      'src/interfaces/earn/IEarnVault.sol': 'canonical:src/interfaces/earn/IEarnVault.sol',
    })
    await expect(result).resolves.toMatchObject({
      contracts: { zoneRouter: { name: 'ZoneRouter', match: 'match' } },
    })
    const [, arguments_, spawnOptions] = vi.mocked(runtime.spawn).mock.calls[0]!
    expect(arguments_).toEqual(
      expect.arrayContaining(['--root', '/checkout', 'src/zone/ZoneRouter.sol:ZoneRouter']),
    )
    expect(spawnOptions?.cwd).toBe('/checkout')
    expect(runtime.compilerArguments).toHaveBeenCalledWith('/checkout', expect.any(Object))

    await expect(
      verify({
        'src/zone/ZoneRouter.sol': 'canonical:src/zone/ZoneRouter.sol',
        '../outside/Secret.sol': 'canonical:outside',
      }).result,
    ).rejects.toThrow('Verifier source paths do not match the complete compiler input manifest')
  })

  test('source verifies a release step output without a creation transaction', async () => {
    const provider = address('c1')
    const program = address('c2')
    const cardFactory = address('cf')
    const cardRouterFactory = address('cd')
    const spenderFactory = address('5f')
    const spenderId = `0x${'0'.repeat(63)}1` as const
    const programCreation = `0x${'2'.repeat(64)}` as const
    const providerArgs = encodeAbiParameters(
      [{ type: 'address' }, { type: 'bytes32' }],
      [spenderFactory, spenderId],
    )
    const verified = (target: Address, contract: string, transactionHash?: Hex) => {
      const sourcePath = contract.slice(0, contract.lastIndexOf(':'))
      return {
        address: target,
        fullyQualifiedName: contract,
        match: 'exact_match',
        name: contract.slice(contract.lastIndexOf(':') + 1),
        sources: { [sourcePath]: { content: `canonical:${sourcePath}` } },
        ...(transactionHash ? { transactionHash } : {}),
      }
    }
    const runtime = dependencies()
    let providerLookups = 0
    runtime.fetch = vi.fn(async (input) => {
      const url = String(input).toLowerCase()
      if (url.endsWith('/v2/verify/job'))
        return Response.json({
          isJobCompleted: true,
          contract: { address: provider, match: 'exact_match' },
          error: null,
        })
      if (url.includes(provider.toLowerCase()))
        return ++providerLookups === 1
          ? new Response('{}', { status: 404 })
          : Response.json(
              verified(provider, 'src/spend/providers/bridge/BridgeProvider.sol:BridgeProvider'),
            )
      if (url.includes(program.toLowerCase()))
        return Response.json(
          verified(program, 'src/spend/CardSpender.sol:CardSpender', programCreation),
        )
      if (url.includes(cardFactory.toLowerCase()))
        return Response.json(verified(cardFactory, 'src/spend/CardFactory.sol:CardFactory'))
      return dependencies().fetch(input)
    }) as unknown as typeof fetch
    runtime.spawn = vi.fn(() => ({
      status: 0,
      stdout: '',
      stderr: 'Verification Job ID: `job`',
    })) as unknown as typeof runtime.spawn
    const rpc = client()
    const receipt = rpc.getTransactionReceipt
    rpc.getTransactionReceipt = vi.fn(async (parameters?: { hash: Hex }) =>
      parameters?.hash === programCreation
        ? {
            status: 'success' as const,
            transactionHash: programCreation,
            contractAddress: null,
            logs: [
              creationLog(
                cardFactoryAbi,
                'ProgramDeployed',
                cardFactory,
                { program, programId: spenderId, provider },
                [],
              ),
            ],
          }
        : receipt(),
    ) as typeof receipt
    const completed = {
      completedAt: '2026-01-01T00:00:00.000Z',
      verification: 'broadcast' as const,
    }
    const source = await verifyDeploymentSources(
      run({
        client: rpc as never,
        profile: { ...profile, cards: { provider: 'bridge', spenderFactory, spenderId } },
        record: {
          actions: {
            ...actions,
            // The provider sits at its release address, which commits to its creation code.
            'deploy-card-provider': { ...completed, transactions: [] },
            'deploy-card-program': { ...completed, transactions: [programCreation] },
          },
          addresses: {
            ...addresses,
            cardRouterFactory,
            cardFactory,
            cardProvider: provider,
            cardProgram: program,
          },
        },
      }),
      runtime,
    )
    expect(source.contracts.cardProvider).toMatchObject({
      kind: 'source',
      name: 'BridgeProvider',
      match: 'exact_match',
    })
    expect(source.contracts.cardProvider).not.toHaveProperty('creationFactory')
    expect(source.contracts.cardProgram).toMatchObject({
      kind: 'source',
      name: 'CardSpender',
      creationFactory: { address: getAddress(cardFactory), name: 'CardFactory' },
    })
    expect(runtime.spawn).toHaveBeenCalledOnce()
    const [, arguments_] = vi.mocked(runtime.spawn).mock.calls[0]!
    expect(arguments_).toEqual(
      expect.arrayContaining([
        provider,
        'src/spend/providers/bridge/BridgeProvider.sol:BridgeProvider',
        '--constructor-args',
        providerArgs,
      ]),
    )
    expect(arguments_).not.toContain('--creation-transaction-hash')
  })

  test.each(['deployment', 'recorded'] as const)(
    'rejects a released factory with noncanonical source even when its event and verifier hash agree: %s',
    async (entry) => {
      const { options, runtime, factoryContract } = releasedFactoryRun()
      options.record.source = (await verifyDeploymentSources(
        options,
        runtime,
      )) as EarnDeploymentRecord['source']
      factoryContract.sources['src/zone/ZoneRouterFactory.sol']!.content =
        'contract FakeFactory { /* emits RouterDeployed without creation */ }'
      const result =
        entry === 'deployment'
          ? verifyDeploymentSources(
              {
                ...options,
                record: { actions: options.record.actions, addresses: options.record.addresses },
                resubmit: true,
              },
              runtime,
            )
          : verifyRecordedDeploymentSources({ ...options, resubmit: true }, runtime)
      await expect(result).rejects.toThrow(
        entry === 'deployment'
          ? 'does not match the canonical checkout'
          : 'does not match current provenance for ZoneRouterFactory',
      )
      expect(runtime.spawn).not.toHaveBeenCalled()
    },
  )

  test.each([false, true])(
    'pins external factory admission across checkout changes (repair=%s)',
    async (resubmit) => {
      const { options, runtime } = releasedFactoryRun()
      const source = await verifyDeploymentSources(options, runtime)
      expect(source.contracts.zoneRouter).toMatchObject({
        creationFactory: {
          address: address('fac'),
          name: 'ZoneRouterFactory',
          match: 'exact_match',
          sourceInputsHash: expect.stringMatching(/^0x[0-9a-f]{64}$/),
        },
      })
      options.record.source = source as EarnDeploymentRecord['source']
      const before = structuredClone(source)
      runtime.readSource.mockImplementation(() => {
        throw new Error('Checkout no longer contains historical sources')
      })
      runtime.sourcePaths.mockImplementation(() => {
        throw new Error('Compiler configuration changed')
      })
      runtime.readSource.mockClear()
      runtime.sourcePaths.mockClear()
      await expect(
        verifyRecordedDeploymentSources({ ...options, resubmit }, runtime),
      ).resolves.toBeUndefined()
      expect(source).toEqual(before)
      expect(runtime.readSource).not.toHaveBeenCalled()
      expect(runtime.sourcePaths).not.toHaveBeenCalled()
      expect(runtime.spawn).not.toHaveBeenCalled()
    },
  )

  test('allows stronger external factory matches but rejects downgrade and identity changes', async () => {
    const { options, runtime, factoryContract } = releasedFactoryRun()
    factoryContract.match = 'match'
    options.record.source = (await verifyDeploymentSources(
      options,
      runtime,
    )) as EarnDeploymentRecord['source']
    factoryContract.match = 'exact_match'
    await expect(verifyRecordedDeploymentSources(options, runtime)).resolves.toBeUndefined()
    // A separate fresh admission is needed to exercise an originally exact historical record.
    options.record.source = (await verifyDeploymentSources(
      {
        ...options,
        record: { actions: options.record.actions, addresses: options.record.addresses },
      },
      runtime,
    )) as EarnDeploymentRecord['source']
    factoryContract.match = 'match'
    await expect(verifyRecordedDeploymentSources(options, runtime)).rejects.toThrow(
      'does not match current provenance',
    )
    factoryContract.match = 'exact_match'
    factoryContract.name = 'FakeFactory'
    await expect(verifyRecordedDeploymentSources(options, runtime)).rejects.toThrow(
      'expected ZoneRouterFactory',
    )
    factoryContract.name = 'ZoneRouterFactory'
    const contract = options.record.source.contracts.zoneRouter
    if (contract?.kind !== 'source' || !contract.creationFactory)
      throw new Error('Missing factory proof')
    contract.creationFactory.address = address('bad')
    await expect(verifyRecordedDeploymentSources(options, runtime)).rejects.toThrow(
      'Recorded creation factory',
    )
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('requires canonical admission for records without factory evidence without rewriting them', async () => {
    const { options, runtime } = releasedFactoryRun()
    options.record.source = (await verifyDeploymentSources(
      options,
      runtime,
    )) as EarnDeploymentRecord['source']
    const contract = options.record.source.contracts.zoneRouter
    if (contract?.kind !== 'source') throw new Error('Missing router source')
    delete contract.creationFactory
    const before = structuredClone(options.record.source)
    await expect(verifyRecordedDeploymentSources(options, runtime)).resolves.toBeUndefined()
    expect(options.record.source).toEqual(before)
    runtime.readSource.mockReturnValue('new checkout')
    await expect(verifyRecordedDeploymentSources(options, runtime)).rejects.toThrow(
      'does not match the canonical checkout',
    )
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('read-only verification never submits a missing source', async () => {
    const runtime = dependencies()
    const verified = await verifyDeploymentSources(run(), runtime)
    runtime.fetch = vi.fn(async (input) =>
      String(input).toLowerCase().includes(engine.toLowerCase())
        ? new Response('{}', { status: 404 })
        : dependencies().fetch(input),
    ) as unknown as typeof fetch

    await expect(
      verifyRecordedDeploymentSources(run({ source: verified }), runtime),
    ).rejects.toThrow('is not source verified')
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('rechecks recorded source inputs without requiring the recorded Git object', async () => {
    const runtime = dependencies()
    const verified = await verifyDeploymentSources(run(), runtime)
    vi.mocked(runtime.readSource).mockImplementation(() => 'changed checkout source')
    vi.mocked(runtime.readSource).mockClear()
    const source = { ...verified, commit: `0x${'a'.repeat(40)}` }

    await expect(verifyRecordedDeploymentSources(run({ source }), runtime)).resolves.toBeUndefined()
    expect(runtime.readSource).not.toHaveBeenCalled()
  })

  test('accepts a recorded deployment verified under its path before the single-project layout', async () => {
    const legacyPath = 'src/engines/veda/VedaEngine.sol'
    const legacy = () => {
      const runtime = dependencies()
      runtime.fetch = vi.fn(async (input) => {
        const url = String(input)
        if (!url.toLowerCase().includes(engine.toLowerCase())) return dependencies().fetch(input)
        return Response.json({
          ...verifiedContract(engine, 'VedaEngine'),
          fullyQualifiedName: `${legacyPath}:VedaEngine`,
          sources: { [legacyPath]: { content: 'historical engine source' } },
        })
      }) as unknown as typeof fetch
      return runtime
    }
    await expect(verifyDeploymentSources(run(), legacy())).rejects.toThrow(
      'expected src/earn/engines/veda/VedaEngine.sol:VedaEngine',
    )

    const verified = await verifyDeploymentSources(run(), dependencies())
    const sourceInputsHash = keccak256(
      stringToBytes(
        JSON.stringify([[legacyPath, keccak256(stringToBytes('historical engine source'))]]),
      ),
    )
    const recorded = (hash: Hex) => ({
      ...verified,
      contracts: {
        ...verified.contracts,
        engine: { ...verified.contracts.engine!, sourceInputsHash: hash },
      },
    })
    await expect(
      verifyRecordedDeploymentSources(run({ source: recorded(sourceInputsHash) }), legacy()),
    ).resolves.toBeUndefined()
    await expect(
      verifyRecordedDeploymentSources(run({ source: recorded(`0x${'b'.repeat(64)}`) }), legacy()),
    ).rejects.toThrow('does not match current provenance')
  })

  test('rejects a record-selected verifier instead of contacting it', async () => {
    const runtime = dependencies()
    const verified = await verifyDeploymentSources(run(), runtime)
    vi.mocked(runtime.fetch).mockClear()

    await expect(
      verifyRecordedDeploymentSources(
        run({ source: { ...verified, verifierUrl: 'https://attacker.example' } }),
        runtime,
      ),
    ).rejects.toThrow('does not match trusted verifier')
    expect(runtime.fetch).not.toHaveBeenCalled()
  })

  test('rejects a same-name contract compiled from non-canonical source', async () => {
    const runtime = dependencies()
    runtime.fetch = vi.fn(async (input) => {
      const url = String(input)
      if (!url.toLowerCase().includes(engine.toLowerCase())) return dependencies().fetch(input)
      const lookalike = verifiedContract(engine, 'VedaEngine')
      return Response.json({
        ...lookalike,
        sources: {
          'src/earn/engines/veda/VedaEngine.sol': {
            content: 'contract VedaEngine { /* lookalike */ }',
          },
        },
      })
    }) as unknown as typeof fetch

    await expect(verifyDeploymentSources(run(), runtime)).rejects.toThrow(
      'does not match the canonical checkout',
    )
  })

  test('rejects a verifier creation transaction that conflicts with the record', async () => {
    const runtime = dependencies()
    runtime.fetch = vi.fn(async (input) => {
      const url = String(input)
      if (!url.toLowerCase().includes(earnVault.toLowerCase())) return dependencies().fetch(input)
      return Response.json({
        ...verifiedContract(earnVault, 'ERC1967Proxy'),
        transactionHash: `0x${'2'.repeat(64)}`,
      })
    }) as unknown as typeof fetch

    await expect(verifyDeploymentSources(run(), runtime)).rejects.toThrow(
      'does not match the recorded deployment transaction',
    )
  })
})

describe('source verifier admission', () => {
  test('accepts the complete canonical direct creation input without rewriting source evidence', async () => {
    const { options, runtime, rpc } = directControllerRun()
    const source = await verifyDeploymentSources(options, runtime)
    expect(source.contracts.earnContributionController).toMatchObject({
      kind: 'source',
      name: 'EarnContributionController',
      match: 'exact_match',
    })
    expect(rpc.getTransaction).toHaveBeenCalledExactlyOnceWith({
      hash: options.record.actions['deploy-contribution-controller']!.transactions[0],
    })
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test.each(['arguments', 'truncated', 'appended', 'sender', 'hash', 'call'] as const)(
    'rejects direct creation with mismatched %s even during explicit resubmission',
    async (mismatch) => {
      const { options, runtime, minedTransaction } = directControllerRun()
      if (mismatch === 'arguments')
        minedTransaction.input = `${minedTransaction.input.slice(0, -2)}ff` as Hex
      if (mismatch === 'truncated')
        minedTransaction.input = minedTransaction.input.slice(0, -2) as Hex
      if (mismatch === 'appended') minedTransaction.input = `${minedTransaction.input}00`
      if (mismatch === 'sender') minedTransaction.from = address('bad')
      if (mismatch === 'hash') minedTransaction.hash = transaction
      if (mismatch === 'call') minedTransaction.to = address('fac')
      await expect(
        verifyDeploymentSources({ ...options, resubmit: true }, runtime),
      ).rejects.toThrow()
      expect(runtime.spawn).not.toHaveBeenCalled()
    },
  )

  test.each([
    undefined,
    null,
    {},
    { bytecode: '0x' },
    { bytecode: '0x1' },
    { bytecode: '__unlinked__' },
  ])('refuses missing or malformed expected creation bytecode: %j', async (creationBytecode) => {
    const { options, runtime, contract, rpc } = directControllerRun()
    Object.assign(contract, { creationBytecode })
    await expect(verifyDeploymentSources(options, runtime)).rejects.toThrow(
      'compiled creation bytecode',
    )
    expect(rpc.getTransaction).not.toHaveBeenCalled()
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('admits canonical sources before using their compiled creation bytecode', async () => {
    const { options, runtime, contract, rpc } = directControllerRun()
    Object.values(contract.sources)[0]!.content = 'untrusted source'
    await expect(verifyDeploymentSources(options, runtime)).rejects.toThrow('canonical checkout')
    expect(rpc.getTransaction).not.toHaveBeenCalled()
  })

  test('rechecks direct initcode using historical compilation, independently of the current checkout', async () => {
    const { options, runtime, minedTransaction } = directControllerRun()
    options.record.source = (await verifyDeploymentSources(
      options,
      runtime,
    )) as EarnDeploymentRecord['source']
    const before = structuredClone(options.record.source)
    runtime.readSource.mockImplementation(() => {
      throw new Error('new checkout')
    })
    runtime.sourcePaths.mockImplementation(() => {
      throw new Error('new compiler configuration')
    })
    runtime.readSource.mockClear()
    runtime.sourcePaths.mockClear()
    await expect(verifyRecordedDeploymentSources(options, runtime)).resolves.toBeUndefined()
    expect(options.record.source).toEqual(before)
    expect(runtime.readSource).not.toHaveBeenCalled()
    expect(runtime.sourcePaths).not.toHaveBeenCalled()
    expect(runtime.compilerArguments).not.toHaveBeenCalled()
    expect(runtime.spawn).not.toHaveBeenCalled()
    minedTransaction.input = '0x6000'
    await expect(verifyRecordedDeploymentSources(options, runtime)).rejects.toThrow(
      /initcode|creation input/,
    )
    expect(options.record.source).toEqual(before)
  })

  test('preserves a historical partial match with only a Solidity IPFS metadata difference', async () => {
    const { options, runtime, contract } = await partialControllerRun()
    const before = structuredClone(options.record.source)
    runtime.readSource.mockImplementation(() => {
      throw new Error('historical checkout unavailable')
    })
    await expect(verifyRecordedDeploymentSources(options, runtime)).resolves.toBeUndefined()
    expect(options.record.source).toEqual(before)
    contract.match = 'exact_match'
    await expect(verifyRecordedDeploymentSources(options, runtime)).resolves.toBeUndefined()
    expect(options.record.source).toEqual(before)
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('rechecks retained partial steps without verifier writes or record mutation', async () => {
    const { options, runtime } = await partialControllerRun()
    const before = structuredClone(options.record)
    await expect(
      verifyRecordedStepCreation({ ...options, action: 'deploy-contribution-controller' }, runtime),
    ).resolves.toBeUndefined()
    expect(options.record).toEqual(before)
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('accepts a fresh partial verifier compilation after canonical source admission', async () => {
    const { options, runtime } = await partialControllerRun()
    await expect(
      verifyDeploymentSources(
        {
          ...options,
          record: { addresses: options.record.addresses, actions: options.record.actions },
        },
        runtime,
      ),
    ).resolves.toMatchObject({ contracts: { earnContributionController: { match: 'match' } } })
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test.each(['arguments', 'opcode', 'source'] as const)(
    'rejects fresh partial verification with changed %s',
    async (changed) => {
      const { options, runtime, minedTransaction, contract } = await partialControllerRun()
      if (changed === 'arguments')
        minedTransaction.input = `${minedTransaction.input.slice(0, -2)}ff` as Hex
      if (changed === 'opcode') minedTransaction.input = `0x00${minedTransaction.input.slice(4)}`
      if (changed === 'source') Object.values(contract.sources)[0]!.content = 'noncanonical source'
      await expect(
        verifyDeploymentSources(
          {
            ...options,
            record: { actions: options.record.actions, addresses: options.record.addresses },
          },
          runtime,
        ),
      ).rejects.toThrow()
      expect(runtime.spawn).not.toHaveBeenCalled()
    },
  )

  test('does not let partial metadata compatibility bypass source identity or receipt creation', async () => {
    const { options, runtime, contract, rpc } = await partialControllerRun()
    const before = structuredClone(options.record.source)
    Object.values(contract.sources)[0]!.content = 'different historical source'
    await expect(verifyRecordedDeploymentSources(options, runtime)).rejects.toThrow(
      'current provenance',
    )
    Object.values(contract.sources)[0]!.content =
      'canonical:src/earn/rewards/EarnContributionController.sol'
    rpc.getTransactionReceipt.mockResolvedValue({
      status: 'success',
      transactionHash: contract.transactionHash,
      contractAddress: null,
      logs: [],
    })
    await expect(
      verifyRecordedStepCreation({ ...options, action: 'deploy-contribution-controller' }, runtime),
    ).rejects.toThrow('does not prove creation')
    expect(options.record.source).toEqual(before)
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('completes pending verification using retained partial identity and canonical admission for new outputs', async () => {
    const { options, runtime, contract } = await partialControllerRun()
    const retained = options.record.source.contracts.earnContributionController!
    options.record.source = {
      ...options.record.source,
      contractVerification: 'pending',
      contracts: { earnContributionController: retained },
    }
    const before = structuredClone(options.record.source)
    const read = runtime.readSource.getMockImplementation()!
    runtime.readSource.mockImplementation((path) => {
      if (path.endsWith('EarnContributionController.sol'))
        throw new Error('historical checkout unavailable')
      return read(path)
    })
    contract.match = 'exact_match'
    const source = await verifyDeploymentSources(options, runtime)
    expect(source.contractVerification).toBe('verified')
    expect(source.contracts.earnContributionController).toEqual(retained)
    expect(source.contracts.engine).toMatchObject({ kind: 'source', name: 'VedaEngine' })
    expect(runtime.readSource).toHaveBeenCalledWith('/repo/src/earn/engines/veda/VedaEngine.sol')
    expect(options.record.source).toEqual(before)
    await expect(
      verifyRecordedStepCreation({ ...options, action: 'deploy-contribution-controller' }, runtime),
    ).resolves.toBeUndefined()
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test.each(['source', 'downgrade', 'verifier', 'new-source'] as const)(
    'fails closed on invalid pending evidence: %s',
    async (invalid) => {
      const { options, runtime, contract, rpc } = directControllerRun()
      const source = await verifyDeploymentSources(options, runtime)
      options.record.source = {
        ...source,
        contractVerification: 'pending',
        contracts: { earnContributionController: source.contracts.earnContributionController },
      } as EarnDeploymentRecord['source']
      const before = structuredClone(options.record.source)
      if (invalid === 'source') Object.values(contract.sources)[0]!.content = 'changed source'
      if (invalid === 'downgrade') contract.match = 'match'
      if (invalid === 'verifier') options.record.source.verifierUrl = 'https://attacker.example'
      if (invalid === 'new-source') runtime.readSource.mockReturnValue('noncanonical new source')
      rpc.getTransaction.mockClear()
      await expect(verifyDeploymentSources(options, runtime)).rejects.toThrow()
      if (invalid !== 'verifier') expect(options.record.source).toEqual(before)
      expect(runtime.spawn).not.toHaveBeenCalled()
      expect(rpc.getTransaction).not.toHaveBeenCalled()
      if (invalid === 'verifier')
        await expect(
          verifyRecordedStepCreation(
            { ...options, action: 'deploy-contribution-controller' },
            runtime,
          ),
        ).rejects.toThrow('trusted verifier')
    },
  )

  test('preserves nested factory evidence through a pending-source completion and upgrade', async () => {
    const { options, runtime, factoryContract } = releasedFactoryRun()
    factoryContract.match = 'match'
    const source = await verifyDeploymentSources(options, runtime)
    options.record.source = {
      ...source,
      contractVerification: 'pending',
    } as EarnDeploymentRecord['source']
    const before = structuredClone(options.record.source)
    factoryContract.match = 'exact_match'
    runtime.readSource.mockImplementation(() => {
      throw new Error('new checkout')
    })
    const observed = await verifyDeploymentSources(options, runtime)
    expect(observed.contracts).toEqual(before.contracts)
    expect(options.record.source).toEqual(before)
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('preserves direct historical source identity and exact-match downgrade checks', async () => {
    const { options, runtime, contract, rpc } = directControllerRun()
    options.record.source = (await verifyDeploymentSources(
      options,
      runtime,
    )) as EarnDeploymentRecord['source']
    rpc.getTransaction.mockClear()
    contract.match = 'match'
    await expect(verifyRecordedDeploymentSources(options, runtime)).rejects.toThrow(
      'does not match current provenance',
    )
    expect(rpc.getTransaction).not.toHaveBeenCalled()
    contract.match = 'exact_match'
    Object.values(contract.sources)[0]!.content = 'different historical source'
    await expect(verifyRecordedDeploymentSources(options, runtime)).rejects.toThrow(
      'does not match current provenance',
    )
    expect(rpc.getTransaction).not.toHaveBeenCalled()
  })

  test('redacts direct transaction lookup failures and discards nested RPC diagnostics', async () => {
    const { options, runtime, rpc } = directControllerRun()
    options.rpcUrl = 'https://user:fixture-secret@rpc.example/'
    rpc.getTransaction.mockRejectedValue(
      new Error(`RPC failed: ${options.rpcUrl}`, {
        cause: new Error('fixture-secret'),
      }),
    )
    const error = await verifyDeploymentSources(options, runtime).catch((caught: unknown) => caught)
    expect(error).toBeInstanceOf(Error)
    expect(String(error)).toContain('RPC failed')
    expect(JSON.stringify(error)).not.toContain('fixture-secret')
    expect(String(error)).not.toContain('fixture-secret')
    expect(error).not.toHaveProperty('cause')
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('checks initcode after a new source submission rather than trusting job success', async () => {
    const { options, runtime, minedTransaction, contract } = directControllerRun()
    const fetch = runtime.fetch
    let first = true
    runtime.fetch = vi.fn(async (input) => {
      const url = String(input)
      if (url.endsWith('/v2/verify/job'))
        return Response.json({
          isJobCompleted: true,
          contract: { match: 'exact_match' },
          error: null,
        })
      if (url.toLowerCase().includes(contract.address.toLowerCase()) && first) {
        first = false
        return new Response('{}', { status: 404 })
      }
      return fetch(input)
    }) as unknown as typeof fetch
    runtime.spawn = vi.fn(() => ({
      status: 0,
      stdout: 'Verification Job ID: `job`',
      stderr: '',
    })) as never
    minedTransaction.input = '0x6000'
    await expect(verifyDeploymentSources(options, runtime)).rejects.toThrow(
      /initcode|creation input/,
    )
    expect(runtime.spawn).toHaveBeenCalledOnce()
  })

  test('does not treat a generic source verification hash as a direct creation', async () => {
    const runtime = dependencies()
    await expect(
      verifyContractSource(
        {
          address: earnVault,
          chainId: 42431,
          constructorArgs: '0x',
          contract: contracts.ERC1967Proxy,
          creationTransactionHash: transaction,
          environment: {},
          root: '/repo',
          rpcUrl: 'https://rpc.example',
        },
        runtime,
      ),
    ).resolves.toMatchObject({ name: 'ERC1967Proxy' })
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('rejects direct custom initcode even when canonical runtime sources and creation receipt match', async () => {
    const { options, runtime, minedTransaction, constructorArgs } = directControllerRun()
    // Both initcodes return STOP, but this one omits the storage initializer in the expected bytecode.
    minedTransaction.input = `0x6001600c60003960016000f300${constructorArgs.slice(2)}`
    await expect(verifyDeploymentSources(options, runtime)).rejects.toThrow(
      /initcode|creation input/,
    )
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test.each([undefined, [], [transaction, transaction], ['0x1234']])(
    'refuses missing, ambiguous or malformed action hashes before verifier writes: %s',
    async (transactions) => {
      const runtime = dependencies()
      const record = {
        addresses,
        actions:
          transactions === undefined
            ? {}
            : { 'deploy-core': { ...actions['deploy-core'], transactions } },
      }
      await expect(
        verifyDeploymentSources(run({ record, resubmit: true }), runtime),
      ).rejects.toThrow('Missing or ambiguous creation transaction')
      expect(runtime.spawn).not.toHaveBeenCalled()
    },
  )

  test('requires independent creation proof even if the verifier echoes the recorded hash', async () => {
    const rpc = client()
    rpc.getTransactionReceipt.mockResolvedValue({
      status: 'success',
      transactionHash: transaction,
      contractAddress: null,
      logs: [],
    })
    const runtime = dependencies()
    await expect(verifyDeploymentSources(run({ client: rpc as never }), runtime)).rejects.toThrow(
      'does not prove creation',
    )
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('rechecks creation receipts and refuses hash removal on historical records', async () => {
    const source = await verifyDeploymentSources(run(), dependencies())
    const runtime = dependencies()
    await expect(
      verifyRecordedDeploymentSources(
        run({
          record: {
            addresses,
            source,
            actions: { ...actions, 'deploy-core': { ...actions['deploy-core'], transactions: [] } },
          },
        }),
        runtime,
      ),
    ).rejects.toThrow('Missing or ambiguous creation transaction')
    const rpc = client()
    rpc.getTransactionReceipt.mockResolvedValue({
      status: 'reverted' as never,
      transactionHash: transaction,
      contractAddress: null,
      logs: [],
    })
    await expect(
      verifyRecordedDeploymentSources(run({ source, client: rpc as never }), runtime),
    ).rejects.toThrow('not the successful recorded transaction')
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test.each(['no_match', 'partial', true, {}, 1])(
    'rejects unexpected truthy match %s',
    async (match) => {
      const runtime = dependencies()
      runtime.fetch = async () =>
        Response.json({ ...verifiedContract(engine, 'VedaEngine'), match })
      await expect(verifyDeploymentSources(run(), runtime)).rejects.toThrow('has no source match')
    },
  )

  test('rejects omitted dependencies and injected checkout paths before reading any source', async () => {
    for (const injected of ['../.env', '../README.md', 'src/Secret.sol']) {
      const runtime = dependencies()
      runtime.fetch = async () =>
        Response.json({
          ...verifiedContract(engine, 'VedaEngine'),
          sources: {
            ...verifiedContract(engine, 'VedaEngine').sources,
            [injected]: { content: 'guess' },
          },
        })
      await expect(verifyDeploymentSources(run(), runtime)).rejects.toThrow(
        'complete compiler input manifest',
      )
      expect(runtime.readSource).not.toHaveBeenCalled()
    }
    const runtime = dependencies()
    runtime.sourcePaths.mockReturnValue([
      'src/earn/engines/veda/VedaEngine.sol',
      'src/interfaces/Engine.sol',
    ])
    await expect(verifyDeploymentSources(run(), runtime)).rejects.toThrow(
      'complete compiler input manifest',
    )
    expect(runtime.readSource).not.toHaveBeenCalled()
  })

  test('accepts stronger matches on recheck but refuses downgrades and changed sources', async () => {
    const runtime = dependencies()
    const exact = runtime.fetch
    runtime.fetch = async (input) => {
      const response = await exact(input)
      return Response.json({ ...(await response.json()), match: 'match' })
    }
    const source = await verifyDeploymentSources(run(), runtime)
    runtime.fetch = exact
    await expect(verifyRecordedDeploymentSources(run({ source }), runtime)).resolves.toBeUndefined()
    const stronger = await verifyDeploymentSources(run(), runtime)
    runtime.fetch = async (input) => {
      const response = await exact(input)
      return Response.json({ ...(await response.json()), match: 'match' })
    }
    await expect(
      verifyRecordedDeploymentSources(run({ source: stronger }), runtime),
    ).rejects.toThrow('does not match current provenance')
  })

  test('does not waive the recorded creation hash for a hashless verifier entry', async () => {
    const runtime = dependencies()
    const fetch = runtime.fetch
    runtime.fetch = async (input) => {
      const response = await fetch(input)
      const value = await response.json()
      delete value.transactionHash
      return Response.json(value)
    }
    await expect(verifyDeploymentSources(run(), runtime)).rejects.toThrow(
      'does not match the recorded deployment transaction',
    )
  })

  test('explicit resubmission replaces an invalid existing entry only with canonical evidence', async () => {
    const runtime = dependencies()
    let reads = 0
    runtime.fetch = async (input) =>
      String(input).endsWith('/v2/verify/job')
        ? Response.json({ isJobCompleted: true, contract: { match: 'exact_match' }, error: null })
        : Response.json({
            ...verifiedContract(engine, 'VedaEngine'),
            name: ++reads === 1 ? 'Wrong' : 'VedaEngine',
          })
    runtime.spawn = vi.fn(() => ({
      status: 0,
      stdout: 'Verification Job ID: `job`',
      stderr: '',
    })) as never
    await expect(
      verifyContractSource(
        {
          address: engine,
          chainId: 4217,
          constructorArgs: '0x',
          contract: contracts.VedaEngine,
          environment: {},
          root: '/repo',
          rpcUrl: 'https://rpc.example',
          resubmit: true,
        },
        runtime,
      ),
    ).resolves.toMatchObject({ name: 'VedaEngine', match: 'exact_match' })
    expect(runtime.spawn).toHaveBeenCalledOnce()
  })
})

describe('verifier recovery', () => {
  function repairRuntime(
    transactionHash: string | null | undefined,
    repaired: Record<string, unknown> = {},
    match: 'match' | 'exact_match' = 'match',
  ) {
    const runtime = dependencies()
    const original = runtime.fetch
    let submitted = false
    runtime.fetch = vi.fn(async (input) => {
      const url = String(input)
      if (url.endsWith('/v2/verify/repair'))
        return Response.json({
          isJobCompleted: true,
          contract: { match: 'exact_match' },
          error: null,
        })
      if (!url.toLowerCase().includes(earnVault.toLowerCase())) return original(input)
      return Response.json({
        ...verifiedContract(earnVault, 'ERC1967Proxy'),
        ...(submitted ? repaired : { match, transactionHash }),
      })
    }) as typeof fetch
    runtime.spawn = vi.fn(() => {
      submitted = true
      return { status: 0, stdout: 'Verification Job ID: `repair`', stderr: '' }
    }) as never
    return runtime
  }

  test.each([undefined, null])(
    'repairs creation evidence %s only on opt-in and sends the recorded hash',
    async (transactionHash) => {
      const runtime = repairRuntime(transactionHash)
      await expect(verifyDeploymentSources(run(), runtime)).rejects.toThrow(
        '--resubmit-verification',
      )
      expect(runtime.spawn).not.toHaveBeenCalled()
      await expect(
        verifyDeploymentSources(run({ resubmit: true }), runtime),
      ).resolves.toMatchObject({ contractVerification: 'verified' })
      expect(runtime.spawn).toHaveBeenCalledOnce()
      expect(runtime.spawn).toHaveBeenCalledWith(
        'forge',
        expect.arrayContaining(['--creation-transaction-hash', transaction]),
        expect.anything(),
      )
    },
  )

  test.each([
    { transactionHash: null },
    { transactionHash: `0x${'2'.repeat(64)}` },
    { name: 'Wrong' },
    { fullyQualifiedName: 'src/Lookalike.sol:ERC1967Proxy' },
    { address: address('f') },
    { sources: { [contracts.ERC1967Proxy.split(':')[0]!]: { content: 'wrong source' } } },
  ])('never accepts invalid evidence after a successful job: %j', async (repaired) => {
    const runtime = repairRuntime(null, repaired)
    await expect(verifyDeploymentSources(run({ resubmit: true }), runtime)).rejects.toThrow()
    expect(runtime.spawn).toHaveBeenCalledOnce()
  })

  test('leaves valid exact matches untouched during an explicit repair', async () => {
    const runtime = dependencies()
    await expect(verifyDeploymentSources(run({ resubmit: true }), runtime)).resolves.toMatchObject({
      contractVerification: 'verified',
    })
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('rechecks a record read-only by default and repairs it only on explicit opt-in', async () => {
    const source = await verifyDeploymentSources(run(), dependencies())
    const runtime = repairRuntime(null)
    const record = run({ source }).record
    const before = structuredClone(record)
    await expect(verifyRecordedDeploymentSources(run({ record }), runtime)).rejects.toThrow(
      'does not match the recorded deployment transaction',
    )
    expect(runtime.spawn).not.toHaveBeenCalled()
    await expect(
      verifyRecordedDeploymentSources(run({ record, resubmit: true }), runtime),
    ).resolves.toBeUndefined()
    expect(runtime.spawn).toHaveBeenCalledOnce()
    expect(record).toEqual(before)
  })

  test('refuses incompatible repair sources before submitting anything', async () => {
    const source = await verifyDeploymentSources(run(), dependencies())
    const path = contracts.ERC1967Proxy.split(':')[0]!
    const runtime = repairRuntime(null, {
      sources: { [path]: { content: 'new canonical source' } },
    })
    const original = runtime.readSource
    runtime.readSource = vi.fn((file) =>
      file === `/repo/${path}` ? 'new canonical source' : original(file),
    )
    await expect(
      verifyRecordedDeploymentSources(run({ source, resubmit: true }), runtime),
    ).rejects.toThrow('Use the recorded source revision')
    // A source retained from an earlier record names its own commit, not the record's.
    const commit = `0x${'a'.repeat(40)}` as const
    const { earnVault: proxy } = source.contracts
    if (proxy?.kind !== 'erc1967-proxy') throw new Error('Missing proxy source')
    const retained = {
      ...source,
      contracts: { ...source.contracts, earnVault: { ...proxy, commit } },
    }
    await expect(
      verifyRecordedDeploymentSources(run({ source: retained, resubmit: true }), runtime),
    ).rejects.toThrow(`Use the recorded source revision ${commit}`)
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test.each(['match', 'exact_match'] as const)(
    'leaves historical %s entries untouched from a newer checkout during repair',
    async (match) => {
      const runtime = dependencies()
      const original = runtime.fetch
      runtime.fetch = async (input) => {
        const response = await original(input)
        return Response.json({ ...(await response.json()), match })
      }
      const source = await verifyDeploymentSources(run(), runtime)
      runtime.readSource.mockImplementation(() => 'new checkout sources')
      runtime.readSource.mockClear()
      runtime.sourcePaths.mockClear()
      await expect(
        verifyRecordedDeploymentSources(run({ source, resubmit: true }), runtime),
      ).resolves.toBeUndefined()
      expect(runtime.spawn).not.toHaveBeenCalled()
      expect(runtime.readSource).not.toHaveBeenCalled()
      expect(runtime.sourcePaths).not.toHaveBeenCalled()
    },
  )

  test('repairs owned evidence without comparing an existing engine to the checkout', async () => {
    const source = await verifyDeploymentSources(run(), dependencies())
    const runtime = repairRuntime(null)
    const readSource = runtime.readSource
    runtime.readSource = vi.fn((file) =>
      file.endsWith('/VedaEngine.sol') ? 'new unrelated engine source' : readSource(file),
    )
    await expect(
      verifyRecordedDeploymentSources(run({ source, resubmit: true }), runtime),
    ).resolves.toBeUndefined()
    expect(runtime.spawn).toHaveBeenCalledOnce()
  })

  test.each(['content', 'manifest', 'missing'] as const)(
    'preflights the complete recorded source set before repair: %s',
    async (change) => {
      const source = await verifyDeploymentSources(run(), dependencies())
      const runtime = repairRuntime(null)
      const sourcePaths = runtime.sourcePaths
      const readSource = runtime.readSource
      runtime.sourcePaths = vi.fn((root, contract) => [
        ...sourcePaths(root, contract),
        ...(change === 'manifest' ? ['src/Added.sol'] : []),
      ])
      runtime.readSource = vi.fn((file) => {
        if (change === 'missing') throw new Error('ENOENT')
        return change === 'content' ? 'changed source' : readSource(file)
      })
      await expect(
        verifyRecordedDeploymentSources(run({ source, resubmit: true }), runtime),
      ).rejects.toThrow('Use the recorded source revision')
      expect(runtime.spawn).not.toHaveBeenCalled()
    },
  )

  test('preflights every needed repair before submitting the first', async () => {
    const deployedEngine = parseEarnDeploymentProfile(
      {
        version: 1,
        id: 'recorded-engine-repair',
        chainId: 42431,
        owner: address('9'),
        engine: { kind: 'erc4626', venue: address('d') },
      },
      { deployer: address('1'), factories: { earn: coreFactory, erc4626Engine: address('c') } },
    )
    const runtime = dependencies('ERC4626Engine')
    const original = runtime.fetch
    let invalid = false
    runtime.fetch = vi.fn(async (input) => {
      const response = await original(input)
      return Response.json({
        ...(await response.json()),
        transactionHash: invalid ? null : transaction,
      })
    }) as typeof fetch
    const options = run({
      profile: deployedEngine,
      record: { addresses, actions: { ...actions, 'deploy-engine': actions['deploy-core'] } },
    })
    const source = await verifyDeploymentSources(options, runtime)
    invalid = true
    const readSource = runtime.readSource
    runtime.readSource = vi.fn((file) =>
      file.endsWith('/ERC1967Proxy.sol') ? 'changed proxy source' : readSource(file),
    )
    await expect(
      verifyRecordedDeploymentSources(
        {
          ...options,
          resubmit: true,
          record: { ...options.record, source } as EarnDeploymentRecord,
        },
        runtime,
      ),
    ).rejects.toThrow('Use the recorded source revision')
    expect(runtime.spawn).not.toHaveBeenCalled()
  })

  test('checks repaired results against historical evidence, not newer source returned by the verifier', async () => {
    const source = await verifyDeploymentSources(run(), dependencies())
    const path = contracts.ERC1967Proxy.split(':')[0]!
    const runtime = repairRuntime(null, { sources: { [path]: { content: 'unrecorded source' } } })
    await expect(
      verifyRecordedDeploymentSources(run({ source, resubmit: true }), runtime),
    ).rejects.toThrow('does not match current provenance')
    expect(runtime.spawn).toHaveBeenCalledOnce()
  })

  test('refuses changed sources after a transient failure before retrying submission', async () => {
    const source = await verifyDeploymentSources(run(), dependencies())
    const runtime = repairRuntime(null)
    runtime.spawn = vi.fn(() => ({
      status: 1,
      stdout: '',
      stderr: 'HTTP status code 503 Service Unavailable',
    })) as never
    runtime.pause = vi.fn(async () => {
      runtime.readSource.mockImplementation(() => 'changed during retry backoff')
    })
    await expect(
      verifyRecordedDeploymentSources(run({ source, resubmit: true }), runtime),
    ).rejects.toThrow('Use the recorded source revision')
    expect(runtime.spawn).toHaveBeenCalledOnce()
    expect(runtime.pause).toHaveBeenCalledOnce()
  })

  test('reports a terminal exact-match refusal without retrying or accepting the old entry', async () => {
    const runtime = repairRuntime(null, {}, 'exact_match')
    runtime.spawn = vi.fn(() => ({
      status: 1,
      stdout: '',
      stderr: 'HTTP 409 already_verified: Contract is already verified',
    })) as never
    const error = await verifyDeploymentSources(run({ resubmit: true }), runtime).catch(
      (caught: unknown) => caught,
    )
    expect(error).not.toBeInstanceOf(VerifierUnavailableError)
    expect(error).toMatchObject({
      message: expect.stringContaining('Verifier-side repair is required'),
    })
    expect(runtime.spawn).toHaveBeenCalledOnce()
    expect(runtime.pause).not.toHaveBeenCalled()
  })
})
