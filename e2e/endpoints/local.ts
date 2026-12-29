import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  defineChain,
  encodeFunctionData,
  erc20Abi,
  http,
  isAddressEqual,
  parseAbi,
  parseEventLogs,
  zeroAddress,
  zeroHash,
  type Abi,
  type Address,
  type ContractFunctionArgs,
  type Hex,
  type PrivateKeyAccount,
} from 'viem'
import { generatePrivateKey, privateKeyToAccount } from 'viem/accounts'
import { Addresses, createClient } from 'viem/tempo'
import { tempoModerato } from 'viem/tempo/chains'
import {
  bridgeCardEndpointAbi,
  deployEndpointsScriptAbi,
  earnEndpointAbi,
  propAMMPoolAbi,
} from '@tempoxyz/contracts/abis'
import {
  assertFoundryProjectEnvironment,
  foundryProcessEnvironment,
  foundryRpcEnvironment,
} from '@tempoxyz/contracts/deployments/node'
import { assert } from '../harness/support/utils.js'
import { earnTerms } from './interface.js'

export const identity = '0x1c00000000000000000000000000000000000003'
export const identityAbi = parseAbi([
  'function createOrg(address admin) returns (uint64)',
  'function addMembers(uint64 org, address[] members)',
  'function removeMember(address member)',
  'function orgOf(address account) view returns (uint64)',
  'function l1Target(uint64 org, address target, address token) view returns (bool depositFrom, bool withdrawTo)',
  'function l1Policy(uint64 org, address token) view returns ((bool openDeposit, bool openWithdrawal))',
  'function edge(uint64 from, uint64 to, address token) view returns (bool)',
  'function setL1Target(uint64 org, address target, address[] tokens, bool depositFrom, bool withdrawTo)',
  'function setL1Policy(uint64 org, address[] tokens, (bool openDeposit, bool openWithdrawal) policy)',
  'function setEdge(uint64 from, uint64 to, address[] tokens, bool enabled)',
])
const configAbi = parseAbi([
  'function enableToken(address token)',
  'function setGateway(address gateway, bool on)',
  'function setAllowedAccount(address account, bool on)',
  'function setGatewayMode(bool on)',
  'function setAccessMode(bool on)',
  'function setIdentityConfig(address registrar, bool enforced)',
])

export type LocalChain = { chainId: number; rpcUrl: string }
export type LocalZone = LocalChain & { portal: Address }
type Name = 'EarnEndpoint' | 'BridgeCardEndpoint'
const abis = { EarnEndpoint: earnEndpointAbi, BridgeCardEndpoint: bridgeCardEndpointAbi } as const
type ScriptInput = ContractFunctionArgs<typeof deployEndpointsScriptAbi, 'nonpayable', 'run'>[0]
type Deployment = ContractFunctionArgs<typeof deployEndpointsScriptAbi, 'view', 'verify'>[1]
/** The first routes, as DeployEndpointsScript takes them. */
export type FirstRoutes = Partial<Pick<ScriptInput, 'spenderFactory' | 'earn' | 'cards'>>
/** `.latestOutputs` of the script's output file. */
type Outputs = {
  zoneEarnEndpoint: Address
  zoneEarnEndpointRoutes: Hex[]
  zoneEarnEndpointRegistrations?: Hex[]
  zoneCardEndpoint?: Address
  zoneCardEndpointRoutes?: Hex[]
  zoneCardEndpointRegistrations?: Hex[]
}
const root = fileURLToPath(new URL('../../', import.meta.url))
const target = 'script/endpoints/DeployEndpoints.s.sol:DeployEndpointsScript'

/**
 * Runs the production script as docs/endpoints/design.md does. The deployer is not the operator, so the
 * operator submits the calls the script wrote, and the script's `verify` then reads the chain. Each run
 * compiles this checkout into its own directory and never uses shared Forge artifacts.
 */
async function runDeployment(
  network: LocalChain,
  deployer: Hex,
  operator: Address,
  routes: FirstRoutes,
  submit: (to: Address, data: Hex) => Promise<unknown>,
): Promise<Deployment> {
  assertFoundryProjectEnvironment(root)
  const local = join(root, 'e2e/.local')
  mkdirSync(local, { recursive: true })
  const directory = mkdtempSync(join(local, 'zone-endpoints-'))
  const outputFile = join(directory, 'deployment.json')
  const input: ScriptInput = {
    expectedChainId: BigInt(network.chainId),
    operator,
    spenderFactory: zeroAddress,
    earn: [],
    cards: [],
    ...routes,
    outputPath: relative(root, outputFile),
  }
  const forge = (calldata: Hex, environment: NodeJS.ProcessEnv, ...flags: string[]) => {
    try {
      execFileSync('forge', ['script', target, '--sig', calldata, '--network', 'tempo', ...flags], {
        cwd: root,
        encoding: 'utf8',
        stdio: 'pipe',
        maxBuffer: 32 * 1024 * 1024,
        env: {
          ...foundryRpcEnvironment(foundryProcessEnvironment(environment), network.rpcUrl),
          FOUNDRY_OUT: join(directory, 'out'),
          FOUNDRY_CACHE_PATH: join(directory, 'cache'),
          FOUNDRY_BROADCAST: join(directory, 'broadcast'),
        },
      })
    } catch (error) {
      const failed = error as { stdout?: string; stderr?: string }
      throw new Error(`Endpoint script failed:\n${failed.stdout ?? ''}${failed.stderr ?? ''}`)
    }
  }
  try {
    writeFileSync(outputFile, '{}')
    forge(
      encodeFunctionData({ abi: deployEndpointsScriptAbi, functionName: 'run', args: [input] }),
      { ...process.env, DEPLOYER_PRIVATE_KEY: deployer },
      '--broadcast',
      '--slow',
    )
    const { latestOutputs: written } = JSON.parse(readFileSync(outputFile, 'utf8')) as {
      latestOutputs: Outputs
    }
    const deployment: Deployment = {
      earn: written.zoneEarnEndpoint,
      cards: written.zoneCardEndpoint ?? zeroAddress,
      earnRoutes: written.zoneEarnEndpointRoutes,
      cardRoutes: written.zoneCardEndpointRoutes ?? [],
    }
    for (const [to, calls] of [
      [deployment.earn, written.zoneEarnEndpointRegistrations],
      [deployment.cards, written.zoneCardEndpointRegistrations],
    ] as const)
      for (const data of calls ?? []) await submit(to, data)
    const { DEPLOYER_PRIVATE_KEY: _, ...reader } = process.env
    forge(
      encodeFunctionData({
        abi: deployEndpointsScriptAbi,
        functionName: 'verify',
        args: [input, deployment],
      }),
      reader,
    )
    return deployment
  } finally {
    rmSync(directory, { recursive: true, force: true })
  }
}

function client(network: LocalChain, account: PrivateKeyAccount, sourceId?: number) {
  const chain = defineChain({
    ...tempoModerato,
    id: network.chainId,
    ...(sourceId ? { sourceId } : {}),
    rpcUrls: { default: { http: [network.rpcUrl] } },
  })
  return createClient({ chain, account, transport: http(network.rpcUrl), pollingInterval: 100 })
}

/** Only the disposable L1 and its Zone; no hosted signers, deployments or policy changes. */
export function localEndpoints(
  network: LocalChain,
  zone: LocalZone,
  operator: PrivateKeyAccount,
  admin: PrivateKeyAccount,
) {
  assert(network.chainId === 1337 && process.env.LOCALNET_T15 === '1', 'T15 localnet required')
  const wallet = client(network, operator)
  const portalAdmin = client(network, admin)
  const registrar = client(zone, operator, network.chainId)
  const portal = zone.portal
  /** Deploys through the script, with the operator registering any first routes it names. */
  async function deployEndpoints(routes: FirstRoutes = {}) {
    // The deployer needs only its fees. It never holds a role.
    const deployer = generatePrivateKey()
    await wallet.writeContractSync({
      address: Addresses.pathUsd,
      abi: erc20Abi,
      functionName: 'transfer',
      args: [privateKeyToAccount(deployer).address, 100_000_000n],
      throwOnReceiptRevert: true,
    })
    const deployment = await runDeployment(
      network,
      deployer,
      operator.address,
      routes,
      (to, data) => wallet.sendTransactionSync({ to, data, throwOnReceiptRevert: true }),
    )
    console.log(`Endpoint fixture · EarnEndpoint ${deployment.earn}`)
    if (!isAddressEqual(deployment.cards, zeroAddress))
      console.log(`Endpoint fixture · BridgeCardEndpoint ${deployment.cards}`)
    return deployment
  }
  /** One endpoint without routes. The script always deploys Earn, so a card endpoint comes with one. */
  async function deploy(name: Name, owner: Address, spenderFactory?: Address) {
    assert(isAddressEqual(owner, operator.address), 'The endpoint operator is the fixture operator')
    assert(
      (name === 'BridgeCardEndpoint') === !!spenderFactory,
      'Only cards need a program factory',
    )
    const deployment = await deployEndpoints(spenderFactory ? { spenderFactory } : {})
    return spenderFactory ? deployment.cards : deployment.earn
  }
  /** Registers a route through the endpoint's standard register, with its encoded terms. */
  async function configure(
    name: Name,
    address: Address,
    r: ReturnType<typeof route>,
    terms: Hex,
    version: Hex,
  ) {
    const result = await wallet.writeContractSync({
      address,
      abi: abis[name] as Abi,
      functionName: 'register',
      args: [r, terms, version],
      throwOnReceiptRevert: true,
    })
    const logs = parseEventLogs({
      abi: earnEndpointAbi,
      eventName: 'Configured',
      logs: result.logs,
    }).filter((log) => isAddressEqual(log.address, address))
    assert(
      logs.length === 1 && isAddressEqual(logs[0]!.args.portal, portal),
      'Missing endpoint route',
    )
    return logs[0]!.args.id
  }
  function route(org: bigint, input: Address, output: Address, recovery: Address) {
    return { portal, org, input, output, recovery }
  }
  async function enable(token: Address) {
    await portalAdmin.writeContractSync({
      address: portal,
      abi: configAbi,
      functionName: 'enableToken',
      args: [token],
      throwOnReceiptRevert: true,
    })
  }
  async function setupIdentity(gateways: Address[] = [], accounts?: Address[]) {
    if (gateways.length > 0) {
      for (const [fn, addresses] of [
        ['setGateway', gateways],
        ['setAllowedAccount', accounts ?? []],
      ] as const)
        for (const address of addresses)
          await portalAdmin.writeContractSync({
            address: portal,
            abi: configAbi,
            functionName: fn,
            args: [address, true],
            throwOnReceiptRevert: true,
          })
      for (const fn of ['setGatewayMode', 'setAccessMode'] as const) {
        if (!accounts && fn === 'setAccessMode') continue
        await portalAdmin.writeContractSync({
          address: portal,
          abi: configAbi,
          functionName: fn,
          args: [true],
          throwOnReceiptRevert: true,
        })
      }
    }
    const result = await portalAdmin.writeContractSync({
      address: portal,
      abi: configAbi,
      functionName: 'setIdentityConfig',
      args: [operator.address, true],
      throwOnReceiptRevert: true,
    })
    await registrar.zone.waitForTempoBlock({
      tempoBlockNumber: result.blockNumber,
      timeout: 60_000,
      pollingInterval: 200,
    })
  }
  function identityCall(...params: Parameters<typeof encodeFunctionData<typeof identityAbi>>) {
    return { to: identity, data: encodeFunctionData(...params) } as const
  }
  const policy = (
    org: bigint,
    target: Address,
    tokens: Address[],
    deposit = true,
    withdraw = true,
  ) =>
    identityCall({
      abi: identityAbi,
      functionName: 'setL1Target',
      args: [org, target, tokens, deposit, withdraw],
    })
  const org = (id: bigint, members: Address[]) =>
    [
      identityCall({ abi: identityAbi, functionName: 'createOrg', args: [operator.address] }),
      identityCall({ abi: identityAbi, functionName: 'addMembers', args: [id, members] }),
    ] as const
  async function apply(calls: readonly { to: Address; data: Hex }[]) {
    assert(calls.length > 0, 'Missing Zone identity calls')
    await registrar.sendTransactionSync({
      calls: [calls[0]!, ...calls.slice(1)],
      gas: 20_000_000n,
      throwOnReceiptRevert: true,
    })
  }
  async function admit(pool: Address, endpoint: Address) {
    for (const functionName of ['setTakerAllowed', 'setRecipientAllowed'] as const)
      await wallet.writeContractSync({
        address: pool,
        abi: propAMMPoolAbi,
        functionName,
        args: [endpoint, true],
        throwOnReceiptRevert: true,
      })
  }
  /** One org's deposit and redemption terms for a vault, in the script's input shape. */
  function vaultRoutes(
    vault: Address,
    pool: Address,
    cash: Address,
    share: Address,
    orgId: bigint,
    recovery: Address,
  ) {
    const terms = (deposit: boolean): ScriptInput['earn'][number] => ({
      route: route(orgId, deposit ? cash : share, deposit ? share : cash, recovery),
      vault,
      pool,
      version: zeroHash,
    })
    return [terms(true), terms(false)] as const
  }
  async function earn(endpoint: Address, ...terms: Parameters<typeof vaultRoutes>) {
    const bind = (r: ScriptInput['earn'][number]) =>
      configure('EarnEndpoint', endpoint, r.route, earnTerms(r), r.version)
    const [deposit, redeem] = vaultRoutes(...terms)
    return { deposit: await bind(deposit), redeem: await bind(redeem) }
  }
  return {
    deploy,
    deployEndpoints,
    configure,
    route,
    vaultRoutes,
    setupIdentity,
    enable,
    identityCall,
    policy,
    org,
    apply,
    admit,
    earn,
    wallet,
    identityAbi,
    registrar,
    portalAdmin,
  }
}
