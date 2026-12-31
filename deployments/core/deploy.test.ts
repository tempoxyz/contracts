import {
  readdirSync,
  mkdtempSync,
  chmodSync,
  writeFileSync,
  rmSync,
  mkdirSync,
  readFileSync,
  existsSync,
} from 'node:fs'
import * as ChildProcess from 'node:child_process'
import { basename, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { tmpdir } from 'node:os'
import { describe, expect, test, vi } from 'vitest'
import {
  encodeAbiParameters,
  encodeEventTopics,
  getAddress,
  getAbiItem,
  keccak256,
  toFunctionSelector,
  zeroAddress,
  zeroHash,
  type Address,
  type Hex,
  type TransactionReceipt,
} from 'viem'

import * as Bundle from './bundle.js'
import {
  loadEarnProfileBundle,
  loadProfileDeploymentRecord,
  pendingDeploymentPath,
  profileDeploymentPath,
  publishProfileDeploymentRecord,
} from './bundle.js'
import { earnFactoryAbi, erc4626EngineFactoryAbi, zoneRouterFactoryAbi } from '../abis/index.js'
import { zoneFactoryAddress, zoneMessengerAddress } from '../chain/zone.js'
import * as Runtime from '../chain/runtime.js'
import * as Inspection from './inspection.js'
import * as Provenance from './provenance.js'
import * as Reconcile from './reconcile.js'
import * as Releases from './releases.js'
import * as Verify from './verify.js'
import { foundryOutputPath, loadPendingDeployment, savePendingDeployment } from './pending.js'
import { resolveEarnFactoryRelease, sharedFactoryRuntimeCodeHashes } from './releases.js'
import { Addresses } from 'viem/tempo'
import { deploymentActions } from './plan.js'
import * as Plan from './plan.js'
import { deploymentStep } from '../modules/index.js'
import { runtimeCodeAddressKeysFor, type EarnDeploymentRecord } from './record.js'
import {
  assertNoPublicFixtureAuthority,
  deployEarnProfile,
  publicFixtureAddresses,
  formatCommitReadyOutput,
  verifyEarnProfile,
} from './deploy.js'
import {
  componentDeploymentIntentHashes,
  deploymentIntentHash,
  parseEarnDeploymentProfile,
  profileFactoryDeploymentId,
  type EarnDeploymentProfile,
} from './profile.js'

vi.mock(import('node:child_process'), async (original) => ({ ...(await original()) }))

const root = resolve(fileURLToPath(new URL('../..', import.meta.url)))
const fixtures = publicFixtureAddresses()
const profiles = readdirSync(resolve(root, 'profiles'), { withFileTypes: true })
  .filter((entry) => entry.isDirectory())
  .map(
    (entry) => loadEarnProfileBundle(resolve(root, 'profiles', entry.name, 'profile.json')).profile,
  )

describe('public fixture authority', () => {
  test('reads the .env.example identities', () => {
    expect(fixtures.size).toBeGreaterThan(0)
  })

  test.each(profiles.map((profile) => [profile.id, profile] as const))(
    '%s holds no privileged role with a public fixture identity',
    (_, profile) => {
      expect(() => assertNoPublicFixtureAuthority(profile, fixtures)).not.toThrow()
    },
  )

  test('refuses a privileged role held by a public fixture identity', () => {
    const [fixture] = fixtures
    const profile = profiles[0]!
    expect(() =>
      assertNoPublicFixtureAuthority(
        { ...profile, core: { ...profile.core, emergencyGuardian: fixture! } },
        fixtures,
      ),
    ).toThrow(/emergency guardian is the public fixture identity/)
  })

  test('refuses a live external policy administrator held by a public fixture identity', () => {
    const [fixture] = fixtures
    expect(() =>
      assertNoPublicFixtureAuthority(profiles[0]!, fixtures, [
        ['live policy administrator', fixture!],
      ]),
    ).toThrow('live policy administrator is the public fixture identity')
  })

  test("refuses a slice's privileged role held by a public fixture identity", () => {
    const [fixture] = fixtures
    const profile = profiles[0]!
    const boostRewards = { treasury: fixture! } as NonNullable<
      EarnDeploymentProfile['boostRewards']
    >
    expect(() => assertNoPublicFixtureAuthority({ ...profile, boostRewards }, fixtures)).toThrow(
      /reward treasury is the public fixture identity/,
    )
  })
})

describe('formatCommitReadyOutput', () => {
  test('does not pass authority keys or arbitrary loader hooks to the formatter subprocess', () => {
    const directory = mkdtempSync(join(tmpdir(), 'earn-formatter-'))
    try {
      const executable = join(directory, 'pnpm')
      writeFileSync(
        executable,
        `#!/bin/sh
[ -z "\${DEPLOYER_PRIVATE_KEY+x}" ] || exit 11
[ -z "\${ZONE_ADMIN_PRIVATE_KEY+x}" ] || exit 12
[ -z "\${NODE_OPTIONS+x}" ] || exit 13
exit 0
`,
      )
      chmodSync(executable, 0o700)
      vi.stubEnv('PATH', directory)
      vi.stubEnv('DEPLOYER_PRIVATE_KEY', 'fixture-deployer')
      vi.stubEnv('ZONE_ADMIN_PRIVATE_KEY', 'fixture-authority')
      vi.stubEnv('NODE_OPTIONS', '--trace-warnings')
      expect(() =>
        formatCommitReadyOutput(directory, join(directory, 'deployment.json')),
      ).not.toThrow()
    } finally {
      vi.unstubAllEnvs()
      rmSync(directory, { recursive: true, force: true })
    }
  })
})

describe('deployEarnProfile adopted engine admission', () => {
  test.each([
    { pinned: false, split: false },
    { pinned: true, split: false },
    { pinned: false, split: true },
    { pinned: true, split: true },
  ])(
    'checks adopted runtime before broadcast (pinned: $pinned, split immutable: $split)',
    async ({ pinned, split }) => {
      const directory = mkdtempSync(join(tmpdir(), 'earn-adopted-runtime-'))
      const engine = getAddress(`0x${'ab'.repeat(20)}`)
      const implementation = getAddress(`0x${'cd'.repeat(20)}`)
      const authored = {
        version: 1,
        id: 'adopted-runtime',
        chainId: 4217,
        owner: getAddress(`0x${'ef'.repeat(20)}`),
        engine: { kind: 'erc4626', address: engine },
      }
      const profile = parseEarnDeploymentProfile(authored, {
        deployer: implementation,
        factories: resolveEarnFactoryRelease(4217),
      })
      const profilePath = join(directory, authored.id, 'profile.json')
      mkdirSync(join(directory, authored.id))
      writeFileSync(profilePath, JSON.stringify(authored))
      savePendingDeployment(profilePath, profile, {
        ...loadPendingDeployment(profilePath, profile),
        ...(pinned
          ? {
              factoryRuntimeCodeHashes: sharedFactoryRuntimeCodeHashes(() => ({
                bytecode: '0x60',
                references: [],
                referenceGroups: [],
              })),
            }
          : {}),
      })
      const pending = readFileSync(pendingDeploymentPath(profilePath), 'utf8')
      const chain = {
        getChainId: vi.fn(async () => 4217),
        getCode: vi.fn(async ({ address }: { address: string }) =>
          address === engine ? (split ? '0x61fffe' : '0x60ff00') : '0x60',
        ),
        readContract: vi.fn(async ({ functionName }: { functionName: string }) => {
          if (functionName === 'tip20Factory') return Addresses.tip20Factory
          if (functionName.endsWith('Implementation')) return implementation
          throw new Error(`Unexpected behavioral read ${functionName}`)
        }),
      }
      try {
        vi.spyOn(Runtime, 'rpcClient').mockReturnValue(chain as never)
        const compiler = vi
          .spyOn(ChildProcess, 'execFileSync')
          .mockImplementation((command, arguments_) => {
            if (command !== 'forge' || arguments_?.[0] !== 'inspect')
              throw new Error('Unexpected compiler command')
            const [source, name] = arguments_[1]!.split(':')
            const output = join(directory, 'out', 'deploy', basename(source!))
            mkdirSync(output, { recursive: true })
            writeFileSync(
              join(output, `${name}.json`),
              JSON.stringify({
                deployedBytecode: {
                  immutableReferences:
                    name === 'ERC4626Engine'
                      ? {
                          slot: split
                            ? [
                                { start: 1, length: 1 },
                                { start: 2, length: 1 },
                              ]
                            : [{ start: 1, length: 1 }],
                        }
                      : {},
                },
              }),
            )
            return name === 'ERC4626Engine' ? '0x610000' : '0x60'
          })
        const broadcast = vi.spyOn(ChildProcess, 'spawnSync')
        await expect(
          deployEarnProfile({
            root: directory,
            profilePath,
            environment: {},
            rpcUrl: 'https://chain.test',
          }),
        ).rejects.toThrow(
          split
            ? 'inconsistent immutable values'
            : 'Existing engine runtime does not match this checkout',
        )
        expect(compiler.mock.calls.map(([, parameters]) => parameters?.[1])).toContain(
          'src/earn/engines/erc4626/ERC4626Engine.sol:ERC4626Engine',
        )
        expect(compiler).toHaveBeenCalledTimes(pinned ? 1 : 4)
        expect(broadcast).not.toHaveBeenCalled()
        expect(readFileSync(pendingDeploymentPath(profilePath), 'utf8')).toBe(pending)
        expect(existsSync(profileDeploymentPath(profilePath))).toBe(false)
      } finally {
        vi.restoreAllMocks()
        rmSync(directory, { recursive: true, force: true })
      }
    },
  )
})

test('compiles an adopted Upshift engine together with the receiver its constructor creates', async () => {
  const directory = mkdtempSync(join(tmpdir(), 'earn-adopted-receiver-'))
  const authored = {
    version: 1,
    id: 'adopted-receiver',
    chainId: 4217,
    owner: getAddress(`0x${'ef'.repeat(20)}`),
    engine: { kind: 'upshift', address: getAddress(`0x${'ab'.repeat(20)}`) },
  }
  const profile = parseEarnDeploymentProfile(authored, {
    deployer: authored.owner,
    factories: resolveEarnFactoryRelease(4217),
  })
  const profilePath = join(directory, authored.id, 'profile.json')
  mkdirSync(join(directory, authored.id))
  writeFileSync(profilePath, JSON.stringify(authored))
  savePendingDeployment(profilePath, profile, loadPendingDeployment(profilePath, profile))
  try {
    vi.spyOn(ChildProcess, 'execFileSync').mockImplementation((_, arguments_) => {
      const [source, name] = arguments_![1]!.split(':')
      const output = join(directory, 'out', 'deploy', basename(source!))
      mkdirSync(output, { recursive: true })
      writeFileSync(join(output, `${name}.json`), '{}')
      return name === 'UpshiftEngine' ? '0x61' : name === 'UpshiftRedeemReceiver' ? '0x62' : '0x60'
    })
    vi.spyOn(Runtime, 'rpcClient').mockReturnValue({} as never)
    const preflight = vi
      .spyOn(Reconcile, 'preflightEarnDeployment')
      .mockRejectedValue(new Error('stop after preflight'))
    await expect(
      deployEarnProfile({
        root: directory,
        profilePath,
        environment: {},
        rpcUrl: 'https://chain.test',
      }),
    ).rejects.toThrow('stop after preflight')
    expect(preflight.mock.calls[0]![6]).toMatchObject({
      bytecode: '0x61',
      created: { bytecode: '0x62' },
    })
  } finally {
    vi.restoreAllMocks()
    rmSync(directory, { recursive: true, force: true })
  }
})

describe('verifyEarnProfile engine readiness', () => {
  const at = (n: number) => getAddress(`0x${n.toString(16).padStart(40, '0')}`)
  const [asset, earnVault, creation, current, venue, receipt] = [1, 2, 3, 4, 5, 6].map(at) as [
    Address,
    Address,
    Address,
    Address,
    Address,
    Address,
  ]
  /** Reads of an Upshift engine; every other engine's marker is missing. */
  const upshift = (fresh: boolean) => ({
    asset,
    earnVault,
    vault: venue,
    shareToken: receipt,
    maxNavAge: 3_600n,
    receiverImplementation: at(7),
    isFeeValuationFresh: fresh,
  })

  test.each([
    ['an authored engine', { kind: 'upshift', address: creation }],
    ['an authored venue', { kind: 'erc4626', venue: at(8) }],
  ] as const)('reports the engine %s migrated to', async (_, engine) => {
    const reads: Record<string, Record<string, unknown>> = {
      [earnVault]: { engine: current, engineMigrationMode: 1, asset },
      [creation]: upshift(true),
      [current]: upshift(false),
      [venue]: { asset, lpTokenAddress: receipt },
    }
    const chain = {
      getBlock: async () => ({ hash: zeroHash }),
      getCode: async () => '0x60',
      readContract: async ({
        address,
        functionName,
        args,
      }: {
        address: string
        functionName: string
        args?: readonly unknown[]
      }) => {
        if (functionName === 'supportsInterface')
          return args![0] !== toFunctionSelector('depositInKind(uint256,address)')
        const value = reads[address]?.[functionName]
        if (value === undefined) throw new Error(`Unexpected read ${address}.${functionName}`)
        return value
      },
    }
    const profile = parseEarnDeploymentProfile(
      {
        version: 1,
        id: 'migrated',
        chainId: 4217,
        owner: at(9),
        engine,
        core: { migrationMode: 'OperatorEnabled' },
      },
      { deployer: at(9), factories: resolveEarnFactoryRelease(4217) },
    )
    const record = {
      target: { chainId: 4217, genesisHash: zeroHash },
      addresses: { asset, earnVault, engine: creation },
      source: { factoryDeploymentId: zeroHash },
    } as unknown as EarnDeploymentRecord
    try {
      vi.spyOn(Bundle, 'loadEarnProfileBundle').mockReturnValue({ profile, record } as never)
      vi.spyOn(Runtime, 'rpcClient').mockReturnValue(chain as never)
      vi.spyOn(Reconcile, 'verifyEarnDeploymentState').mockResolvedValue({})
      vi.spyOn(Provenance, 'verifyDeploymentProvenance').mockResolvedValue(undefined)
      vi.spyOn(Verify, 'verifyRecordedDeploymentSources').mockResolvedValue(undefined)
      const { readiness } = await verifyEarnProfile({
        environment: {},
        profilePath: 'profile.json',
        root,
        rpcUrl: 'https://chain.test',
      })
      expect(readiness).toMatchObject({ status: 'blocked' })

      // A migration after inspection accepted the engine's owner is not reported as that engine.
      vi.spyOn(Reconcile, 'verifyEarnDeploymentState').mockImplementation(async () => {
        reads[at(10)] = upshift(true)
        reads[earnVault]!.engine = at(10)
        return {}
      })
      reads[earnVault]!.engine = current
      await expect(
        verifyEarnProfile({
          environment: {},
          profilePath: 'profile.json',
          root,
          rpcUrl: 'https://chain.test',
        }),
      ).rejects.toThrow('engine changed during verification')
    } finally {
      vi.restoreAllMocks()
    }
  })
})

describe('deployEarnProfile committed source recovery', () => {
  test.each([false, true])(
    'rejects an unverified adopted engine before activation (consumer source retained: %s)',
    async (otherSource) => {
      const preflight = Reconcile.preflightEarnDeployment
      const fixture = pendingSourceDeployment()
      try {
        if (otherSource) {
          const record = structuredClone(fixture.record)
          record.actions['deploy-core']!.transactions = [fixture.creation]
          const source = await fixture.verifySources({
            ...fixture.options,
            client: fixture.chain as never,
            record,
          })
          publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, {
            ...record,
            source: {
              ...record.source,
              verifierUrl: source.verifierUrl,
              contracts: { earnVault: source.contracts.earnVault! },
            },
          })
        }
        const published = readFileSync(fixture.recordPath, 'utf8')
        vi.spyOn(ChildProcess, 'execFileSync').mockReturnValue('0x6001')
        vi.mocked(Reconcile.preflightEarnDeployment).mockImplementation((...parameters) =>
          parameters[6] ? preflight(...parameters) : Promise.resolve(),
        )
        const activation = vi.spyOn(Plan, 'activationActions')
        await expect(deployEarnProfile(fixture.options)).rejects.toThrow(
          'Existing engine runtime does not match this checkout',
        )
        expect(activation).not.toHaveBeenCalled()
        expect(fixture.verification).not.toHaveBeenCalled()
        expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )

  test('preserves an admitted engine in a partial pending record after checkout drift', async () => {
    const fixture = pendingSourceDeployment()
    try {
      const record = structuredClone(fixture.record)
      record.actions['deploy-core']!.transactions = [fixture.creation]
      const source = await fixture.verifySources({
        ...fixture.options,
        client: fixture.chain as never,
        record,
      })
      publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, {
        ...record,
        source: {
          ...record.source,
          verifierUrl: source.verifierUrl,
          contracts: { engine: source.contracts.engine! },
        },
      })
      const readSource = fixture.dependencies.readSource.getMockImplementation()!
      fixture.dependencies.readSource.mockImplementation((path) =>
        path.endsWith('VedaEngine.sol') ? 'different checkout engine' : readSource(path),
      )
      const compiler = vi.mocked(ChildProcess.execFileSync)
      compiler.mockImplementation(() => {
        throw new Error('Historical engine must not compile')
      })
      expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
      expect(fixture.read().source.contracts.engine).toEqual(source.contracts.engine)
      expect(fixture.read().actions).toEqual(record.actions)
      expect(compiler).not.toHaveBeenCalled()
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })

  test('publishes recovered creation evidence before verification without rebroadcasting or changing identity', async () => {
    const fixture = pendingSourceDeployment()
    try {
      const result = await deployEarnProfile(fixture.options)
      expect(result.state).toBe('complete')
      const recovered = {
        ...fixture.record,
        actions: {
          ...fixture.record.actions,
          'deploy-core': {
            ...fixture.record.actions['deploy-core']!,
            transactions: [fixture.creation],
          },
        },
      }
      expect(fixture.verification).toHaveBeenCalledOnce()
      expect(fixture.verification.mock.calls[0]![0].record).toEqual(recovered)
      const verified = fixture.read()
      expect(verified).toEqual({
        ...recovered,
        source: expect.objectContaining({ contractVerification: 'verified' }),
      })
      expect(verified.source.contracts.earnVault).toMatchObject({
        kind: 'erc1967-proxy',
        match: 'exact_match',
      })
      expect(existsSync(pendingDeploymentPath(fixture.options.profilePath))).toBe(false)
      expect(fixture.chain.getLogs).toHaveBeenCalledOnce()
      fixture.assertNoBroadcast()

      // The verified record and its original nonempty transactions are immutable on later resumes.
      const published = readFileSync(fixture.recordPath, 'utf8')
      expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
      expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
      expect(fixture.verification).toHaveBeenCalledOnce()
      expect(fixture.chain.getLogs).toHaveBeenCalledOnce()
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })

  test('recovers an earlier engine receipt without moving the claim scan forward or replacing core evidence', async () => {
    const fixture = pendingSourceDeployment({ provisionEngine: true })
    try {
      expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
      const recovered = {
        ...fixture.record,
        deploymentBlock: '8',
        actions: {
          ...fixture.record.actions,
          'deploy-engine': {
            ...fixture.record.actions['deploy-engine']!,
            transactions: [fixture.engineCreation],
          },
        },
      }
      expect(fixture.verification.mock.calls[0]![0].record).toEqual(recovered)
      expect(fixture.read()).toEqual({
        ...recovered,
        source: expect.objectContaining({ contractVerification: 'verified' }),
      })
      expect(fixture.chain.getLogs).toHaveBeenCalledOnce()
      expect(fixture.chain.getLogs.mock.calls[0]![0].address).toBe(
        fixture.record.factories.erc4626Engine,
      )
      const published = readFileSync(fixture.recordPath, 'utf8')
      expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
      expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
      expect(fixture.chain.getLogs).toHaveBeenCalledOnce()
      expect(fixture.verification).toHaveBeenCalledOnce()
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })

  test('preserves nonempty creation transactions in a source-pending record', async () => {
    const fixture = pendingSourceDeployment()
    try {
      const record = {
        ...fixture.record,
        actions: {
          ...fixture.record.actions,
          'deploy-core': {
            ...fixture.record.actions['deploy-core']!,
            transactions: [fixture.creation],
          },
        },
      }
      publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, record)
      fixture.chain.getLogs.mockRejectedValue(new Error('Recorded creation must not be replaced'))
      expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
      expect(fixture.verification.mock.calls[0]![0].record).toEqual(record)
      expect(fixture.read().actions).toEqual(record.actions)
      expect(fixture.chain.getLogs).not.toHaveBeenCalled()
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })

  test.each([false, true])(
    'keeps repaired evidence through verifier downtime and cache-free resume (provision engine: %s)',
    async (provisionEngine) => {
      const fixture = pendingSourceDeployment({ provisionEngine })
      try {
        const fetch = fixture.dependencies.fetch.getMockImplementation()!
        fixture.dependencies.fetch.mockResolvedValue(new Response('{}', { status: 503 }))
        const result = await deployEarnProfile(fixture.options)
        expect(result.state).toBe('verification-pending')
        const pending = fixture.read()
        expect(pending.source).toEqual(fixture.record.source)
        expect(pending.actions['deploy-core']?.transactions).toEqual([fixture.creation])
        expect(pending.actions['bind-core']).toEqual(fixture.record.actions['bind-core'])
        expect(pending.deploymentBlock).toBe(provisionEngine ? '8' : '10')
        if (provisionEngine)
          expect(pending.actions['deploy-engine']?.transactions).toEqual([fixture.engineCreation])

        rmSync(pendingDeploymentPath(fixture.options.profilePath))
        fixture.chain.getLogs.mockRejectedValue(new Error('Creation discovery must not repeat'))
        fixture.dependencies.fetch.mockImplementation(fetch)
        expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
        expect(fixture.verification.mock.calls[1]![0].record).toEqual(pending)
        expect(fixture.read().source.contractVerification).toBe('verified')
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )

  test.each(['missing event', 'reverted receipt', 'later creation bound'])(
    'does not publish an invalid repair after %s',
    async (failure) => {
      const fixture = pendingSourceDeployment()
      try {
        if (failure === 'missing event') fixture.chain.getLogs.mockResolvedValue([])
        if (failure === 'reverted receipt') fixture.receipt.status = 'reverted'
        if (failure === 'later creation bound') {
          // A recovered receipt may widen the scan, but cannot replace an earlier archive-proven bound.
          fixture.receipt.blockNumber = 11n
          publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, {
            ...fixture.record,
            actions: {
              ...fixture.record.actions,
              'bind-core': { ...fixture.record.actions['bind-core']!, transactions: [] },
            },
          })
        }
        const published = readFileSync(fixture.recordPath, 'utf8')
        await expect(deployEarnProfile(fixture.options)).rejects.toThrow(
          failure === 'missing event'
            ? /did not return EarnStackDeployed/
            : failure === 'reverted receipt'
              ? /not the successful recorded transaction/
              : /earliest recorded receipt/,
        )
        expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
        expect(fixture.read().source.contractVerification).toBe('pending')
        expect(fixture.verification).not.toHaveBeenCalled()
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )

  test.each(['missing event', 'reverted receipt', 'unrelated receipt', 'changed runtime'])(
    'does not verify earlier engine recovery with %s',
    async (failure) => {
      const fixture = pendingSourceDeployment({ provisionEngine: true })
      try {
        if (failure === 'missing event') fixture.chain.getLogs.mockResolvedValue([])
        if (failure === 'reverted receipt') fixture.engineReceipt.status = 'reverted'
        if (failure === 'unrelated receipt') fixture.engineReceipt.logs = []
        if (failure === 'changed runtime') {
          const getCode = fixture.chain.getCode.getMockImplementation()!
          fixture.chain.getLogs.mockImplementation(async () => {
            // Change after initial admission to exercise the repaired candidate's provenance check.
            fixture.chain.getCode.mockImplementation(async (parameters) =>
              parameters.address === fixture.record.addresses.engine
                ? '0x6001'
                : getCode(parameters),
            )
            return [{ transactionHash: fixture.engineCreation }]
          })
        }
        const published = readFileSync(fixture.recordPath, 'utf8')
        await expect(deployEarnProfile(fixture.options)).rejects.toThrow(
          failure === 'missing event'
            ? /did not return the factory creation event/
            : failure === 'reverted receipt'
              ? /not the successful recorded transaction/
              : failure === 'unrelated receipt'
                ? /does not prove creation/
                : /Runtime bytecode hash changed/,
        )
        expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
        expect(fixture.verification).not.toHaveBeenCalled()
        expect(fixture.read().source).toEqual(fixture.record.source)
        expect(fixture.read().actions['deploy-core']).toEqual(fixture.record.actions['deploy-core'])
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )

  test.each([false, true])(
    'rejects unrelated creation evidence without poisoning a corrected retry (engine: %s)',
    async (provisionEngine) => {
      const fixture = pendingSourceDeployment({ provisionEngine })
      try {
        const receipt = provisionEngine ? fixture.engineReceipt : fixture.receipt
        const unrelated: Hex = `0x${'ff'.repeat(32)}`
        const getReceipt = fixture.chain.getTransactionReceipt.getMockImplementation()!
        fixture.chain.getLogs.mockResolvedValue([{ transactionHash: unrelated }])
        fixture.chain.getTransactionReceipt.mockImplementation(async (parameters) =>
          parameters.hash === unrelated
            ? { ...receipt, transactionHash: unrelated, blockNumber: 7n, logs: [] }
            : getReceipt(parameters),
        )
        const published = readFileSync(fixture.recordPath, 'utf8')
        await expect(deployEarnProfile(fixture.options)).rejects.toThrow(/does not prove creation/)
        expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
        expect(fixture.verification).not.toHaveBeenCalled()
        const pending = JSON.parse(
          readFileSync(pendingDeploymentPath(fixture.options.profilePath), 'utf8'),
        )
        expect(
          pending.actions[provisionEngine ? 'deploy-engine' : 'deploy-core'].transactions,
        ).toEqual([])

        fixture.chain.getLogs.mockResolvedValue([{ transactionHash: receipt.transactionHash }])
        expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
        expect(
          fixture.read().actions[provisionEngine ? 'deploy-engine' : 'deploy-core']?.transactions,
        ).toEqual([receipt.transactionHash])
        expect(fixture.read().deploymentBlock).toBe(provisionEngine ? '8' : '10')
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )

  test('never marks the repaired record verified after noncanonical source', async () => {
    const fixture = pendingSourceDeployment()
    try {
      fixture.dependencies.readSource.mockReturnValue('noncanonical source')
      await expect(deployEarnProfile(fixture.options)).rejects.toThrow(/source/)
      expect(fixture.verification).toHaveBeenCalledOnce()
      expect(fixture.read().source).toEqual(fixture.record.source)
      expect(fixture.read().actions['deploy-core']?.transactions).toEqual([fixture.creation])
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })

  test('does not rewrite nonempty invalid source-pending history from an earlier run', async () => {
    const fixture = pendingSourceDeployment()
    try {
      const unrelated: Hex = `0x${'ff'.repeat(32)}`
      const getReceipt = fixture.chain.getTransactionReceipt.getMockImplementation()!
      fixture.chain.getTransactionReceipt.mockImplementation(async (parameters) =>
        parameters.hash === unrelated
          ? { ...fixture.receipt, transactionHash: unrelated, logs: [] }
          : getReceipt(parameters),
      )
      publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, {
        ...fixture.record,
        actions: {
          ...fixture.record.actions,
          'deploy-core': { ...fixture.record.actions['deploy-core']!, transactions: [unrelated] },
        },
      })
      const published = readFileSync(fixture.recordPath, 'utf8')
      await expect(deployEarnProfile(fixture.options)).rejects.toThrow(/does not prove creation/)
      expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
      expect(fixture.chain.getLogs).not.toHaveBeenCalled()
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })

  test('refuses to repair an already-verified record with missing creation evidence', async () => {
    const fixture = pendingSourceDeployment()
    try {
      const record = {
        ...fixture.record,
        actions: {
          ...fixture.record.actions,
          'deploy-core': {
            ...fixture.record.actions['deploy-core']!,
            transactions: [fixture.creation],
          },
        },
      }
      const source = await fixture.verifySources({
        ...fixture.options,
        client: fixture.chain as never,
        record,
      })
      publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, {
        ...fixture.record,
        source: { ...fixture.record.source, ...source },
      })
      const published = readFileSync(fixture.recordPath, 'utf8')
      await expect(deployEarnProfile(fixture.options)).rejects.toThrow(
        /Missing or ambiguous creation transaction/,
      )
      expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
      expect(fixture.chain.getLogs).not.toHaveBeenCalled()
      expect(fixture.verification).not.toHaveBeenCalled()
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })
})

describe('retained historical direct creation', () => {
  test.each(['none', 'source', 'input', 'sender', 'receipt'] as const)(
    'publishes retained history during a verifier outage and rechecks cache-free retry (%s corruption)',
    async (corruption) => {
      const fixture = pendingSourceDeployment({ retainedController: true })
      try {
        const record = structuredClone(fixture.record)
        record.actions['deploy-core']!.transactions = [fixture.creation]
        const source = await fixture.verifySources({
          ...fixture.options,
          client: fixture.chain as never,
          record,
        })
        const verified = { ...record, source: { ...record.source, ...source } }
        publishProfileDeploymentRecord(
          fixture.options.profilePath,
          fixture.options.profile,
          verified,
        )
        const controller = {
          ...verified.source.contracts.earnContributionController,
          commit: verified.source.commit,
        }
        fixture.removeBoostRewards()
        const compiler = vi.spyOn(ChildProcess, 'execFileSync').mockReturnValue('0x6002' as never)
        const fetch = fixture.dependencies.fetch.getMockImplementation()!
        fixture.dependencies.fetch.mockResolvedValue(new Response('{}', { status: 503 }))
        // Isolate external activation while exercising its real post-publication dispatch.
        const step = deploymentStep('authorize-router')
        const activationPlan = vi.spyOn(Plan, 'activationActions').mockReturnValue([
          {
            id: step.id,
            authority: step.authority.id,
            execution: step.execution,
            summary: step.summary,
          },
        ])
        const prepare = Reconcile.prepareLifecycleStep
        const activation = vi.fn(async (parameters: Parameters<typeof prepare>[0]) => {
          expect(fixture.read().source.contractVerification).toBe('pending')
          return prepare({ ...parameters, actions: [] })
        })
        const preparation = vi
          .spyOn(Reconcile, 'prepareLifecycleStep')
          .mockImplementation((parameters) =>
            parameters.actions?.[0]?.id === step.id ? activation(parameters) : prepare(parameters),
          )
        const result = await deployEarnProfile(fixture.options)
        expect(result.state).toBe('verification-pending')
        const pending = fixture.read()
        expect(pending.source.contractVerification).toBe('pending')
        expect(pending.source.contracts.earnContributionController).toEqual(controller)
        expect(pending.actions['deploy-contribution-controller']).toEqual(
          verified.actions['deploy-contribution-controller'],
        )
        expect(pending.addresses.earnMerkleRewardDistributor).toBeUndefined()
        expect(activation).toHaveBeenCalledOnce()
        activationPlan.mockRestore()
        preparation.mockRestore()
        rmSync(pendingDeploymentPath(fixture.options.profilePath))
        fixture.dependencies.fetch.mockImplementation(fetch)
        const publishedPending = readFileSync(fixture.recordPath, 'utf8')
        const transaction = { ...fixture.minedTransaction }
        const getReceipt = fixture.chain.getTransactionReceipt.getMockImplementation()!
        const readSource = fixture.dependencies.readSource.getMockImplementation()!
        if (corruption === 'input') fixture.minedTransaction.input = '0x6000'
        if (corruption === 'sender') fixture.minedTransaction.from = zeroAddress
        if (corruption === 'receipt')
          fixture.chain.getTransactionReceipt.mockImplementation(async (parameters) => ({
            ...(await getReceipt(parameters)),
            ...(parameters.hash === transaction.hash ? { contractAddress: zeroAddress } : {}),
          }))
        if (corruption === 'source') {
          fixture.dependencies.fetch.mockImplementation(async (input) => {
            const response = await fetch(input)
            if (
              !String(input)
                .toLowerCase()
                .includes(record.addresses.earnContributionController!.toLowerCase())
            )
              return response
            return Response.json({
              ...((await response.json()) as object),
              sources: {
                'src/earn/rewards/EarnContributionController.sol': { content: 'changed source' },
              },
            })
          })
          // Matching today's checkout cannot replace the historical source-input hash.
          fixture.dependencies.readSource.mockImplementation((path) =>
            path.endsWith('EarnContributionController.sol') ? 'changed source' : readSource(path),
          )
        }
        if (corruption !== 'none') {
          await expect(deployEarnProfile(fixture.options)).rejects.toThrow()
          expect(readFileSync(fixture.recordPath, 'utf8')).toBe(publishedPending)
          Object.assign(fixture.minedTransaction, transaction)
          fixture.chain.getTransactionReceipt.mockImplementation(getReceipt)
          fixture.dependencies.fetch.mockImplementation(fetch)
        }
        // Historical checks do not read the current checkout, even after its source text has changed.
        fixture.dependencies.readSource.mockReturnValue('today’s different source')
        expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
        expect(fixture.read().source.contracts.earnContributionController).toEqual(controller)
        expect(compiler).not.toHaveBeenCalled()
        const published = readFileSync(fixture.recordPath, 'utf8')
        expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
        expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )
  test('never treats unverified direct creation as retained history during an outage', async () => {
    const fixture = pendingSourceDeployment({ retainedController: true })
    try {
      const record = structuredClone(fixture.record)
      record.actions['deploy-core']!.transactions = [fixture.creation]
      publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, record)
      fixture.removeBoostRewards()
      const published = readFileSync(fixture.recordPath, 'utf8')
      const compiler = vi.spyOn(ChildProcess, 'execFileSync').mockReturnValue('0x6002' as never)
      fixture.dependencies.fetch.mockResolvedValue(new Response('{}', { status: 503 }))
      await expect(deployEarnProfile(fixture.options)).rejects.toThrow(/unexpected creation input/)
      expect(compiler).toHaveBeenCalledTimes(2)
      expect(Verify.verifyRecordedStepCreation).not.toHaveBeenCalled()
      expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })
  test.each(['source', 'input', 'sender', 'receipt'] as const)(
    'rejects corrupt retained %s evidence before publishing a replacement record',
    async (corruption) => {
      const fixture = pendingSourceDeployment({ retainedController: true })
      try {
        const record = structuredClone(fixture.record)
        record.actions['deploy-core']!.transactions = [fixture.creation]
        const source = await fixture.verifySources({
          ...fixture.options,
          client: fixture.chain as never,
          record,
        })
        publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, {
          ...record,
          source: { ...record.source, ...source },
        })
        fixture.removeBoostRewards()
        const published = readFileSync(fixture.recordPath, 'utf8')
        const compiler = vi.spyOn(ChildProcess, 'execFileSync').mockReturnValue('0x6002' as never)
        if (corruption === 'input') fixture.minedTransaction.input = '0x6000'
        if (corruption === 'sender')
          fixture.minedTransaction.from = getAddress(`0x${'f'.repeat(40)}`)
        if (corruption === 'receipt') {
          const receipt = fixture.chain.getTransactionReceipt.getMockImplementation()!
          fixture.chain.getTransactionReceipt.mockImplementation(async (parameters) => ({
            ...(await receipt(parameters)),
            ...(parameters.hash === fixture.minedTransaction.hash
              ? { contractAddress: zeroAddress }
              : {}),
          }))
        }
        if (corruption === 'source') {
          const fetch = fixture.dependencies.fetch.getMockImplementation()!
          fixture.dependencies.fetch.mockImplementation(async (input) => {
            const response = await fetch(input)
            if (
              !String(input)
                .toLowerCase()
                .includes(record.addresses.earnContributionController!.toLowerCase())
            )
              return response
            return Response.json({
              ...((await response.json()) as object),
              sources: {
                'src/earn/rewards/EarnContributionController.sol': { content: 'corrupt source' },
              },
            })
          })
        }
        await expect(deployEarnProfile(fixture.options)).rejects.toThrow()
        expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
        expect(compiler).not.toHaveBeenCalled()
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )
  test('keeps a verified controller when unrelated rewards are removed after compiler settings change', async () => {
    const fixture = pendingSourceDeployment({ retainedController: true })
    try {
      const record = structuredClone(fixture.record)
      record.actions['deploy-core']!.transactions = [fixture.creation]
      const source = await fixture.verifySources({
        ...fixture.options,
        client: fixture.chain as never,
        record,
      })
      const admitted = `0x${'a'.repeat(40)}` as const
      const today = `0x${'b'.repeat(40)}` as const
      const verified = {
        ...record,
        source: { ...record.source, ...source, commit: admitted as Hex | null },
      }
      publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, verified)
      fixture.removeBoostRewards()
      const capture = vi.mocked(Provenance.captureDeploymentSource).getMockImplementation()!
      vi.mocked(Provenance.captureDeploymentSource).mockImplementation((options) => ({
        ...capture(options),
        commit: today,
      }))
      // The source text is unchanged, but today's compiler settings produce different initcode.
      const compiler = vi.spyOn(ChildProcess, 'execFileSync').mockReturnValue('0x6002' as never)
      const result = await deployEarnProfile(fixture.options)
      expect(result.state).toBe('complete')
      const retained = fixture.read()
      expect(retained.addresses.earnContributionController).toBe(
        verified.addresses.earnContributionController,
      )
      expect(retained.actions['deploy-contribution-controller']).toEqual(
        verified.actions['deploy-contribution-controller'],
      )
      expect(retained.addresses.earnMerkleRewardDistributor).toBeUndefined()
      // The record names today's checkout; each retained source names the commit it was admitted from.
      expect(retained.source.commit).toBe(today)
      for (const key of ['engine', 'earnVault', 'earnContributionController'] as const)
        expect(retained.source.contracts[key]).toEqual({
          ...verified.source.contracts[key],
          commit: admitted,
        })
      expect(compiler).not.toHaveBeenCalled()
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })
})

describe('interrupted replacement after a build change', () => {
  test.each([true, false])(
    'checks the build of a contract Forge wrote before its action was recorded (deployed: %s)',
    async (deployed) => {
      const fixture = pendingSourceDeployment({ retainedRouter: true })
      try {
        const record = structuredClone(fixture.record)
        record.actions['deploy-core']!.transactions = [fixture.creation]
        const source = await fixture.verifySources({
          ...fixture.options,
          client: fixture.chain as never,
          record,
        })
        publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, {
          ...record,
          source: { ...record.source, ...source },
        })
        // A profile outside the checkout keeps Forge's outputs in a staging copy until the next run.
        const options = { ...fixture.options, root: join(fixture.options.root, 'checkout') }
        const { profilePath, profile } = options
        const interrupted = getAddress(`0x${'b9'.padStart(40, '0')}`)
        const staged = foundryOutputPath(options.root, profilePath)
        mkdirSync(join(staged, '..'), { recursive: true })
        writeFileSync(
          staged,
          JSON.stringify({
            ...loadPendingDeployment(profilePath, profile),
            latestOutputs: { zoneRouter: interrupted },
          }),
        )
        const getCode = fixture.chain.getCode.getMockImplementation()!
        fixture.chain.getCode.mockImplementation(async (parameters) =>
          !deployed && parameters.address === interrupted ? '0x' : getCode(parameters),
        )
        const checked = vi
          .mocked(Provenance.replacedComponents)
          .mockImplementation(
            async (_client, _profile, { addresses }) =>
              new Set(addresses.zoneRouter === interrupted ? (['zoneRouter'] as const) : []),
          )
        expect((await deployEarnProfile(options)).state).toBe('complete')
        // Only deployed code has a build to compare; Forge's simulation writes addresses without any.
        expect(checked.mock.calls.at(-1)![2].addresses.zoneRouter).toBe(
          deployed ? interrupted : undefined,
        )
        const resumed = vi.mocked(Reconcile.preflightEarnDeployment).mock.calls[0]![5]!
        expect(resumed.zoneRouter).toBe(deployed ? record.addresses.zoneRouter : interrupted)
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )
})

describe('released router factory across mode changes', () => {
  test.each([false, true])(
    'admits the new router through the released factory across a mode change (verifier outage: %s)',
    async (outage) => {
      const fixture = pendingSourceDeployment({ retainedRouter: true })
      try {
        const record = structuredClone(fixture.record)
        record.actions['deploy-core']!.transactions = [fixture.creation]
        const source = await fixture.verifySources({
          ...fixture.options,
          client: fixture.chain as never,
          record,
        })
        const verified = { ...record, source: { ...record.source, ...source } }
        // The released factory is an external address: admitted for its routers, never a step output.
        expect(verified.source.contracts.zoneRouterFactory).toBeUndefined()
        const admitted = verified.source.contracts.zoneRouter
        if (admitted?.kind !== 'source') throw new Error('Missing router source')
        expect(admitted.creationFactory).toMatchObject({
          address: fixture.releasedFactory,
          name: 'ZoneRouterFactory',
          match: 'exact_match',
        })
        publishProfileDeploymentRecord(
          fixture.options.profilePath,
          fixture.options.profile,
          verified,
        )
        fixture.changeRouterMode()
        const compiler = vi.spyOn(ChildProcess, 'execFileSync').mockReturnValue('0x6002' as never)
        const fetch = fixture.dependencies.fetch.getMockImplementation()!
        if (outage)
          fixture.dependencies.fetch.mockResolvedValue(new Response('{}', { status: 503 }))
        expect((await deployEarnProfile(fixture.options)).state).toBe(
          outage ? 'verification-pending' : 'complete',
        )
        expect(
          fixture.verification.mock.calls[0]![0].record.source!.contracts.zoneRouter,
        ).toBeUndefined()
        if (outage) {
          expect(fixture.read().source.contractVerification).toBe('pending')
          expect(fixture.read().source.contracts.zoneRouter).toBeUndefined()
          rmSync(pendingDeploymentPath(fixture.options.profilePath))
          fixture.dependencies.fetch.mockImplementation(fetch)
          expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
        }
        const retained = fixture.read()
        expect(retained.addresses.zoneRouter).toBe(fixture.nextRouter)
        expect(retained.addresses.zoneRouterFactory).toBe(fixture.releasedFactory)
        expect(retained.actions['deploy-zone-router']!.transactions).toEqual([
          fixture.nextRouterCreation,
        ])
        expect(retained.source.contracts.zoneRouterFactory).toBeUndefined()
        expect(retained.source.contracts.zoneRouter).toMatchObject({
          kind: 'source',
          creationFactory: admitted.creationFactory,
        })
        // The router pins the factory identity it was admitted with, across checkout changes.
        const readSource = fixture.dependencies.readSource.getMockImplementation()!
        fixture.dependencies.readSource.mockImplementation((path) =>
          path.endsWith('/ZoneRouterFactory.sol')
            ? 'today’s different factory source'
            : readSource(path),
        )
        const published = readFileSync(fixture.recordPath, 'utf8')
        expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
        expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
        expect(compiler).not.toHaveBeenCalled()
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )

  test('tolerates a record carrying the retired zoneRouterFactory component and its action', async () => {
    const fixture = pendingSourceDeployment({ retainedRouter: true })
    try {
      const record = structuredClone(fixture.record)
      record.actions['deploy-core']!.transactions = [fixture.creation]
      const source = await fixture.verifySources({
        ...fixture.options,
        client: fixture.chain as never,
        record,
      })
      const verified = { ...record, source: { ...record.source, ...source } }
      publishProfileDeploymentRecord(fixture.options.profilePath, fixture.options.profile, verified)
      const legacy = JSON.parse(readFileSync(fixture.recordPath, 'utf8'))
      legacy.componentDeploymentIntentHashes.zoneRouterFactory = '0'.repeat(64)
      // Its receipt is one the record already holds, so the deployment block it bounds is unchanged.
      legacy.actions['deploy-zone-router-factory'] = verified.actions['deploy-core']
      writeFileSync(fixture.recordPath, JSON.stringify(legacy))
      expect((await deployEarnProfile(fixture.options)).state).toBe('complete')
      const retained = fixture.read()
      expect(retained.addresses.zoneRouter).toBe(record.addresses.zoneRouter)
      expect(retained.addresses.zoneRouterFactory).toBe(fixture.releasedFactory)
      expect(retained.actions).toMatchObject(verified.actions)
      fixture.assertNoBroadcast()
    } finally {
      fixture.cleanup()
    }
  })

  test.each(['factory source', 'new router source', 'address'] as const)(
    'rejects changed %s evidence rather than carrying the previous proof',
    async (corruption) => {
      const fixture = pendingSourceDeployment({ retainedRouter: true })
      try {
        const record = structuredClone(fixture.record)
        record.actions['deploy-core']!.transactions = [fixture.creation]
        const source = await fixture.verifySources({
          ...fixture.options,
          client: fixture.chain as never,
          record,
        })
        const verified = { ...record, source: { ...record.source, ...source } }
        publishProfileDeploymentRecord(
          fixture.options.profilePath,
          fixture.options.profile,
          verified,
        )
        fixture.changeRouterMode()
        const published = readFileSync(fixture.recordPath, 'utf8')
        const compiler = vi.spyOn(ChildProcess, 'execFileSync').mockReturnValue('0x6002' as never)
        if (corruption === 'factory source' || corruption === 'new router source') {
          const target =
            corruption === 'factory source' ? fixture.releasedFactory : fixture.nextRouter
          const fetch = fixture.dependencies.fetch.getMockImplementation()!
          fixture.dependencies.fetch.mockImplementation(async (input) => {
            const response = await fetch(input)
            if (!String(input).toLowerCase().includes(target.toLowerCase())) return response
            return Response.json({
              ...((await response.json()) as object),
              sources: { 'src/Changed.sol': { content: 'changed source' } },
            })
          })
        }
        if (corruption === 'address') {
          // A source-verified factory that did not emit the router's creation event proves nothing.
          fixture.verifiedContracts.set(
            fixture.otherFactory.toLowerCase(),
            'src/zone/ZoneRouterFactory.sol:ZoneRouterFactory',
          )
          const prepare = Reconcile.prepareLifecycleStep
          vi.spyOn(Reconcile, 'prepareLifecycleStep').mockImplementation(async (parameters) => {
            const result = await prepare(parameters)
            if (result.kind === 'complete')
              result.pending.outputs.zoneRouterFactory = fixture.otherFactory
            return result
          })
        }
        await expect(deployEarnProfile(fixture.options)).rejects.toThrow(
          corruption === 'address'
            ? /does not prove creation/
            : corruption === 'factory source'
              ? /canonical source src\/zone\/ZoneRouterFactory\.sol/
              : /canonical source src\/zone\/ZoneRouter\.sol/,
        )
        // A new output is durably pending before source admission; it never acquires the old router's proof.
        if (corruption === 'address')
          expect(readFileSync(fixture.recordPath, 'utf8')).toBe(published)
        else {
          expect(fixture.read().source.contractVerification).toBe('pending')
          expect(fixture.read().source.contracts.zoneRouter).toBeUndefined()
        }
        expect(compiler).not.toHaveBeenCalled()
        fixture.assertNoBroadcast()
      } finally {
        fixture.cleanup()
      }
    },
  )
})

/** Exercises real record publication, reconciliation, provenance, and source checks over read-only RPC fixtures. */
function pendingSourceDeployment({
  provisionEngine = false,
  retainedController = false,
  retainedRouter = false,
} = {}) {
  const directory = mkdtempSync(join(tmpdir(), 'earn-pending-source-'))
  const address = (suffix: string) => getAddress(`0x${suffix.padStart(40, '0')}`)
  const creation: Hex = `0x${'ab'.repeat(32)}`
  const controllerCreation: Hex = `0x${'ca'.repeat(32)}`
  const distributorCreation: Hex = `0x${'da'.repeat(32)}`
  const releaseCreation: Hex = `0x${'fa'.repeat(32)}`
  const routerCreation: Hex = `0x${'fb'.repeat(32)}`
  const nextRouterCreation: Hex = `0x${'fc'.repeat(32)}`
  const nextRouter = address('b2')
  // The registry's ZoneRouterFactory: `pnpm release` creates it, so no profile action carries its creation.
  const releasedFactory = address('f0')
  const otherFactory = address('f1')
  let routerChanged = false
  const historicalBytecode = '0x6001'
  const engineCreation: Hex = `0x${'ac'.repeat(32)}`
  const venue = address('a')
  const binding: Hex = `0x${'cd'.repeat(32)}`
  const genesis: Hex = `0x${'ef'.repeat(32)}`
  const runtime: Hex = '0x6000'
  const vaultImplementation = address('7')
  const feesImplementation = address('8')
  const tip20Factory = address('9')
  const addresses = {
    engine: address('1'),
    earnVault: address('21'),
    earnShare: address('22'),
    earnFees: address('23'),
    asset: address('6'),
    ...(retainedRouter
      ? {
          zoneRouterFactory: releasedFactory,
          zoneRouter: address('b1'),
          zoneRouterPortal: address('b0'),
        }
      : {}),
    ...(retainedController
      ? { earnContributionController: address('c0'), earnMerkleRewardDistributor: address('d0') }
      : {}),
  }
  const authored = {
    version: 1,
    id: 'pending-source-test',
    chainId: 4217,
    owner: address('4'),
    ...(retainedRouter
      ? { zoneRouter: { zoneId: 123, ops: ['spend'], spenders: [address('e1')] } }
      : {}),
    ...(retainedController
      ? {
          targetYield: {
            startTimestamp: 1_800_000_000,
            endTimestamp: 1_800_086_400,
            intervalSeconds: 300,
            annualRate: { bps: 500 },
            funding: [{ wallet: address('f'), remainder: true }],
          },
          boostRewards: {
            startTimestamp: 1_800_000_000,
            endTimestamp: 1_800_086_400,
            intervalSeconds: 300,
            targetAnnualRateBps: 500,
            perUserPrincipalCapAssets: '100',
            totalPrincipalCapAssets: '1000',
            treasury: address('e'),
            funding: { wallet: address('f') },
            excludedAddresses: [],
          },
        }
      : {}),
    engine: provisionEngine
      ? { kind: 'erc4626', venue }
      : { kind: 'veda', address: addresses.engine },
  }
  let profile = parseEarnDeploymentProfile(authored, {
    deployer: address('2'),
    factories: { earn: address('3'), erc4626Engine: address('5') },
  })
  const options = {
    environment: {},
    profile,
    profilePath: join(directory, 'profiles', profile.id, 'profile.json'),
    root: directory,
    rpcUrl: 'https://chain.test',
    trustedIdentity: { deployer: profile.deployer, factories: profile.factories },
  }
  mkdirSync(join(directory, 'profiles', profile.id), { recursive: true })
  writeFileSync(options.profilePath, JSON.stringify(authored))
  const artifact = join(options.root, 'out', 'deploy', 'VedaEngine.sol')
  mkdirSync(artifact, { recursive: true })
  writeFileSync(
    join(artifact, 'VedaEngine.json'),
    JSON.stringify({ deployedBytecode: { immutableReferences: {} } }),
  )
  vi.spyOn(ChildProcess, 'execFileSync').mockImplementation((command, parameters) => {
    if (
      command !== 'forge' ||
      parameters?.[1] !== 'src/earn/engines/veda/VedaEngine.sol:VedaEngine' ||
      parameters?.[2] !== 'deployedBytecode'
    )
      throw new Error('Unexpected compiler invocation')
    return runtime
  })
  const recordPath = profileDeploymentPath(options.profilePath)
  const read = () => loadProfileDeploymentRecord(options.profilePath, profile)
  const feesRuntime: Hex = `0x363d3d373d3d3d363d73${feesImplementation.slice(2)}5af43d82803e903d91602b57fd5bf3`
  const code = (target: string) => (target === addresses.earnFees ? feesRuntime : runtime)
  const record: EarnDeploymentRecord = {
    version: 4,
    deploymentId: profile.id,
    deployer: profile.deployer,
    owner: profile.owner,
    factories: profile.factories,
    deploymentIntentHash: deploymentIntentHash(profile),
    componentDeploymentIntentHashes: componentDeploymentIntentHashes(profile),
    target: { chainId: profile.chainId, genesisHash: genesis },
    assetDecimals: 6,
    deploymentBlock: '10',
    generatedAt: '2026-01-01T00:00:00.000Z',
    source: {
      factoryDeploymentId: profileFactoryDeploymentId(profile),
      commit: null,
      treeDirty: null,
      foundryVersion: null,
      contractVerification: 'pending',
      verifierUrl: null,
      contracts: {},
    },
    runtimeCodeHashes: Object.fromEntries(
      runtimeCodeAddressKeysFor(addresses).map((key) => [
        key,
        keccak256(code(addresses[key as keyof typeof addresses]!)),
      ]),
    ),
    addresses,
    actions: Object.fromEntries(
      deploymentActions(profile).map(({ id }) => [
        id,
        {
          completedAt: '2026-01-01T00:00:00.000Z',
          verification: 'chain',
          transactions:
            id === 'deploy-zone-router'
              ? [routerCreation]
              : id === 'deploy-contribution-controller'
                ? [controllerCreation]
                : id === 'deploy-merkle-distributor'
                  ? [distributorCreation]
                  : id === 'bind-core'
                    ? [binding]
                    : provisionEngine && id === 'deploy-core'
                      ? [creation]
                      : [],
        },
      ]),
    ),
  }
  publishProfileDeploymentRecord(options.profilePath, profile, record)
  const event = getAbiItem({ abi: earnFactoryAbi, name: 'EarnStackDeployed' })
  const receipt = {
    status: 'success',
    transactionHash: creation,
    blockNumber: 10n,
    contractAddress: null,
    logs: [
      {
        address: profile.factories.earn,
        removed: false,
        topics: encodeEventTopics({
          abi: earnFactoryAbi,
          eventName: 'EarnStackDeployed',
          args: {
            earnVault: addresses.earnVault,
            earnShare: addresses.earnShare,
            earnFees: addresses.earnFees,
          },
        }),
        data: encodeAbiParameters(
          event.inputs.filter((input) => !input.indexed),
          [
            addresses.engine,
            addresses.asset,
            profile.owner,
            creation,
            zeroAddress,
            zeroAddress,
            0n,
            0,
            0n,
            creation,
            creation,
            creation,
            creation,
          ],
        ),
      },
    ],
  } as Pick<
    TransactionReceipt,
    'status' | 'transactionHash' | 'blockNumber' | 'contractAddress' | 'logs'
  >
  const engineEvent = getAbiItem({ abi: erc4626EngineFactoryAbi, name: 'ERC4626EngineDeployed' })
  const engineReceipt = {
    ...receipt,
    transactionHash: engineCreation,
    blockNumber: 8n,
    logs: [
      {
        address: profile.factories.erc4626Engine,
        removed: false,
        topics: encodeEventTopics({
          abi: erc4626EngineFactoryAbi,
          eventName: 'ERC4626EngineDeployed',
          args: { engine: addresses.engine, vault: venue, owner: profile.deployer },
        }),
        data: encodeAbiParameters(
          engineEvent.inputs.filter((input) => !input.indexed),
          [addresses.asset, profileFactoryDeploymentId(profile), engineCreation],
        ),
      },
    ],
  } as typeof receipt
  const minedTransaction = {
    hash: controllerCreation,
    from: profile.deployer,
    to: null,
    input:
      `${historicalBytecode}${encodeAbiParameters([{ type: 'address' }, { type: 'address' }], [addresses.earnVault, profile.owner]).slice(2)}` as Hex,
  }
  const routerEvent = getAbiItem({ abi: zoneRouterFactoryAbi, name: 'RouterDeployed' })
  const routerModeData = (hash: Hex) =>
    encodeAbiParameters(
      routerEvent.inputs.filter((input) => !input.indexed),
      [
        {
          zoneId: 123,
          enabledOps: 4,
          earnVault: zeroAddress,
          privateAsset: zeroAddress,
          pool: zeroAddress,
          customerId: zeroHash,
          spenders: [address(hash === nextRouterCreation ? 'e2' : 'e1')],
        },
      ],
    )
  const routerReceipt = (hash: Hex) => ({
    ...receipt,
    transactionHash: hash,
    logs: [
      {
        address: releasedFactory,
        removed: false,
        topics: encodeEventTopics({
          abi: zoneRouterFactoryAbi,
          eventName: 'RouterDeployed',
          args: {
            router: hash === nextRouterCreation ? nextRouter : addresses.zoneRouter!,
            modeHash: keccak256(routerModeData(hash)),
          },
        }),
        data: routerModeData(hash),
      },
    ],
  })
  const chain = {
    getTransaction: vi.fn(async ({ hash }: { hash: Hex }) => {
      if (hash === controllerCreation) return minedTransaction
      const step = deploymentStep('deploy-merkle-distributor')
      if (step.execution !== 'foundry' || !step.source)
        throw new Error('Missing source declaration')
      return {
        ...minedTransaction,
        hash,
        input:
          `${historicalBytecode}${step.source.constructorArgs(profile, addresses as never).slice(2)}` as Hex,
      }
    }),
    getChainId: vi.fn(async () => profile.chainId),
    getBlock: vi.fn(async () => ({ hash: genesis })),
    getBlockNumber: vi.fn(async () => 10n),
    getLogs: vi.fn(
      async ({ address: target }: { address: string }): Promise<{ transactionHash: Hex }[]> => [
        {
          transactionHash:
            target === releasedFactory
              ? routerChanged
                ? nextRouterCreation
                : routerCreation
              : target === profile.factories.erc4626Engine
                ? engineCreation
                : creation,
        },
      ],
    ),
    getCode: vi.fn(async ({ address, blockNumber }: { address: string; blockNumber?: bigint }) =>
      blockNumber === 9n ? '0x' : code(address),
    ),
    getTransactionReceipt: vi.fn(async ({ hash }: { hash: Hex }) =>
      hash === routerCreation || hash === nextRouterCreation
        ? routerReceipt(hash)
        : hash === controllerCreation || hash === distributorCreation
          ? {
              ...receipt,
              transactionHash: hash,
              contractAddress:
                hash === controllerCreation
                  ? addresses.earnContributionController
                  : addresses.earnMerkleRewardDistributor,
              logs: [],
            }
          : hash === engineCreation
            ? engineReceipt
            : hash === creation
              ? receipt
              : { ...receipt, status: 'success', transactionHash: hash, blockNumber: 10n },
    ),
    getStorageAt: vi.fn(async () => `0x${'0'.repeat(24)}${vaultImplementation.slice(2)}`),
    readContract: vi.fn(
      async ({
        address: target,
        functionName,
        args,
      }: {
        address: string
        functionName: string
        args?: readonly unknown[]
      }) => {
        if (retainedRouter) {
          const zoneReads: Record<string, unknown> = {
            zones: { zoneId: 123, portal: addresses.zoneRouterPortal },
            zoneFactory: zoneFactoryAddress,
            zoneId: 123,
            messenger: zoneMessengerAddress,
            encryptionKeyCount: 1n,
            sequencerCount: 1n,
            sequencerAt: address('b3'),
            calculateDepositFee: 0n,
            admin: address('b4'),
          }
          if (functionName in zoneReads) return zoneReads[functionName]
          // The mode's spender binds the released factory.
          if (functionName === 'ROUTER_FACTORY') return releasedFactory
          if (target === releasedFactory || target === otherFactory)
            return functionName === 'isRouter'
              ? args?.[0] !== zeroAddress
              : routerChanged
                ? nextRouter
                : addresses.zoneRouter
          if (target === addresses.zoneRouter || target === nextRouter) {
            const routerReads: Record<string, unknown> = {
              enabledOps: 4,
              spenders: profile.zoneRouter!.spenders,
              portal: addresses.zoneRouterPortal,
              allowedZoneId: 123,
              earnVault: zeroAddress,
              earnShare: zeroAddress,
              privateAsset: zeroAddress,
              vaultAsset: zeroAddress,
              pool: zeroAddress,
              customerId: zeroHash,
              privateAssetIsBase: false,
            }
            if (functionName in routerReads) return routerReads[functionName]
          }
        }
        const factory = {
          predictEngine: addresses.engine,
          predictEarnShare: addresses.earnShare,
          predictEarnFees: addresses.earnFees,
          tip20Factory,
          earnVaultImplementation: vaultImplementation,
          earnFeesImplementation: feesImplementation,
        }
        const values =
          target === profile.factories.earn || target === profile.factories.erc4626Engine
            ? factory
            : {
                ...addresses,
                decimals: 6,
                vault: venue,
                owner: profile.owner,
                operator: profile.owner,
              }
        if (!(functionName in values)) throw new Error(`Unexpected contract read ${functionName}`)
        return values[functionName as keyof typeof values]
      },
    ),
  }
  const contracts = new Map([
    [
      addresses.engine.toLowerCase(),
      provisionEngine
        ? 'src/earn/engines/erc4626/ERC4626Engine.sol:ERC4626Engine'
        : 'src/earn/engines/veda/VedaEngine.sol:VedaEngine',
    ],
    [
      addresses.earnVault.toLowerCase(),
      'lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy',
    ],
  ])
  if (retainedController) {
    contracts.set(
      addresses.earnContributionController!.toLowerCase(),
      'src/earn/rewards/EarnContributionController.sol:EarnContributionController',
    )
    contracts.set(
      addresses.earnMerkleRewardDistributor!.toLowerCase(),
      'src/earn/rewards/EarnMerkleRewardDistributor.sol:EarnMerkleRewardDistributor',
    )
  }
  if (retainedRouter) {
    contracts.set(releasedFactory.toLowerCase(), 'src/zone/ZoneRouterFactory.sol:ZoneRouterFactory')
    vi.spyOn(Releases, 'releasedContract').mockImplementation((chainId, key) => {
      if (chainId !== profile.chainId || key !== 'zoneRouterFactory')
        throw new Error(`Unexpected release lookup ${key}`)
      return releasedFactory
    })
    contracts.set(addresses.zoneRouter!.toLowerCase(), 'src/zone/ZoneRouter.sol:ZoneRouter')
    contracts.set(nextRouter.toLowerCase(), 'src/zone/ZoneRouter.sol:ZoneRouter')
    // Activation owns live access policy, not creation or retained-source admission.
    vi.spyOn(Plan, 'activationActions').mockReturnValue([])
  }
  const dependencies = {
    fetch: vi.fn(async (input: Parameters<typeof fetch>[0]) => {
      const target = [...contracts.keys()].find((address) =>
        String(input).toLowerCase().includes(address),
      )
      if (!target) throw new Error(`Unexpected verifier lookup ${String(input)}`)
      const contract = contracts.get(target)!
      const [source, name] = contract.split(':')
      return Response.json({
        address: target,
        fullyQualifiedName: contract,
        match: 'exact_match',
        name,
        transactionHash:
          target === releasedFactory.toLowerCase() || target === otherFactory.toLowerCase()
            ? releaseCreation
            : target === addresses.zoneRouter?.toLowerCase()
              ? routerCreation
              : target === nextRouter.toLowerCase()
                ? nextRouterCreation
                : target === addresses.earnContributionController?.toLowerCase()
                  ? controllerCreation
                  : target === addresses.earnMerkleRewardDistributor?.toLowerCase()
                    ? distributorCreation
                    : provisionEngine && target === addresses.engine.toLowerCase()
                      ? engineCreation
                      : creation,
        creationBytecode: { bytecode: historicalBytecode },
        sources: { [source!]: { content: `canonical:${source}` } },
      })
    }),
    pause: vi.fn(async () => undefined),
    readSource: vi.fn(
      (path: string) =>
        `canonical:${path.replace(directory + '/', '').replace(/^(earn|zone-router)\//, '')}`,
    ),
    spawn: vi.fn(() => {
      throw new Error('Unexpected verifier submission')
    }),
    compilerArguments: vi.fn(() => []),
    sourcePaths: vi.fn((_root: string, contract: string) => [contract.split(':')[0]!]),
  } satisfies Verify.VerificationDependencies
  const verifySources = (parameters: Parameters<typeof Verify.verifyDeploymentSources>[0]) =>
    verifyDeploymentSources(parameters, dependencies)
  const verifyDeploymentSources = Verify.verifyDeploymentSources
  const verifyRecordedDeploymentSources = Verify.verifyRecordedDeploymentSources
  const verifyRecordedStepCreation = Verify.verifyRecordedStepCreation
  vi.spyOn(Runtime, 'rpcClient').mockReturnValue(chain as never)
  // Binding inspection and preflight have their own tests; reconciliation and creation evidence stay real.
  vi.spyOn(Reconcile, 'preflightEarnDeployment').mockResolvedValue(undefined)
  vi.spyOn(Reconcile, 'verifyEarnDeploymentState').mockResolvedValue({})
  vi.spyOn(Inspection, 'inspectEarnDeployment').mockResolvedValue({})
  // Router code identity has its own tests; these routers run today's build.
  vi.spyOn(Provenance, 'replacedComponents').mockResolvedValue(new Set())
  vi.spyOn(Provenance, 'captureDeploymentSource').mockImplementation((options) => ({
    ...record.source,
    contractVerification: options.contractVerification,
    contracts: options.contracts ?? {},
    verifierUrl: options.contractVerification === 'verified' ? Verify.tempoVerifierUrl : null,
  }))
  const subprocess = vi.spyOn(ChildProcess, 'spawnSync').mockImplementation((command) => {
    if (command !== 'pnpm') throw new Error(`Unexpected subprocess ${command}`)
    return { status: 0, stdout: '', stderr: '' } as never
  })
  const verification = vi
    .spyOn(Verify, 'verifyDeploymentSources')
    .mockImplementation((parameters) => {
      // Verification must see durable evidence, not a repair that exists only in the private cache.
      expect(read()).toEqual(parameters.record)
      return verifySources(parameters)
    })
  vi.spyOn(Verify, 'verifyRecordedDeploymentSources').mockImplementation((parameters) =>
    verifyRecordedDeploymentSources(parameters, dependencies),
  )
  vi.spyOn(Verify, 'verifyRecordedStepCreation').mockImplementation((parameters) =>
    verifyRecordedStepCreation(parameters, dependencies),
  )
  return {
    options,
    record,
    minedTransaction,
    nextRouter,
    nextRouterCreation,
    releasedFactory,
    otherFactory,
    verifiedContracts: contracts,
    changeRouterMode() {
      const updated = {
        ...authored,
        zoneRouter: { ...authored.zoneRouter!, spenders: [address('e2')] },
      }
      profile = parseEarnDeploymentProfile(updated, {
        deployer: profile.deployer,
        factories: profile.factories,
      })
      options.profile = profile
      routerChanged = true
      writeFileSync(options.profilePath, JSON.stringify(updated))
    },
    removeBoostRewards() {
      const updated = { ...authored, boostRewards: undefined }
      profile = parseEarnDeploymentProfile(updated, {
        deployer: profile.deployer,
        factories: profile.factories,
      })
      options.profile = profile
      writeFileSync(options.profilePath, JSON.stringify(updated))
    },
    recordPath,
    read,
    creation,
    receipt,
    engineCreation,
    engineReceipt,
    chain,
    dependencies,
    verification,
    verifySources,
    assertNoBroadcast() {
      expect(
        subprocess.mock.calls.every(([command, args]) => command === 'pnpm' && args?.[2] === 'fmt'),
      ).toBe(true)
      expect(dependencies.spawn).not.toHaveBeenCalled()
    },
    cleanup() {
      vi.restoreAllMocks()
      rmSync(directory, { recursive: true, force: true })
    },
  }
}
