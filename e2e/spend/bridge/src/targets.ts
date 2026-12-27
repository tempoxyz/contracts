// Where the Zone E2E runs. Each target prepares an L1, a Zone and a deployed card program, then
// hands the same flow in run.ts the clients and accounts it needs.
//
// - local: a disposable L1 and Zone in Docker (network.ts). The run deploys a fresh program and,
//   as the Zone's admin, enables pathUSD, registers the program's ZoneRouter as a gateway and admits
//   its accounts, then runs the deployment preflight against it.
// - moderato: Tempo's testnet L1 and its hosted Zone 3, reached through Tempo API. The card program and
//   its Spend router are the e2e-moderato profile's (pnpm earn deploy), read from its deployment record;
//   targets/moderato.json holds the program's settlement, program wallet and refund recipient, and
//   the every-op ZoneRouter and SendSpender the router flows use (ZoneE2ERouter.s.sol). A run
//   changes the Zone's Portal only with `--admit`: otherwise, when the router, cardholder, program wallet or refund recipient
//   lacks the role the Portal's current mode requires, or the router still holds the role of the previous
//   mode, the private steps report BLOCKED with the call the Zone administrator must make.
import { setupCards } from './endpoints.js'
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { resolve } from 'node:path'
import {
  concat,
  decodeFunctionResult,
  encodeFunctionData,
  getAddress,
  http,
  keccak256,
  pad,
  parseAbi,
  zeroAddress,
  type Account as ViemAccount,
  type Address,
  type Hex,
  type Transport,
} from 'viem'
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from 'viem/accounts'
import { sendSpenderAbi, zoneRouterAbi, zoneRouterFactoryAbi } from '@tempoxyz/contracts/abis'
import {
  guardedTransactionRequest,
  loadEarnProfileBundle,
  rpcTransport,
  zoneTransport,
} from '@tempoxyz/contracts/deployments/node'
import { createClient as createTempoClient, Store, http as zoneHttp } from 'viem/tempo'
import { tempoModerato } from 'viem/tempo/chains'

import { Deployment as Localnet } from 'localnet'
import { loadProfile } from '../../../harness/profile.js'
import * as Network from './network.js'
import * as Safety from './targets-safety.js'
import * as Provenance from './targets-provenance.js'

/** The Bridge integration's Foundry project: Forge runs, artifacts and reports live here. */
export const root = resolve(new URL('.', import.meta.url).pathname, '../../../..')
const e2eRoot = resolve(new URL('.', import.meta.url).pathname, '..')

export const portalAbi = parseAbi([
  'function setGateway(address account, bool allowed)',
  'function setAllowedAccount(address account, bool allowed)',
  'function isAccessEnforced() view returns (bool)',
  'function isGatewayOpen() view returns (bool)',
  'function isTokenEnabled(address token) view returns (bool)',
  'function areDepositsActive(address token) view returns (bool)',
  'function hasRole(address account, uint8 role) view returns (bool)',
  'function enableToken(address token)',
  'function calculateDepositFee() view returns (uint128)',
  'function calculateBouncebackFee() view returns (uint128)',
])
const portalAdminAbi = parseAbi(['function admin() view returns (address)'])
const zoneFactoryAbi = parseAbi([
  'struct ZoneInfo { uint32 zoneId; address portal; bool accessMode; bool gatewayMode; address admin; address[] sequencers; uint8 threshold; address verifier; string rpcUrl; }',
  'function zones(uint32 id) view returns (ZoneInfo)',
  'function isZonePortal(address portal) view returns (bool)',
])
/** Portal roles, as `ZonePortal.Role` numbers them. */
const ROLE = { account: 2, callbackGateway: 3 } as const

export type Program = {
  factory: Address
  clone: Address
  /**
   * The card program's CardSpender: takes public spends (`spend`) and, as the router's spender,
   * private ones (`spendFrom`), and pays both through the clone's "TS" handler.
   */
  program: Address
  /** The program's BridgeProvider: the CardSpender's provider over the clone. */
  provider: Address
  /** The CardFactory that deployed `program` at its CREATE2 address for `spenderId`. */
  cardFactory: Address
  /** The factory-deployed ZoneRouter in Spend mode that lists `program`: the Zone's gateway. */
  router: Address
  /** The ZoneRouterFactory that deployed `router`. */
  routerFactory: Address
  spenderId: Hex
  settlement: Address
  /** The program destination that pays private refunds, when the record has one. */
  programWallet?: Address
}

export type Prepared = {
  endpoints?: Awaited<ReturnType<typeof setupCards>>
  name: 'local' | 'moderato'
  l1: { chainId: number; rpcUrl: string; tracesCalls: boolean; blockTime?: string }
  zone: { id: number; chainId: number; portal: Address; batchIntervalBlocks?: number }
  program: Program
  cardholder: PrivateKeyAccount
  /** The admitted, customer-controlled Tempo account that receives returns the Zone rejects. */
  refundRecipient: Address
  /** Its key, only where the run owns it (local). */
  recovery?: PrivateKeyAccount
  /** Starts another Zone on this L1, for the same cardholder and program (local, with endpoints). */
  openZone?(): Promise<Prepared>
  /** Steps that only run where the Zone is disposable. */
  disposable: boolean
  /** A Tempo Earn vault the program allows and whose EarnShare the Zone has enabled, if any. */
  earn?: EarnTarget
  /** A ZoneRouter with every op over that vault, and the pool and Zone admin keys where the run owns them. */
  routerFlows?: RouterFlowsTarget
  /** Why the private steps cannot run on this Zone, each with the fix; empty when they can. */
  blocked: string[]
  l1Public: PublicClient
  l1Wallet(account: ViemAccount): WalletClient
  /** A Zone client acting as `account`. `receipts` asks for one whose receipts keep every event. */
  zoneClient(account: ViemAccount, receipts?: boolean): Promise<WalletClient>
  close(): Promise<void>
}

/** A deployed Tempo Earn vault a Zone spend can redeem from. */
export type EarnTarget = {
  vault: Address
  /** The vault's asset: what a spend from Earn settles in. */
  asset: Address
  earnShare: Address
  /** Anyone can call its `fund(token, receiver, amount)` for the asset. */
  funder: Address
}

/** The private stablecoin the router flows convert into the vault asset through the pool (step 19). */
export const routerFlowsDeposit = 100_000_000n

/**
 * A ZoneRouter with Earn deposit and redeem of a private stablecoin that converts to the vault asset at
 * par through a DirectPropAMM pool, and Spend through the program's CardSpender and a SendSpender.
 */
export type RouterFlowsTarget = {
  router: Address
  sendSpender: Address
  /** The private stablecoin: the pool's other token, enabled on the Zone. */
  privateAsset: Address
  pool: Address
  /** The keys that administer the pool and Zone, only where the run may change them (local). */
  admin?: RouterFlowsAdmin
}

/** Keys for the router flows that refund, pause the pool or close the Zone's Portal. */
export type RouterFlowsAdmin = {
  /** The pool's owner, which pauses it and admits takers. */
  poolOwner: PrivateKeyAccount
  zoneAdmin: PrivateKeyAccount
  /** The program destination that deposits refunds into the Zone. */
  programWallet: PrivateKeyAccount
}

/** A Tempo chain: an L1, or a Zone with its parent L1 as `sourceId`. */
type TempoChain = ReturnType<typeof Network.chain>
const publicClient = (chain: TempoChain, transport: Transport) =>
  createTempoClient({ chain, transport })
const walletClient = (chain: TempoChain, transport: Transport, account: ViemAccount) =>
  createTempoClient({ account, chain, transport })

function zoneChain(
  chainId: number,
  rpcUrl: string,
  name: string,
  parentChainId: number,
): TempoChain {
  return { ...Network.chain(chainId, rpcUrl, name), sourceId: parentChainId }
}
export type PublicClient = ReturnType<typeof publicClient>
export type WalletClient = ReturnType<typeof walletClient>

type Step = (n: number, text: string) => void

/** Reads `e2e/spend/bridge/.env.<target>` beneath the process environment, which wins. */
export function loadEnv(target: string) {
  const file = resolve(e2eRoot, `.env.${target}`)
  const values: Record<string, string | undefined> = {}
  if (existsSync(file)) {
    for (const line of readFileSync(file, 'utf8').split('\n')) {
      const match = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/)
      if (match) values[match[1]!] = match[2]!.replace(/^['"]|['"]$/g, '')
    }
  }
  return { ...values, ...process.env } as Record<string, string | undefined>
}

function required(env: Record<string, string | undefined>, name: string, target: string): string {
  const value = env[name]?.trim()
  if (!value)
    throw new Error(
      `${name} is required for the ${target} target: set it in e2e/spend/bridge/.env.${target} or the environment`,
    )
  return value
}

/** The child receives process plumbing and only this script's explicit inputs. */
export function forgeEnv(inputs: Record<string, string> = {}) {
  // The spend profile runs Forge on Tempo's real precompiles; an input FOUNDRY_HARDFORK still wins.
  return Safety.childEnvironment({ FOUNDRY_PROFILE: 'spend', ...inputs })
}

function deployProgram(
  rpcUrl: string,
  env: { deployerPk: Hex; settlement: Address; programWallet: Address; zoneId: number },
) {
  return Safety.withReport(root, (out) => {
    execFileSync(
      'forge',
      [
        'script',
        'script/spend/bridge/ZoneE2EDeploy.s.sol',
        '--rpc-url',
        rpcUrl,
        '--broadcast',
        '--slow',
        '--gas-estimate-multiplier',
        '105',
      ],
      {
        cwd: root,
        stdio: 'ignore',
        env: forgeEnv({
          DEPLOYER_PK: env.deployerPk,
          SETTLEMENT: env.settlement,
          PROGRAM_WALLET: env.programWallet,
          ZONE_ID: String(env.zoneId),
          OUT: out,
        }),
      },
    )
    return Safety.readReport(out) as Omit<Program, 'settlement'> & { zoneToken: Address }
  })
}

/** A program's CardSpender (with its BridgeProvider and CardFactory) and its Spend router. */
type RouterDeployment = Pick<
  Program,
  'program' | 'provider' | 'cardFactory' | 'router' | 'routerFactory'
>

/** The L1's active hardfork as forge names it, which forge needs to run the Zone factory. */
async function hardfork(l1Public: PublicClient) {
  const schedule = (await l1Public.request({ method: 'tempo_forkSchedule' } as never)) as {
    active: string
  }
  return `tempo:${schedule.active}`
}

/**
 * Runs script/spend/bridge/deploy/Preflight.s.sol for `program` and returns its report lines. It fails when any
 * line is `todo`, so the private steps start only from a program the preflight accepts.
 */
async function preflight(
  l1Public: PublicClient,
  rpcUrl: string,
  inputs: {
    program: Program & { programWallet: Address }
    token: Address
    zoneId: number
    refundRecipient: Address
  },
) {
  const { program } = inputs
  let output: string
  try {
    output = execFileSync(
      'forge',
      ['script', 'script/spend/bridge/deploy/Preflight.s.sol', '--rpc-url', rpcUrl],
      {
        cwd: root,
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'pipe'],
        env: forgeEnv({
          FOUNDRY_HARDFORK: await hardfork(l1Public),
          FACTORY: program.factory,
          SPENDER_ID: program.spenderId,
          SETTLEMENT: program.settlement,
          TOKEN: inputs.token,
          ZONE_ID: String(inputs.zoneId),
          ROUTER_FACTORY: program.routerFactory,
          ROUTER: program.router,
          REFUND_RECIPIENT: inputs.refundRecipient,
          PROGRAM_WALLET: program.programWallet,
        }),
      },
    )
  } catch (error) {
    const failed = error as { stdout?: string; stderr?: string }
    throw new Error(`Preflight failed:\n${failed.stdout ?? ''}${failed.stderr ?? ''}`)
  }
  const lines = output
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => /^(ok|todo) {2}/.test(line))
  const todo = lines.filter((line) => line.startsWith('todo'))
  if (lines.length === 0 || todo.length > 0) {
    throw new Error(
      `Preflight reports ${todo.length} todo (of ${lines.length} checks):\n${todo.join('\n') || output}`,
    )
  }
  return lines
}

// ---------------------------------------------------------------------------------------------
// local
// ---------------------------------------------------------------------------------------------

/**
 * The Earn stack the local target deploys with `earn`: Tempo Earn's e2e-moderato profile, the one
 * the moderato target spends from, localized to the disposable L1 and Zone.
 */
const localEarnProfile = resolve(root, 'profiles/e2e-moderato/profile.json')

export async function local(step: Step, options: { earn?: boolean } = {}): Promise<Prepared> {
  const zoneAdminPk = generatePrivateKey()
  const deployerPk = generatePrivateKey()
  const earnDeployerPk = generatePrivateKey()
  const earnEngineOwnerPk = generatePrivateKey()
  const zoneAdmin = privateKeyToAccount(zoneAdminPk)
  const cardholder = privateKeyToAccount(generatePrivateKey())
  const recovery = privateKeyToAccount(generatePrivateKey())
  const refundRecipient = recovery.address
  const settlement = privateKeyToAccount(generatePrivateKey()).address
  const programWalletAccount = privateKeyToAccount(generatePrivateKey())
  const programWallet = programWalletAccount.address

  const l1 = await Network.startL1(zoneAdmin.address)
  let zone: Network.Zone | undefined
  try {
    step(1, `Tempo L1 at ${l1.rpcUrl} (chain ${l1.chainId})`)
    const l1Chain = Network.chain(l1.chainId, l1.rpcUrl)
    const l1Transport = http(l1.rpcUrl, { timeout: 60_000 })
    const l1Wallet = (account: ViemAccount) => walletClient(l1Chain, l1Transport, account)
    const l1Public = publicClient(l1Chain, l1Transport)
    for (const a of [
      zoneAdmin.address,
      privateKeyToAccount(deployerPk).address,
      cardholder.address,
      programWallet,
      refundRecipient,
      ...(options.earn
        ? [
            privateKeyToAccount(earnDeployerPk).address,
            privateKeyToAccount(earnEngineOwnerPk).address,
          ]
        : []),
    ]) {
      await l1Public.faucet.fundSync({ account: a, timeout: 180_000 })
    }

    const deployed = deployProgram(l1.rpcUrl, { deployerPk, settlement, programWallet, zoneId: 1 })
    const program = { ...deployed, settlement, programWallet }
    step(
      2,
      `Bridge program (clone ${program.clone}) and CardSpender (${program.program}) deployed on L1`,
    )

    zone = await Network.startZone({
      l1,
      initialToken: deployed.zoneToken,
      privateKey: zoneAdminPk,
    })
    await deploySpendRouter(l1Public, l1Wallet(privateKeyToAccount(deployerPk)), {
      routerFactory: program.routerFactory,
      program: program.program,
      router: program.router,
      zoneId: 1,
    })
    step(3, `Tempo Zone 1 at ${zone.publicRpcUrl}, portal ${zone.portal}`)

    const admin = l1Wallet(zoneAdmin)
    const read = <T>(functionName: 'isAccessEnforced' | 'isGatewayOpen') =>
      l1Public.readContract({ address: zone!.portal, abi: portalAbi, functionName }) as Promise<T>
    const [accessEnforced, gatewayOpen, pathUsdEnabled] = await Promise.all([
      read<boolean>('isAccessEnforced'),
      read<boolean>('isGatewayOpen'),
      l1Public.readContract({
        address: zone.portal,
        abi: portalAbi,
        functionName: 'isTokenEnabled',
        args: [Network.address.pathUsd],
      }),
    ])
    const send = (
      functionName: 'enableToken' | 'setGateway' | 'setAllowedAccount',
      args: readonly unknown[],
    ) =>
      admin.writeContractSync({
        address: zone!.portal,
        abi: portalAbi,
        functionName,
        args,
        feeToken: Network.address.pathUsd,
      } as never)
    if (!pathUsdEnabled) await send('enableToken', [Network.address.pathUsd])
    if (!gatewayOpen) await send('setGateway', [program.router, true])
    // With the gateway open, the router deposits change back as an ordinary depositor, which an
    // access-enforced Portal admits only with the account role. The program wallet deposits refunds
    // into the Zone through the Portal, so it is admitted too.
    const admitted = [
      cardholder.address,
      refundRecipient,
      programWallet,
      ...(gatewayOpen ? [program.router] : []),
    ]
    if (accessEnforced) for (const a of admitted) await send('setAllowedAccount', [a, true])
    step(
      4,
      `Portal access ${accessEnforced ? 'closed loop' : 'open'}, gateway ${gatewayOpen ? 'open' : 'registered'}`,
    )

    const checks = await preflight(l1Public, l1.rpcUrl, {
      program,
      token: Network.address.pathUsd,
      zoneId: zone.zoneId,
      refundRecipient,
    })
    step(4, `Program preflight: ${checks.length} checks ok, none todo`)
    const localStack = options.earn
      ? await localEarn(l1Public, l1Wallet, {
          l1,
          zone,
          program,
          deployerPk,
          earnDeployerPk,
          earnEngineOwnerPk,
          zoneAdminPk,
        })
      : undefined
    const earn = localStack?.earn
    if (earn) step(4, `Earn: e2e-moderato stack, vault ${earn.vault}, EarnShare ${earn.earnShare}`)
    const routerFlows = localStack
      ? await deployRouterFlows(l1Public, l1Wallet, l1.rpcUrl, {
          deployerPk,
          earn: localStack.earn,
          conversion: localStack.conversion,
          poolOwner: privateKeyToAccount(earnDeployerPk),
          program,
          programWallet: programWalletAccount,
          zoneAdmin,
          zoneId: zone.zoneId,
        })
      : undefined
    if (routerFlows)
      step(
        4,
        `ZoneRouter ${routerFlows.router} with SendSpender ${routerFlows.sendSpender}, admitted on pool ${routerFlows.pool}`,
      )

    const localZone = zone
    // The private RPC answers only requests carrying the account's authorization token, and strips
    // events such as `KeyAuthorized` from receipts, so receipt reads go to the public RPC.
    const zoneClients = (node: Network.Zone): Prepared['zoneClient'] => {
      const chain = zoneChain(node.chainId, node.rpcUrl, 'Local Tempo Zone', l1.chainId)
      return async (account, receipts = false) => {
        const store = Store.memory()
        const client = walletClient(
          chain,
          zoneHttp(receipts ? node.publicRpcUrl : node.rpcUrl, { store, timeout: 60_000 }),
          account,
        )
        await client.zone.signAuthorizationToken({ account, zoneId: node.zoneId, store })
        return client
      }
    }
    const zoneTarget = (node: Network.Zone) => ({
      id: node.zoneId,
      chainId: node.chainId,
      portal: node.portal,
      batchIntervalBlocks: Network.zoneBatchIntervalBlocks,
    })
    const endpoints =
      process.env.LOCALNET_T15 === '1'
        ? await setupCards(
            l1,
            { ...zone, rpcUrl: zone.publicRpcUrl },
            privateKeyToAccount(options.earn ? earnDeployerPk : deployerPk),
            zoneAdmin,
            program,
            cardholder.address,
            refundRecipient,
            earn,
            routerFlows,
          )
        : undefined
    if (endpoints) step(4, 'Checked endpoint payer, program, funding org and gateway admission')
    const prepared: Prepared = {
      endpoints,
      name: 'local',
      l1: { chainId: l1.chainId, rpcUrl: l1.rpcUrl, tracesCalls: true, blockTime: '500ms' },
      zone: zoneTarget(zone),
      program,
      cardholder,
      refundRecipient,
      recovery,
      disposable: true,
      ...(earn ? { earn } : {}),
      ...(routerFlows ? { routerFlows } : {}),
      blocked: [],
      l1Public,
      l1Wallet,
      zoneClient: zoneClients(zone),
      async close() {
        await Promise.allSettled([localZone.container.stop(), l1.container.stop()])
      },
    }
    if (endpoints)
      prepared.openZone = async () => {
        const node = await Network.startZone({
          l1,
          initialToken: Network.address.pathUsd,
          privateKey: zoneAdminPk,
          suffix: 'second',
        })
        try {
          const cards = await endpoints.addZone({ ...node, rpcUrl: node.publicRpcUrl })
          return {
            ...prepared,
            zone: zoneTarget(node),
            endpoints: { ...endpoints, ...cards },
            zoneClient: zoneClients(node),
            async close() {
              await node.container.stop()
            },
          }
        } catch (error) {
          await node.container.stop()
          throw error
        }
      }
    return prepared
  } catch (error) {
    await Promise.allSettled([zone?.container.stop(), l1.container.stop()])
    throw error
  }
}

/**
 * Deploys the e2e-moderato Earn profile on the local L1 and Zone through localnet's shared
 * lifecycle, which enables its EarnShare on the Portal and waits for the Zone to mirror it, then
 * allows the vault for the program as on Moderato.
 */
async function localEarn(
  l1Public: PublicClient,
  l1Wallet: (account: ViemAccount) => WalletClient,
  inputs: {
    l1: Network.L1
    zone: Network.Zone
    program: Program
    deployerPk: Hex
    earnDeployerPk: Hex
    earnEngineOwnerPk: Hex
    zoneAdminPk: Hex
  },
): Promise<{ earn: EarnTarget; conversion: { privateAsset: Address; pool: Address } }> {
  const { l1, zone } = inputs
  const deployer = privateKeyToAccount(inputs.earnDeployerPk)
  // localnet's lifecycle keeps receipts and resume state in <run directory>/broadcast, inside
  // localnet's own directory, which its Forge projects may write.
  const localnetDirectory = resolve(e2eRoot, '../../../localnet/.local')
  mkdirSync(localnetDirectory, { recursive: true })
  const runDirectory = mkdtempSync(resolve(localnetDirectory, 'bridge-earn-'))
  const broadcastDirectory = resolve(runDirectory, 'broadcast')
  // Only its Earn stack: the local run deploys its own card program and Spend router.
  const profile = { ...loadProfile(localEarnProfile).profile, cards: null, zoneRouter: null }
  const common = {
    account: deployer.address,
    broadcastDirectory,
    chainId: l1.chainId,
    client: l1.client,
    privateKey: inputs.earnDeployerPk,
    rpcUrl: l1.rpcUrl,
    engineOwnerPrivateKey: inputs.earnEngineOwnerPk,
  }
  const { state } = await (async () => {
    try {
      const base = await Localnet.createBase({ ...common, engineKind: profile.engine.kind })
      return await Localnet.create({
        ...common,
        base,
        earnProfile: profile,
        accessAdministrator: deployer.address,
        revenueShareRecipient: deployer.address,
        zone: { ...zone, id: zone.zoneId },
        zonePrivateKey: inputs.zoneAdminPk,
      })
    } finally {
      rmSync(runDirectory, { force: true, recursive: true })
    }
  })()
  if (!state.stablecoinFixture) throw new Error('the local Earn stack has no stablecoin funder')
  const earn = await prepareEarn(
    l1Public,
    l1Wallet,
    inputs.program,
    zone.portal,
    {
      vault: state.earnVault,
      asset: state.baseAsset,
      earnShare: state.earnShare,
      funder: state.stablecoinFixture,
    },
    { BRIDGE_SPENDER_GOVERNANCE_PRIVATE_KEY: inputs.deployerPk },
  )
  if (!earn) throw new Error('the local Earn stack is not ready for the program')
  return {
    earn,
    conversion: { privateAsset: state.alternateAsset, pool: state.earnRouterPool.pool },
  }
}

const poolAdminAbi = parseAbi([
  'function owner() view returns (address)',
  'function setTakerAllowed(address taker, bool allowed)',
  'function setRecipientAllowed(address recipient, bool allowed)',
])

/**
 * Deploys a SendSpender and its ZoneRouter (send-only on T15) over the local Earn stack through the program's
 * router factory (script/spend/bridge/ZoneE2ERouter.s.sol), and admits both on the pool as its owner.
 */
async function deployRouterFlows(
  l1Public: PublicClient,
  l1Wallet: (account: ViemAccount) => WalletClient,
  rpcUrl: string,
  inputs: {
    deployerPk: Hex
    earn: EarnTarget
    conversion: { privateAsset: Address; pool: Address }
    poolOwner: PrivateKeyAccount
    program: Program
    programWallet: PrivateKeyAccount
    zoneAdmin: PrivateKeyAccount
    zoneId: number
  },
): Promise<RouterFlowsTarget> {
  const { conversion } = inputs
  const foundryHardfork = await hardfork(l1Public)
  const { router, sendSpender } = Safety.withReport(root, (out) => {
    execFileSync(
      'forge',
      [
        'script',
        'script/spend/bridge/ZoneE2ERouter.s.sol',
        '--rpc-url',
        rpcUrl,
        '--broadcast',
        '--slow',
      ],
      {
        cwd: root,
        stdio: 'ignore',
        env: forgeEnv({
          FOUNDRY_HARDFORK: foundryHardfork,
          DEPLOYER_PK: inputs.deployerPk,
          ROUTER_FACTORY: inputs.program.routerFactory,
          BRIDGE_PROGRAM: inputs.program.program,
          SEND_ONLY: String(process.env.LOCALNET_T15 === '1'),
          ZONE_ID: String(inputs.zoneId),
          EARN_VAULT: inputs.earn.vault,
          PRIVATE_ASSET: conversion.privateAsset,
          POOL: conversion.pool,
          CUSTOMER_ID: keccak256(concat(['0x01', inputs.program.router])),
          SEND_CUSTOMER_ID: keccak256(concat(['0x02', inputs.program.router])),
          OUT: out,
        }),
      },
    )
    return Safety.readReport(out) as { router: Address; sendSpender: Address }
  })
  const owner = await l1Public.readContract({
    address: conversion.pool,
    abi: poolAdminAbi,
    functionName: 'owner',
  })
  if (getAddress(owner) !== inputs.poolOwner.address)
    throw new Error(`pool ${conversion.pool} is owned by ${owner}, not the Earn deployer`)
  const admin = l1Wallet(inputs.poolOwner)
  const participants = process.env.LOCALNET_T15 === '1' ? [sendSpender] : [router, sendSpender]
  for (const account of participants) {
    for (const functionName of ['setTakerAllowed', 'setRecipientAllowed'] as const) {
      await admin.writeContractSync({
        address: conversion.pool,
        abi: poolAdminAbi,
        functionName,
        args: [account, true],
        feeToken: Network.address.pathUsd,
      } as never)
    }
  }
  return {
    router,
    sendSpender,
    privateAsset: conversion.privateAsset,
    pool: conversion.pool,
    admin: {
      poolOwner: inputs.poolOwner,
      zoneAdmin: inputs.zoneAdmin,
      programWallet: inputs.programWallet,
    },
  }
}

// ---------------------------------------------------------------------------------------------
// moderato
// ---------------------------------------------------------------------------------------------

const moderatoProfile = resolve(root, 'profiles/e2e-moderato/profile.json')

/**
 * Tempo Earn's e2e-moderato stack on Zone 3, from its validated deployment record, with its fixture's
 * funder, and the card program and Spend router the profile deploys, when it has them.
 */
function moderatoStack() {
  const { profile, record } = loadEarnProfileBundle(moderatoProfile)
  const fixture = JSON.parse(
    readFileSync(resolve(root, 'profiles/e2e-moderato/fixture.json'), 'utf8'),
  ) as { stablecoinFixture: { funder: Address } }
  const addresses = record.addresses as Partial<Record<string, Address>>
  const { asset, earnShare, earnVault, cardProgram, zoneRouter } = addresses
  if (!asset || !earnShare || !earnVault) throw new Error('e2e-moderato records no Earn stack')
  const earn = {
    vault: earnVault,
    asset,
    earnShare,
    funder: fixture.stablecoinFixture.funder,
  } satisfies EarnTarget
  if (!profile.cards || !cardProgram || !zoneRouter) return { earn }
  return {
    earn,
    cards: {
      spenderFactory: profile.cards.spenderFactory,
      spenderId: profile.cards.spenderId,
      program: cardProgram,
      provider: addresses.cardProvider!,
      cardFactory: addresses.cardFactory!,
      router: zoneRouter,
      routerFactory: addresses.zoneRouterFactory!,
    },
  }
}

const moderato = {
  chainId: tempoModerato.id,
  rpcUrl: tempoModerato.rpcUrls.default.http[0],
  zone: { id: 3, chainId: 1_424_310_003 },
}

/** Tries per synchronous L1 send, resending the same signed bytes after a transport failure. */
const SEND_ATTEMPTS = 3

const tsAbi = parseAbi([
  'function governorCall(bytes32 spenderId, bytes data)',
  'function publicGetCall(bytes data) returns (bytes)',
])
const moderatoRecord = resolve(e2eRoot, 'targets/moderato.json')

/** Tempo API's authenticated RPC route for a Tempo L1 or Zone chain. */
function tempoApiRpcUrl(chainId: number) {
  return `https://api.tempo.xyz/rpc/${chainId}`
}

/** A Portal role grant the router, cardholder, refund recipient or program wallet lacks. */
type Grant = Safety.PortalGrant

const safeAbi = parseAbi([
  'function getOwners() view returns (address[])',
  'function getThreshold() view returns (uint256)',
  'function execTransaction(address to, uint256 value, bytes data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, bytes signatures) payable returns (bool)',
])

/**
 * The Portal's administrator, as Tempo Earn's deployment tooling resolves it: the key is the Portal
 * admin, or the sole owner of a threshold-1 Safe that is. `send` grants roles either way, wrapping
 * each call in `execTransaction` with the owner's approved-by-sender signature when the admin is a
 * Safe, and simulates the batch before submitting it.
 */
async function zoneAdministrator(
  l1Public: PublicClient,
  l1Wallet: (account: ViemAccount) => WalletClient,
  portal: Address,
  privateKey: Hex,
) {
  const account = privateKeyToAccount(privateKey)
  const admin = getAddress(
    await l1Public.readContract({ address: portal, abi: portalAdminAbi, functionName: 'admin' }),
  )
  const safe = admin === account.address ? undefined : admin
  if (safe) {
    await Safety.safeControl({
      account: account.address,
      safe,
      readOwners: () =>
        l1Public.readContract({ address: safe, abi: safeAbi, functionName: 'getOwners' }),
      readThreshold: () =>
        l1Public.readContract({ address: safe, abi: safeAbi, functionName: 'getThreshold' }),
    })
  }
  const signature = concat([pad(account.address), pad('0x00'), '0x01'])
  const wrap = (call: { to: Address; data: Hex }) =>
    safe
      ? {
          to: safe,
          data: encodeFunctionData({
            abi: safeAbi,
            functionName: 'execTransaction',
            args: [call.to, 0n, call.data, 0, 0n, 0n, 0n, zeroAddress, zeroAddress, signature],
          }),
        }
      : call
  return {
    async send(grants: Grant[]) {
      const calls = grants.map((grant) =>
        wrap({
          to: portal,
          data: encodeFunctionData({
            abi: portalAbi,
            functionName: grant.functionName,
            args: [grant.account, true],
          }),
        }),
      )
      for (const call of calls) await l1Public.call({ account: account.address, ...call })
      await l1Public.faucet.fundSync({ account: account.address, timeout: 180_000 })
      const { receipt } = await sendL1Sync(l1Wallet(account), l1Public, calls)
      if (receipt.status !== 'success')
        throw new Error(`Portal role grant reverted: ${receipt.transactionHash}`)
    },
  }
}

export async function hosted(step: Step, options: { admit: boolean }): Promise<Prepared> {
  const env = loadEnv('moderato')
  const apiKey = required(env, 'TEMPO_API_KEY', 'moderato')
  const cardholder = privateKeyToAccount(required(env, 'CARDHOLDER_PRIVATE_KEY', 'moderato') as Hex)

  const l1Chain = Network.chain(moderato.chainId, moderato.rpcUrl, 'Tempo Moderato')
  const l1Transport = rpcTransport(moderato.rpcUrl, { timeout: 60_000 })
  const l1Wallet = (account: ViemAccount) => walletClient(l1Chain, l1Transport, account)
  const l1Public = publicClient(l1Chain, l1Transport)
  const chainId = await l1Public.getChainId()
  if (chainId !== moderato.chainId)
    throw new Error(
      `${moderato.rpcUrl} serves chain ${chainId}, not Moderato (${moderato.chainId})`,
    )
  step(1, `Tempo Moderato at ${moderato.rpcUrl} (chain ${chainId})`)

  const stack = moderatoStack()
  if (!stack.cards) throw new Error('e2e-moderato has no deployed card program and Spend router')
  if (!existsSync(moderatoRecord))
    throw new Error(
      'targets/moderato.json is missing: it holds the program metadata the run reads (settlement, program wallet, refund recipient)',
    )
  const record = JSON.parse(readFileSync(moderatoRecord, 'utf8')) as Omit<
    Program,
    keyof RouterDeployment
  > & {
    refundRecipient: Address
    receiver?: Address
    settler?: Address
    /** The every-op ZoneRouter and SendSpender the router flows use, deployed once for this program. */
    routerFlows?: { router: Address; sendSpender: Address }
  }
  // The profile's card program and Spend router, for the record's own program.
  const { spenderFactory, spenderId, ...deployed } = stack.cards
  if (
    getAddress(record.factory) !== getAddress(spenderFactory) ||
    record.spenderId.toLowerCase() !== spenderId.toLowerCase()
  )
    throw new Error(
      `targets/moderato.json names program ${record.spenderId} on ${record.factory}, not e2e-moderato's ${spenderId} on ${spenderFactory}`,
    )
  const {
    refundRecipient,
    receiver: _receiver,
    settler: _settler,
    routerFlows: recordedFlows,
    ...recorded
  } = record
  const program: Program = { ...recorded, ...deployed }
  step(
    2,
    `Bridge program (clone ${program.clone}), CardSpender (${program.program}) and Spend ZoneRouter (${program.router}) on Moderato`,
  )

  const zoneInfo = await l1Public.readContract({
    address: Network.address.zoneFactory,
    abi: zoneFactoryAbi,
    functionName: 'zones',
    args: [moderato.zone.id],
  })
  const portal = zoneInfo.portal
  const registered = await l1Public.readContract({
    address: Network.address.zoneFactory,
    abi: zoneFactoryAbi,
    functionName: 'isZonePortal',
    args: [portal],
  })
  if (!registered)
    throw new Error(
      `Zone ${moderato.zone.id} portal ${portal} is not registered with the Zone factory`,
    )
  const zoneUrl = tempoApiRpcUrl(moderato.zone.chainId)
  const hostedZoneTransport = zoneTransport(zoneUrl, {
    fetchOptions: { headers: { 'tempo-api-key': apiKey } },
    timeout: 60_000,
  })
  const hostedZoneChain = zoneChain(
    moderato.zone.chainId,
    zoneUrl,
    `Moderato Zone ${moderato.zone.id}`,
    moderato.chainId,
  )
  const zoneChainId = await publicClient(hostedZoneChain, hostedZoneTransport).getChainId()
  if (zoneChainId !== moderato.zone.chainId)
    throw new Error(`Tempo API served Zone chain ${zoneChainId}, not ${moderato.zone.chainId}`)
  step(3, `Moderato Zone ${moderato.zone.id} through Tempo API, portal ${portal}`)

  await Provenance.assertProgram(
    l1Public,
    program,
    moderato.zone.id,
    Provenance.reviewedArtifacts(root),
    portal,
  )

  const [accessEnforced, gatewayOpen] = await Promise.all([
    l1Public.readContract({ address: portal, abi: portalAbi, functionName: 'isAccessEnforced' }),
    l1Public.readContract({ address: portal, abi: portalAbi, functionName: 'isGatewayOpen' }),
  ])
  const hasRole = (account: Address, role: number) =>
    l1Public.readContract({
      address: portal,
      abi: portalAbi,
      functionName: 'hasRole',
      args: [account, role],
    })
  // The refund recipient is published on the L1 with every Zone return, so it must not be the
  // cardholder: it is one admitted account per program, as in production.
  if (getAddress(refundRecipient) === cardholder.address)
    throw new Error('the refund recipient must not be the cardholder')
  const missing = async () => {
    const grants: Grant[] = []
    if (!gatewayOpen && !(await hasRole(program.router, ROLE.callbackGateway))) {
      grants.push({
        functionName: 'setGateway',
        account: program.router,
        what: `router ${program.router} is not a callback gateway`,
      })
    }
    // With the gateway open, the router deposits change back as an ordinary depositor, which an
    // access-enforced Portal admits only with the account role.
    if (gatewayOpen && accessEnforced && !(await hasRole(program.router, ROLE.account))) {
      grants.push({
        functionName: 'setAllowedAccount',
        account: program.router,
        what: `router ${program.router} is not admitted`,
      })
    }
    if (accessEnforced && !(await hasRole(cardholder.address, ROLE.account))) {
      grants.push({
        functionName: 'setAllowedAccount',
        account: cardholder.address,
        what: `cardholder ${cardholder.address} is not admitted`,
      })
    }
    // The program wallet deposits refunds into the Zone through the Portal.
    const { programWallet } = program
    if (programWallet && accessEnforced && !(await hasRole(programWallet, ROLE.account))) {
      grants.push({
        functionName: 'setAllowedAccount',
        account: programWallet,
        what: `program wallet ${programWallet} is not admitted`,
      })
    }
    if (accessEnforced && !(await hasRole(refundRecipient, ROLE.account))) {
      grants.push({
        functionName: 'setAllowedAccount',
        account: refundRecipient,
        what: `refund recipient ${refundRecipient} is not admitted`,
      })
    }
    return grants
  }
  const transition = Safety.routerTransition({
    router: program.router,
    portal,
    gatewayOpen,
    accessEnforced,
    accountRole: await hasRole(program.router, ROLE.account),
    gatewayRole: await hasRole(program.router, ROLE.callbackGateway),
  })
  const plan = async () =>
    Safety.portalBlockers({
      grants: await missing(),
      portal,
      router: program.router,
      transition,
      zoneId: moderato.zone.id,
    })
  // The router flows' own router needs the same Portal role as the Spend router; without it only
  // the router flows skip, never the private steps.
  const flows: { target: RouterFlowsTarget } | { skipped: string } = recordedFlows
    ? await hostedRouterFlows(l1Public, program, portal, stack.earn, recordedFlows).catch(
        (error) => ({
          skipped: `reading the recorded router failed (${String((error as Error).message ?? error).split('\n')[0]})`,
        }),
      )
    : { skipped: 'targets/moderato.json records no every-op router' }
  // The Zone administrator owns the router flows' router's Portal role: the run only reports a missing
  // one, even with --admit, and never revokes one the current mode rejects.
  const flowsTransition =
    'target' in flows
      ? Safety.routerTransition({
          router: flows.target.router,
          portal,
          gatewayOpen,
          accessEnforced,
          accountRole: await hasRole(flows.target.router, ROLE.account),
          gatewayRole: await hasRole(flows.target.router, ROLE.callbackGateway),
        })
      : undefined
  const flowGrants = async () => {
    if (!('target' in flows) || flowsTransition) return []
    const { router } = flows.target
    if (!gatewayOpen && !(await hasRole(router, ROLE.callbackGateway)))
      return [
        {
          functionName: 'setGateway',
          account: router,
          what: `router flows' router ${router} is not a callback gateway`,
        },
      ] satisfies Grant[]
    if (gatewayOpen && accessEnforced && !(await hasRole(router, ROLE.account)))
      return [
        {
          functionName: 'setAllowedAccount',
          account: router,
          what: `router flows' router ${router} is not admitted`,
        },
      ] satisfies Grant[]
    return []
  }
  let { blocked, grants } = await plan()
  let missingFlowGrants = await flowGrants()
  if (grants.length > 0 && options.admit) {
    const administrator = await zoneAdministrator(
      l1Public,
      l1Wallet,
      portal,
      required(env, 'ZONE_ADMIN_PRIVATE_KEY', 'moderato') as Hex,
    )
    await administrator.send(grants)
    for (const grant of grants)
      console.log(`    granted: ${grant.functionName}(${grant.account}, true) on portal ${portal}`)
    ;({ blocked, grants } = await plan())
    missingFlowGrants = await flowGrants()
  }
  step(
    4,
    `Portal access ${accessEnforced ? 'enforced' : 'open'}, gateway ${gatewayOpen ? 'open' : 'closed'}; ${blocked.length === 0 ? 'router, cardholder, refund recipient and program wallet have the roles they need' : `${blocked.length} role(s) missing`}`,
  )

  const routerFlows = (() => {
    if (!('target' in flows)) return console.log(`    router flows: ${flows.skipped}`)
    if (flowsTransition) return console.log(`    router flows: ${flowsTransition}`)
    const [grant] = missingFlowGrants
    if (grant)
      return console.log(
        `    router flows: ${grant.what}: the Zone ${moderato.zone.id} admin must call ${grant.functionName}(${grant.account}, true) on portal ${portal}`,
      )
    return flows.target
  })()
  if (routerFlows)
    step(
      4,
      `Every-op ZoneRouter ${routerFlows.router} with SendSpender ${routerFlows.sendSpender}, admitted on pool ${routerFlows.pool}`,
    )

  await l1Public.faucet.fundSync({ account: cardholder.address, timeout: 180_000 })
  // Earn is optional: a failed setup skips the Earn steps instead of the whole run.
  const earn = await prepareEarn(l1Public, l1Wallet, program, portal, stack.earn, env).catch(
    (error) => {
      console.log(
        `    Earn: setup failed (${String((error as Error).message ?? error).split('\n')[0]})`,
      )
      return undefined
    },
  )
  step(
    4,
    earn
      ? `Earn vault ${earn.vault} allowed for the program, EarnShare enabled in the Zone`
      : 'Earn steps skipped: see above',
  )
  return {
    name: 'moderato',
    earn,
    ...(routerFlows ? { routerFlows } : {}),
    l1: { chainId, rpcUrl: moderato.rpcUrl, tracesCalls: false },
    zone: { id: moderato.zone.id, chainId: moderato.zone.chainId, portal },
    program,
    cardholder,
    refundRecipient,
    disposable: false,
    blocked,
    l1Public,
    l1Wallet,
    // Tempo API's key authorizes the whole route, as Tempo Earn's hosted runs use it,
    // so no per-account authorization token is signed.
    async zoneClient(account) {
      return walletClient(hostedZoneChain, hostedZoneTransport, account)
    },
    async close() {},
  }
}

const poolAdmissionAbi = parseAbi([
  'function takerAllowed(address taker) view returns (bool)',
  'function recipientAllowed(address recipient) view returns (bool)',
  'function resolveRecipient(address recipient) view returns (address)',
])

/**
 * The recorded every-op router, once the chain shows it is the program's: deployed by the program's
 * router factory over the profile's vault, spending through the CardSpender and the recorded SendSpender,
 * and admitted on an unpaused pool at par. Otherwise says why the router flows skip.
 */
async function hostedRouterFlows(
  l1Public: PublicClient,
  program: Program,
  portal: Address,
  earn: EarnTarget,
  recorded: { router: Address; sendSpender: Address },
): Promise<{ target: RouterFlowsTarget } | { skipped: string }> {
  const { router, sendSpender } = recorded
  const read = (
    address: Address,
    abi: readonly unknown[],
    functionName: string,
    args: readonly unknown[] = [],
  ) => l1Public.readContract({ address, abi, functionName, args } as never) as Promise<unknown>
  const [
    deployed,
    ops,
    zoneId,
    vault,
    privateAsset,
    pool,
    spenders,
    status,
    factory,
    sendVault,
    sendPool,
  ] = (await Promise.all([
    read(program.routerFactory, zoneRouterFactoryAbi, 'isRouter', [router]),
    read(router, zoneRouterAbi, 'enabledOps'),
    read(router, zoneRouterAbi, 'allowedZoneId'),
    read(router, zoneRouterAbi, 'earnVault'),
    read(router, zoneRouterAbi, 'privateAsset'),
    read(router, zoneRouterAbi, 'pool'),
    read(router, zoneRouterAbi, 'spenders'),
    read(router, zoneRouterAbi, 'liquidityStatus'),
    read(sendSpender, sendSpenderAbi, 'ROUTER_FACTORY'),
    read(sendSpender, sendSpenderAbi, 'convertVault'),
    read(sendSpender, sendSpenderAbi, 'pool'),
  ])) as [
    boolean,
    number,
    number,
    Address,
    Address,
    Address,
    readonly Address[],
    readonly [boolean, boolean, boolean, bigint, bigint],
    Address,
    Address,
    Address,
  ]
  const same = (a: Address, b: Address) => getAddress(a) === getAddress(b)
  if (!deployed) return { skipped: `router ${router} was not deployed by ${program.routerFactory}` }
  if (ops !== 7 || zoneId !== moderato.zone.id || !same(vault, earn.vault))
    return {
      skipped: `router ${router} is not an every-op router over ${earn.vault} on Zone ${moderato.zone.id}`,
    }
  if (
    spenders.length !== 2 ||
    !same(spenders[0]!, program.program) ||
    !same(spenders[1]!, sendSpender)
  )
    return {
      skipped: `router ${router} does not spend through ${program.program} and ${sendSpender}`,
    }
  if (
    !same(factory, program.routerFactory) ||
    !same(sendVault, earn.vault) ||
    !same(sendPool, pool)
  )
    return {
      skipped: `SendSpender ${sendSpender} is not bound to the router's factory, vault and pool`,
    }
  const [paused, admitted, atPar, depositLiquidity] = status
  if (paused || !atPar) return { skipped: `pool ${pool} is ${paused ? 'paused' : 'off par'}` }
  // Later conversions pay the private stablecoin the deposit put in, so only the deposit needs liquidity.
  if (depositLiquidity < routerFlowsDeposit)
    return {
      skipped: `pool ${pool} holds ${depositLiquidity} of the vault asset, short of the ${routerFlowsDeposit} the Earn deposit converts`,
    }
  const [sendTaker, sendRecipient, sendResolved, privateActive] = (await Promise.all([
    read(pool, poolAdmissionAbi, 'takerAllowed', [sendSpender]),
    read(pool, poolAdmissionAbi, 'recipientAllowed', [sendSpender]),
    read(pool, poolAdmissionAbi, 'resolveRecipient', [sendSpender]),
    // isTokenEnabled stays true once set; a Zone admin's pauseDeposits shows only here.
    read(portal, portalAbi, 'areDepositsActive', [privateAsset]),
  ])) as [boolean, boolean, Address, boolean]
  if (!privateActive)
    return {
      skipped: `portal ${portal} does not take private stablecoin ${privateAsset} deposits now`,
    }
  // The router's own admission check also requires the pool to pay its swaps to itself.
  if (!admitted || !sendTaker || !sendRecipient || !same(sendResolved, sendSpender))
    return {
      skipped: `pool ${pool} has not admitted router ${router} and SendSpender ${sendSpender}: its owner must call setTakerAllowed and setRecipientAllowed for both, and it must pay their swaps to them`,
    }
  return { target: { router, sendSpender, privateAsset, pool } }
}

/**
 * Allows `earn.vault` for the program when it is not yet (the governance call, signed by
 * BRIDGE_SPENDER_GOVERNANCE_PRIVATE_KEY, the test factory's governance key), and checks the Zone has
 * EarnShare enabled. Returns undefined, after saying why, when either is missing.
 */
async function prepareEarn(
  l1Public: PublicClient,
  l1Wallet: (account: ViemAccount) => WalletClient,
  program: Program,
  portal: Address,
  earn: EarnTarget,
  env: Record<string, string | undefined>,
): Promise<EarnTarget | undefined> {
  const enabled = await l1Public.readContract({
    address: portal,
    abi: portalAbi,
    functionName: 'isTokenEnabled',
    args: [earn.earnShare],
  })
  if (!enabled) {
    console.log(`    Earn: EarnShare ${earn.earnShare} is not enabled on portal ${portal}`)
    return undefined
  }
  await Provenance.assertClone(l1Public, program)
  const allowed = async () => {
    const { data } = await l1Public.call({
      to: program.clone,
      data: encodeFunctionData({
        abi: tsAbi,
        functionName: 'publicGetCall',
        args: [concat(['0x5453', '0x4756', earn.vault])],
      }),
    })
    if (!data) return false
    const encoded = decodeFunctionResult({ abi: tsAbi, functionName: 'publicGetCall', data })
    return encoded !== '0x' && BigInt(encoded) === 1n
  }
  if (!(await allowed())) {
    const governancePk = env.BRIDGE_SPENDER_GOVERNANCE_PRIVATE_KEY?.trim() as Hex | undefined
    if (!governancePk) {
      console.log(
        `    Earn: vault ${earn.vault} is not allowed and BRIDGE_SPENDER_GOVERNANCE_PRIVATE_KEY is unset to allow it`,
      )
      return undefined
    }
    await Provenance.assertClone(l1Public, program)
    const governance = privateKeyToAccount(governancePk)
    // It pays the governance call's fee in pathUSD.
    await l1Public.faucet.fundSync({ account: governance.address, timeout: 180_000 })
    // Send, then wait: Moderato's gateway can drop a synchronous send that waits for its block.
    const hash = await l1Wallet(governance).writeContract({
      address: program.factory,
      abi: tsAbi,
      functionName: 'governorCall',
      args: [program.spenderId, concat(['0x5453', '0x5556', '0x01', earn.vault])],
      feeToken: Network.address.pathUsd,
    } as never)
    const receipt = await l1Public.waitForTransactionReceipt({ hash, timeout: 180_000 })
    if (receipt.status !== 'success') throw new Error(`the governance call ${hash} reverted`)
    console.log(`    allowed: Earn vault ${earn.vault} for the program`)
    if (!(await allowed()))
      throw new Error(`vault ${earn.vault} is still not allowed after the governance call`)
  }
  return earn
}

/**
 * Deploys a card program's Spend-mode router (Spend only, the program its one spender) through its factory.
 * A router reads its Zone's Portal when it is created, so this runs once the Zone exists; the deploy scripts
 * predicted its address, which this checks.
 */
export async function deploySpendRouter(
  l1Public: PublicClient,
  wallet: WalletClient,
  options: { routerFactory: Address; program: Address; router: Address; zoneId: number },
) {
  const mode = Provenance.spendMode(options.program, options.zoneId)
  await Provenance.assertRouter(l1Public, options, options.zoneId, false)
  const { receipt } = await sendL1Sync(wallet, l1Public, [
    {
      to: options.routerFactory,
      data: encodeFunctionData({ abi: zoneRouterFactoryAbi, functionName: 'deploy', args: [mode] }),
    },
  ])
  if (receipt.status !== 'success') throw new Error('Spend router deployment reverted')
  await Provenance.assertRouter(l1Public, options, options.zoneId)
}

/**
 * Sends `calls` from `wallet`'s account with `eth_sendRawTransactionSync` and returns the receipt and
 * the milliseconds until it was in hand. Tempo's public RPC proxy ends any request after 1 s with a
 * 502 or 504, usually while the node keeps the transaction, so on those the node is polled briefly
 * for it and the receipt awaited by hash. When the node does not know the transaction after a
 * transport failure, the same signed bytes are resent, so a transaction is never sent twice.
 * `recovered` marks sends whose receipt was read back by hash: their time includes receipt polling and any transport recovery.
 */
export async function sendL1Sync(
  wallet: WalletClient,
  l1Public: PublicClient,
  calls: readonly { to: Address; data: Hex }[],
) {
  if (wallet.account.type !== 'local' || !wallet.account.signTransaction)
    throw new Error('Synchronous recovery requires a local signing account')
  const request = await guardedTransactionRequest(
    {
      ...wallet,
      account: wallet.account as PrivateKeyAccount,
      getTransactionCount: l1Public.getTransactionCount,
    },
    calls,
    Network.address.pathUsd,
  )
  const prepared = await wallet.prepareTransactionRequest(request as never)
  const raw = await request.account.signTransaction(prepared as never, {
    serializer: wallet.chain.serializers.transaction,
  })
  const hash = keccak256(raw)
  const known = () =>
    l1Public.getTransaction({ hash }).then(
      () => true,
      () => false,
    )
  /** Whether the node learns of the transaction within `ms`, polling every 250 ms. */
  const knownWithin = async (ms: number) => {
    for (const deadline = Date.now() + ms; ;) {
      if (await known()) return true
      if (Date.now() >= deadline) return false
      await new Promise((r) => setTimeout(r, 250))
    }
  }
  const start = performance.now()
  let recovered = false
  for (let attempt = 1; ; attempt++) {
    try {
      await wallet.request({ method: 'eth_sendRawTransactionSync', params: [raw] } as never, {
        retryCount: 0,
      })
      break
    } catch (error) {
      const { transient: transport, cutShort } = Safety.sendFailure(error)
      // A resend the node rejects as already seen, or any failure after which it holds the transaction.
      if (attempt > 1 || transport) {
        if (await (cutShort ? knownWithin(3_000) : known())) {
          recovered = true
          break
        }
      }
      if (!transport || attempt === SEND_ATTEMPTS) throw error
      await new Promise((r) => setTimeout(r, 250 * 2 ** attempt))
    }
  }
  const answeredMs = Math.round(performance.now() - start)
  const receipt = await l1Public.waitForTransactionReceipt({
    hash,
    pollingInterval: 100,
    timeout: 60_000,
  })
  return { receipt, ms: recovered ? Math.round(performance.now() - start) : answeredMs, recovered }
}
