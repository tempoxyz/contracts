#!/usr/bin/env node
import { execFileSync } from 'node:child_process'
import { appendFileSync, existsSync, readdirSync } from 'node:fs'
import { dirname, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'

import {
  createPublicClient,
  erc20Abi,
  getAddress,
  isAddress,
  keccak256,
  type Address,
  type Hex,
  type PublicClient,
} from 'viem'

import { Addresses } from 'viem/tempo'

import { earnFeesAbi, earnVaultAbi } from '../abis/index.js'
import { redactRpcCredentials } from '../chain/rpc-credentials.js'
import { configuredRpcTransport, rpcConfiguration, sanitizedDiagnostic } from '../chain/runtime.js'
import { hostedEnvironment, hostedEnvironments, type HostedEnvironment } from '../chain/tempo.js'
import { capabilityModules } from '../modules/index.js'
import { liveStateCheck, type LiveStateCheck } from '../modules/module.js'
import {
  loadEarnProfile,
  loadEarnProfileBundle,
  loadReviewedDeploymentIdentity,
  profileDeploymentPath,
} from './bundle.js'
import { compiledRuntimeCode } from './deploy.js'
import { networkReleaseKinds, planRelease } from './release.js'
import {
  assertConsistentImmutableReferences,
  networkReleases,
  readEarnFactory,
  runtimeCodeIdentity,
  type CompiledRuntimeCode,
  type ReviewedDeploymentIdentity,
} from './releases.js'
import { runtimeCodeAddressKeysFor, type EarnDeploymentRecord } from './record.js'
import type { EarnDeploymentProfile } from './profile.js'

/**
 * The live-state check (`pnpm live-state`): read-only calls that confirm what each hosted network
 * runs still matches this checkout's records. It sends no transaction and holds no key.
 */

export type LiveStateClient = Pick<
  PublicClient,
  'getBlock' | 'getBlockNumber' | 'getChainId' | 'getCode' | 'getStorageAt' | 'readContract'
>

/** One committed profile with its record, and the addresses every earlier version of it held. */
export type LiveStateProfile = {
  profile: EarnDeploymentProfile
  record: EarnDeploymentRecord
  earlier: readonly Readonly<Record<string, Address>>[]
}

const erc1967ImplementationSlot =
  '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc' as const

/** EIP-1167 minimal proxy runtime, capturing the implementation it delegates to. */
const minimalProxy = /^0x363d3d373d3d3d363d73([0-9a-f]{40})5af43d82803e903d91602b57fd5bf3$/

const check = liveStateCheck

/** Reports a value without judging it; only a failed read fails. */
async function report(subject: string, property: string, read: () => Promise<string>) {
  let detail: string | undefined
  const result = await check(subject, property, async () => {
    detail = await read()
    return []
  })
  return result.ok ? { ...result, detail } : result
}

/** The RPC serves the network, and its genesis is the one each record was deployed on. */
export function chainChecks(
  client: LiveStateClient,
  network: HostedEnvironment,
  profiles: readonly LiveStateProfile[],
): Promise<LiveStateCheck>[] {
  return [
    check(network.id, `RPC serves chain ${network.chainId}`, async () => {
      const chainId = await client.getChainId()
      return chainId === network.chainId ? [] : [`chain ${chainId}`]
    }),
    ...profiles.map(({ profile, record }) =>
      check(profile.id, 'the chain has the recorded genesis', async () => {
        const { hash } = await client.getBlock({ blockNumber: 0n })
        return hash?.toLowerCase() === record.target.genesisHash.toLowerCase()
          ? []
          : [`genesis ${hash}`]
      }),
    ),
  ]
}

/**
 * The EarnVault's accounting invariants, all read at `blockNumber`: its EarnShare supply converts
 * exactly to its engine shares, and it and its EarnFees each hold at least one of the EarnShare
 * units the vault locks out of its active supply, EarnFees on top of every recorded claim. Anyone
 * can send either more, which neither can move out, so only these lower bounds are checked, and
 * the asset the vault holds (its gas residue, or a transfer) is reported. An implementation from
 * before the locked units locks none.
 */
export function vaultChecks(
  client: LiveStateClient,
  id: string,
  record: EarnDeploymentRecord,
  blockNumber: bigint,
) {
  const { earnVault, earnFees, earnShare, asset } = record.addresses
  if (!earnVault || !earnFees || !earnShare || !asset) return []
  const subject = `${id} earnVault ${earnVault}`
  const balance = (token: Address, account: Address) =>
    client.readContract({
      address: token,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [account],
      blockNumber,
    })
  // Each of the vault and EarnFees holds half of what the vault locks: one unit each, or none.
  const residue = (async () => {
    const [supply, active] = await Promise.all([
      client.readContract({
        address: earnShare,
        abi: erc20Abi,
        functionName: 'totalSupply',
        blockNumber,
      }),
      client.readContract({
        address: earnVault,
        abi: earnVaultAbi,
        functionName: 'totalEarnShares',
        blockNumber,
      }),
    ])
    return supply - active
  })()
  // Settled by each check that awaits it, so a failed read never goes unhandled.
  residue.catch(() => undefined)
  return [
    check(subject, 'isAccountingAligned()', async () =>
      (await client.readContract({
        address: earnVault,
        abi: earnVaultAbi,
        functionName: 'isAccountingAligned',
        blockNumber,
      }))
        ? []
        : ['not aligned'],
    ),
    check(subject, 'locks 2 EarnShare out of its active supply, or none', async () => {
      const locked = await residue
      return locked === 2n || locked === 0n ? [] : [`locks ${locked}`]
    }),
    report(subject, 'asset held (reported only)', async () => `${await balance(asset, earnVault)}`),
    check(subject, 'holds at least its locked EarnShare unit', async () => {
      const [held, locked] = await Promise.all([balance(earnShare, earnVault), residue])
      return held >= locked / 2n ? [] : [`holds ${held}, locked supply ${locked}`]
    }),
    check(
      `${id} earnFees ${earnFees}`,
      'holds at least totalClaimableEarnShares() + its locked EarnShare unit',
      async () => {
        const [held, claimable, locked] = await Promise.all([
          balance(earnShare, earnFees),
          client.readContract({
            address: earnFees,
            abi: earnFeesAbi,
            functionName: 'totalClaimableEarnShares',
            blockNumber,
          }),
          residue,
        ])
        return held >= claimable + locked / 2n
          ? []
          : [`holds ${held}, claimable ${claimable}, locked supply ${locked}`]
      },
    ),
  ]
}

/**
 * Every recorded contract still runs the exact runtime its record hashed, and each recorded proxy
 * still points at its recorded implementation, which still runs its recorded code.
 */
export function recordRuntimeChecks(
  client: LiveStateClient,
  id: string,
  record: EarnDeploymentRecord,
) {
  const codeHash = async (address: Address) => {
    const code = await client.getCode({ address })
    return code && code !== '0x' ? keccak256(code) : undefined
  }
  const matches = (actual: Hex | undefined, expected: Hex) =>
    actual === undefined
      ? ['no runtime code']
      : actual.toLowerCase() === expected.toLowerCase()
        ? []
        : [`runtime hash ${actual}`]
  return [
    ...runtimeCodeAddressKeysFor(record.addresses).map((key) => {
      const address = record.addresses[key]!
      const expected = record.runtimeCodeHashes[key]
      return check(`${id} ${key} ${address}`, 'runs its recorded runtime', async () =>
        expected ? matches(await codeHash(address), expected) : ['the record has no runtime hash'],
      )
    }),
    ...Object.entries(record.source.contracts).flatMap(([key, source]) => {
      if (!source || !('implementation' in source)) return []
      const proxy = record.addresses[key as keyof typeof record.addresses]
      const subject = `${id} ${key} ${proxy ?? ''}`.trimEnd()
      return [
        ...(source.kind === 'erc1967-proxy' && proxy
          ? [
              check(subject, `points at implementation ${source.implementation}`, async () => {
                const slot = await client.getStorageAt({
                  address: proxy,
                  slot: erc1967ImplementationSlot,
                })
                const implementation = slot ? getAddress(`0x${slot.slice(-40)}`) : undefined
                return implementation === getAddress(source.implementation)
                  ? []
                  : [`points at ${implementation ?? 'nothing'}`]
              }),
            ]
          : []),
        ...(source.kind === 'minimal-proxy' && proxy
          ? [
              check(subject, `delegates to implementation ${source.implementation}`, async () => {
                const code = (await client.getCode({ address: proxy }))?.toLowerCase() ?? '0x'
                const implementation = minimalProxy.exec(code)?.[1]
                return implementation &&
                  getAddress(`0x${implementation}`) === getAddress(source.implementation)
                  ? []
                  : [`runtime ${code === '0x' ? 'missing' : 'is not an EIP-1167 clone of it'}`]
              }),
            ]
          : []),
        check(subject, `implementation ${source.implementation} runs its recorded code`, async () =>
          matches(await codeHash(source.implementation), source.implementationCodeHash),
        ),
      ]
    }),
  ]
}

/**
 * Every shared contract in the network's release registry runs this checkout's build of it,
 * compared as release deploys compare them: immutable slots zeroed, after checking each immutable's
 * copies agree, and compiler metadata removed.
 */
export async function releaseRuntimeChecks(
  client: LiveStateClient,
  network: HostedEnvironment,
  compile: (contract: string) => CompiledRuntimeCode,
) {
  const registry = networkReleases(network.id)
  const checks: Promise<LiveStateCheck>[] = []
  const compare = (name: string, contract: string, address: Address) =>
    check(`${network.id} release ${name} ${address}`, "runs this checkout's build", async () => {
      const code = await client.getCode({ address })
      if (!code || code === '0x') return ['no runtime code']
      const expected = compile(contract)
      assertConsistentImmutableReferences(code, expected.referenceGroups)
      return runtimeCodeIdentity(code, expected.references) ===
        runtimeCodeIdentity(expected.bytecode, expected.references)
        ? []
        : ['runtime differs apart from immutables and metadata']
    })
  for (const kind of networkReleaseKinds(network.id)) {
    const plan = planRelease(kind, network.chainId)
    const address = registry[plan.registryKey]
    if (!address) continue
    const released = plan.contracts.at(-1)!
    checks.push(compare(released.name, released.contract, address))
    // The core release's implementations are found through the EarnFactory bound to them.
    if (kind === 'core') {
      const implementations = await readEarnFactory(client, address).catch(() => undefined)
      checks.push(
        check(
          `${network.id} release ${released.name} ${address}`,
          `uses TIP-20 factory ${getAddress(Addresses.tip20Factory)}`,
          async () => {
            const { tip20Factory } = await readEarnFactory(client, address)
            return tip20Factory === getAddress(Addresses.tip20Factory)
              ? []
              : [`uses ${tip20Factory}`]
          },
        ),
      )
      const at: Readonly<Record<string, Address | undefined>> = {
        EarnVault: implementations?.earnVaultImplementation,
        EarnFees: implementations?.earnFeesImplementation,
      }
      for (const contract of plan.contracts.slice(0, -1)) {
        const implementation = at[contract.name]
        checks.push(
          implementation
            ? compare(contract.name, contract.contract, implementation)
            : check(`${network.id} release ${contract.name}`, 'EarnFactory names it', async () => [
                'unreadable',
              ]),
        )
      }
    }
  }
  return checks
}

/** Every check of one network: its RPC, its release registry, and each of its recorded profiles. */
export async function runLiveState(options: {
  client: LiveStateClient
  network: HostedEnvironment
  profiles: readonly LiveStateProfile[]
  compile: (contract: string) => CompiledRuntimeCode
}) {
  const { client, network, profiles } = options
  // Vault checks compare several reads, so all of them read one block.
  const blockNumber = await client.getBlockNumber()
  const current = new Set(
    profiles.flatMap(({ record }) =>
      Object.values(record.addresses).flatMap((address) => (address ? [getAddress(address)] : [])),
    ),
  )
  const checks = [
    ...chainChecks(client, network, profiles),
    ...(await releaseRuntimeChecks(client, network, options.compile)),
    ...profiles.flatMap(({ profile, record }) => [
      ...recordRuntimeChecks(client, profile.id, record),
      ...vaultChecks(client, profile.id, record, blockNumber),
    ]),
  ]
  const capabilities = profiles.flatMap(({ profile, record, earlier }) =>
    capabilityModules.flatMap((module) =>
      module.liveState
        ? [
            module
              .liveState(client, { profile, addresses: record.addresses, earlier, current })
              .catch(async (error: unknown) => [
                await check(profile.id, 'capability live-state checks read', () =>
                  Promise.reject(error),
                ),
              ]),
          ]
        : [],
    ),
  )
  return [...(await Promise.all(checks)), ...(await Promise.all(capabilities)).flat()]
}

/**
 * The addresses each committed version of a record held on the record's own chain and genesis,
 * newest first, read from git history across renames. A shallow clone lacks the routers earlier
 * deployments replaced, so it is refused, and a version git cannot read fails the run.
 */
export function earlierRecordAddresses(
  recordPath: string,
  target: Pick<EarnDeploymentRecord['target'], 'chainId' | 'genesisHash'>,
  git: (args: readonly string[], cwd: string) => string = runGit,
) {
  const cwd = dirname(recordPath)
  if (git(['rev-parse', '--is-shallow-repository'], cwd).trim() === 'true')
    throw new Error(
      'The live-state check reads earlier deployment records from git history; fetch the full history (git fetch --unshallow)',
    )
  const top = git(['rev-parse', '--show-toplevel'], cwd).trim()
  // Each commit that added or changed the record, with the path it had there.
  const versions = git(
    [
      'log',
      '--follow',
      '--diff-filter=d',
      '--format=%x00%H',
      '--name-only',
      '--',
      relative(top, recordPath),
    ],
    top,
  )
    .split('\0')
    .flatMap((entry) => {
      const [commit, path] = entry.split('\n').filter(Boolean)
      return commit && path ? [{ commit, path }] : []
    })
  return versions.flatMap(({ commit, path }) => {
    const text = git(['show', `${commit}:${path}`], top)
    let document: unknown
    try {
      document = JSON.parse(text)
    } catch {
      // A committed version that is not JSON names no address.
      return []
    }
    const version = document as {
      addresses?: unknown
      target?: { chainId?: unknown; genesisHash?: unknown }
    } | null
    if (
      version?.target?.chainId !== target.chainId ||
      typeof version.target.genesisHash !== 'string' ||
      version.target.genesisHash.toLowerCase() !== target.genesisHash.toLowerCase()
    )
      return []
    const { addresses } = version
    if (typeof addresses !== 'object' || addresses === null) return []
    return [
      Object.fromEntries(
        Object.entries(addresses).flatMap(([key, value]) =>
          typeof value === 'string' && isAddress(value) ? [[key, getAddress(value)]] : [],
        ),
      ) as Record<string, Address>,
    ]
  })
}

function runGit(args: readonly string[], cwd: string) {
  return execFileSync('git', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
}

/** Loads every recorded profile in `directory` on `network`, with its earlier record versions. */
export function loadLiveStateProfiles(
  directory: string,
  network: HostedEnvironment,
  trustedIdentities: readonly ReviewedDeploymentIdentity[] = [],
): LiveStateProfile[] {
  return (
    readdirSync(directory, { withFileTypes: true })
      .filter((entry) => entry.isDirectory())
      .map((entry) => resolve(directory, entry.name, 'profile.json'))
      .filter((path) => existsSync(path) && existsSync(profileDeploymentPath(path)))
      .sort()
      // Another network's profile never stops this network's checks.
      .filter((path) => hostedEnvironment(loadEarnProfile(path).chainId)?.id === network.id)
      .map((path) => loadBundle(path, trustedIdentities))
      .map(({ profile, record, recordPath }) => ({
        profile,
        record,
        earlier: earlierRecordAddresses(recordPath, record.target),
      }))
  )
}

function loadBundle(path: string, trustedIdentities: readonly ReviewedDeploymentIdentity[]) {
  try {
    return loadEarnProfileBundle(path)
  } catch (error) {
    for (const identity of trustedIdentities) {
      try {
        return loadEarnProfileBundle(path, identity)
      } catch {
        // Another explicitly trusted identity may belong to this profile.
      }
    }
    throw error
  }
}

/** A Markdown report of one network's checks, failures first. */
export function liveStateSummary(network: string, checks: readonly LiveStateCheck[]) {
  const failed = checks.filter(({ ok }) => !ok)
  const cell = (text: string) => text.replace(/\|/g, '\\|').replace(/[\r\n]+/g, ' ')
  return [
    `## Live state · ${network}`,
    '',
    `${checks.length} checks: ${checks.length - failed.length} passed, ${failed.length} failed`,
    '',
    '| Status | Subject | Check | Detail |',
    '| --- | --- | --- | --- |',
    ...[...failed, ...checks.filter(({ ok }) => ok)].map(
      ({ ok, subject, check: property, detail }) =>
        `| ${ok ? 'PASS' : 'FAIL'} | ${cell(subject)} | ${cell(property)} | ${cell(detail ?? '')} |`,
    ),
    '',
  ].join('\n')
}

/**
 * The RPC one network is read through: `TEMPO_RPC_URL` with its credentials when set, else the
 * network's public RPC, which never receives those credentials.
 */
export function networkRpc(
  environment: Readonly<Record<string, string | undefined>>,
  network: Pick<HostedEnvironment, 'rpcUrl'>,
) {
  return environment.TEMPO_RPC_URL
    ? rpcConfiguration('TEMPO', environment)
    : rpcConfiguration('TEMPO', {}, network.rpcUrl)
}

const usage =
  'Usage: pnpm live-state [--network <id>]... [--profiles <directory>] [--trusted-identity <path>]... [--summary <file>]'

/**
 * CLI boundary. Reads each network through its public RPC, or `TEMPO_RPC_URL` (with the optional
 * `TEMPO_RPC_USERNAME` and `TEMPO_RPC_PASSWORD`) when one network is selected. Exits 1 when any
 * check fails.
 */
export async function main(
  argv: string[] = process.argv.slice(2),
  root = resolve(fileURLToPath(new URL('../..', import.meta.url))),
) {
  const { values } = parseArgs({
    args: argv.filter((argument) => argument !== '--'),
    options: {
      network: { type: 'string', multiple: true },
      profiles: { type: 'string' },
      'trusted-identity': { type: 'string', multiple: true },
      summary: { type: 'string' },
      help: { type: 'boolean', short: 'h' },
    },
    strict: true,
  })
  if (values.help) {
    console.log(usage)
    return
  }
  for (const [flag, value] of Object.entries(values))
    if (value === '' || (Array.isArray(value) && value.includes('')))
      throw new Error(`--${flag} requires a value`)
  const ids = values.network ?? Object.keys(hostedEnvironments)
  const networks = ids.map((id) => {
    if (!Object.hasOwn(hostedEnvironments, id))
      throw new Error(`--network must be one of ${Object.keys(hostedEnvironments).join(', ')}`)
    return hostedEnvironments[id as keyof typeof hostedEnvironments]
  })
  if (process.env.TEMPO_RPC_URL && networks.length !== 1)
    throw new Error('TEMPO_RPC_URL serves one network; select it with --network')
  const cwd = process.env.INIT_CWD ?? process.cwd()
  const directory = values.profiles ? resolve(cwd, values.profiles) : resolve(root, 'profiles')
  const summaryPath = values.summary && resolve(cwd, values.summary)
  const trusted = (values['trusted-identity'] ?? []).map((path) =>
    loadReviewedDeploymentIdentity(resolve(cwd, path)),
  )
  const compiled = new Map<string, CompiledRuntimeCode>()
  const compile = (contract: string) => {
    let code = compiled.get(contract)
    if (!code) compiled.set(contract, (code = compiledRuntimeCode(root, contract, process.env)))
    return code
  }
  let failed = 0
  for (const network of networks) {
    const rpc = networkRpc(process.env, network)
    const client = createPublicClient({ transport: configuredRpcTransport(rpc), ccipRead: false })
    const checks = await runLiveState({
      client,
      network,
      profiles: loadLiveStateProfiles(directory, network, trusted),
      compile,
    })
    const summary = liveStateSummary(network.id, checks)
    console.log(summary)
    if (summaryPath) appendFileSync(summaryPath, `${summary}\n`)
    failed += checks.filter(({ ok }) => !ok).length
  }
  if (failed > 0) {
    console.error(`${failed} live-state check(s) failed`)
    process.exitCode = 1
  }
}

if (resolve(process.argv[1] ?? '') === fileURLToPath(import.meta.url)) {
  try {
    await main()
  } catch (error) {
    // Print only the message, without configured RPC URLs or credentials: RPC errors carry them.
    console.error(redactRpcCredentials(sanitizedDiagnostic(error), '', process.env))
    process.exitCode = 1
  }
}
