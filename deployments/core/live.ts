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

import { earnFeesAbi, earnVaultAbi } from '../abis/index.js'
import { redactRpcCredentials } from '../chain/rpc-credentials.js'
import { configuredRpcTransport, rpcConfiguration, sanitizedDiagnostic } from '../chain/runtime.js'
import { hostedEnvironment, hostedEnvironments, type HostedEnvironment } from '../chain/tempo.js'
import { capabilityModules } from '../modules/index.js'
import type { LiveStateCheck } from '../modules/module.js'
import {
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
  'getBlock' | 'getChainId' | 'getCode' | 'getStorageAt' | 'readContract'
>

/** One committed profile with its record, and the addresses every earlier version of it held. */
export type LiveStateProfile = {
  profile: EarnDeploymentProfile
  record: EarnDeploymentRecord
  earlier: readonly Readonly<Record<string, Address>>[]
}

const erc1967ImplementationSlot =
  '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc' as const

/** Runs one check, turning a failed read into a failed check rather than an aborted run. */
async function check(
  subject: string,
  property: string,
  read: () => Promise<readonly string[]>,
): Promise<LiveStateCheck> {
  try {
    const problems = await read()
    return problems.length === 0
      ? { subject, check: property, ok: true }
      : { subject, check: property, ok: false, detail: problems.join('; ') }
  } catch (error) {
    return {
      subject,
      check: property,
      ok: false,
      detail: `read failed: ${redactRpcCredentials(sanitizedDiagnostic(error), '', process.env)}`,
    }
  }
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
        return hash === record.target.genesisHash ? [] : [`genesis ${hash}`]
      }),
    ),
  ]
}

/**
 * The EarnVault's accounting invariants: its EarnShare supply converts exactly to its engine
 * shares, it holds no asset, and it and its EarnFees each hold one of the EarnShare units the
 * vault locks out of its active supply, EarnFees on top of every recorded claim. An
 * implementation from before the locked units locks none, and then each holds none.
 */
export function vaultChecks(client: LiveStateClient, id: string, record: EarnDeploymentRecord) {
  const { earnVault, earnFees, earnShare, asset } = record.addresses
  if (!earnVault || !earnFees || !earnShare || !asset) return []
  const subject = `${id} earnVault ${earnVault}`
  const balance = (token: Address, account: Address) =>
    client.readContract({
      address: token,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [account],
    })
  // Each of the vault and EarnFees holds half of what the vault locks: one unit each, or none.
  const residue = (async () => {
    const [supply, active] = await Promise.all([
      client.readContract({ address: earnShare, abi: erc20Abi, functionName: 'totalSupply' }),
      client.readContract({
        address: earnVault,
        abi: earnVaultAbi,
        functionName: 'totalEarnShares',
      }),
    ])
    return supply - active
  })()
  return [
    check(subject, 'isAccountingAligned()', async () =>
      (await client.readContract({
        address: earnVault,
        abi: earnVaultAbi,
        functionName: 'isAccountingAligned',
      }))
        ? []
        : ['not aligned'],
    ),
    check(subject, 'locks 2 EarnShare out of its active supply, or none', async () => {
      const locked = await residue
      return locked === 2n || locked === 0n ? [] : [`locks ${locked}`]
    }),
    check(subject, 'holds no asset', async () => {
      const held = await balance(asset, earnVault)
      return held === 0n ? [] : [`holds ${held}`]
    }),
    check(subject, 'holds exactly its locked EarnShare unit', async () => {
      const [held, locked] = await Promise.all([balance(earnShare, earnVault), residue])
      return held === locked / 2n ? [] : [`holds ${held}, locked supply ${locked}`]
    }),
    check(
      `${id} earnFees ${earnFees}`,
      'holds totalClaimableEarnShares() + its locked EarnShare unit',
      async () => {
        const [held, claimable, locked] = await Promise.all([
          balance(earnShare, earnFees),
          client.readContract({
            address: earnFees,
            abi: earnFeesAbi,
            functionName: 'totalClaimableEarnShares',
          }),
          residue,
        ])
        return held === claimable + locked / 2n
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
      ...vaultChecks(client, profile.id, record),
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
 * The addresses each committed version of a record held, newest first, read from git history. A
 * shallow clone lacks the routers earlier deployments replaced, so it is refused.
 */
export function earlierRecordAddresses(
  recordPath: string,
  git: (args: readonly string[], cwd: string) => string = runGit,
) {
  const cwd = dirname(recordPath)
  if (git(['rev-parse', '--is-shallow-repository'], cwd).trim() === 'true')
    throw new Error(
      'The live-state check reads earlier deployment records from git history; fetch the full history (git fetch --unshallow)',
    )
  const top = git(['rev-parse', '--show-toplevel'], cwd).trim()
  const path = relative(top, recordPath)
  const commits = git(['log', '--format=%H', '--', path], top).split('\n').filter(Boolean)
  return commits.flatMap((commit) => {
    let document: unknown
    try {
      document = JSON.parse(git(['show', `${commit}:${path}`], top))
    } catch {
      // A commit that deleted the record holds no version of it.
      return []
    }
    const addresses = (document as { addresses?: unknown } | null)?.addresses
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
  return readdirSync(directory, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => resolve(directory, entry.name, 'profile.json'))
    .filter((path) => existsSync(path) && existsSync(profileDeploymentPath(path)))
    .sort()
    .map((path) => loadBundle(path, trustedIdentities))
    .filter(({ profile }) => hostedEnvironment(profile.chainId)?.id === network.id)
    .map(({ profile, record, recordPath }) => ({
      profile,
      record,
      earlier: earlierRecordAddresses(recordPath),
    }))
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
    const rpc = rpcConfiguration('TEMPO', process.env, network.rpcUrl)
    const client = createPublicClient({ transport: configuredRpcTransport(rpc) })
    const checks = await runLiveState({
      client,
      network,
      profiles: loadLiveStateProfiles(directory, network, trusted),
      compile,
    })
    const summary = liveStateSummary(network.id, checks)
    console.log(summary)
    if (values.summary) appendFileSync(values.summary, `${summary}\n`)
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
