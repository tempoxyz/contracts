import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  defineChain,
  encodeDeployData,
  encodeFunctionData,
  http,
  isAddressEqual,
  maxUint128,
  parseAbi,
  parseEventLogs,
  zeroHash,
  type Abi,
  type Address,
  type Hex,
  type PrivateKeyAccount,
} from 'viem'
import { createClient } from 'viem/tempo'
import { tempoModerato } from 'viem/tempo/chains'
import { propAMMPoolAbi } from '@tempoxyz/contracts/abis'
import { assert } from '../harness/support/utils.js'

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
  'event Configured(bytes32 indexed id, address indexed portal, uint64 indexed org)',
])

export type LocalChain = { chainId: number; rpcUrl: string }
export type LocalZone = LocalChain & { portal: Address }
type Artifact = { abi: Abi; bytecode: { object: Hex } }
type Name = 'EarnEndpoint' | 'BridgeCardEndpoint'
const root = fileURLToPath(new URL('../../', import.meta.url))

/** Compile all local receivers from this checkout. Never use stale shared Forge artifacts. */
function build() {
  const dir = mkdtempSync(join(tmpdir(), 'zone-endpoints-'))
  try {
    execFileSync(
      'forge',
      [
        'build',
        '--no-cache',
        '--out',
        dir,
        'src/zone/endpoints',
        'src/spend/providers/bridge/BridgeCardEndpoint.sol',
      ],
      { cwd: root, stdio: 'pipe' },
    )
    const names: Name[] = ['EarnEndpoint', 'BridgeCardEndpoint']
    return Object.fromEntries(
      names.map((name) => [
        name,
        JSON.parse(readFileSync(join(dir, name + '.sol', name + '.json'), 'utf8')),
      ]),
    ) as Record<Name, Artifact>
  } finally {
    rmSync(dir, { recursive: true, force: true })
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
  const artifacts = build()
  const wallet = client(network, operator)
  const portalAdmin = client(network, admin)
  const registrar = client(zone, operator, network.chainId)
  const portal = zone.portal
  async function deploy(name: Name, ...args: unknown[]) {
    const { abi, bytecode } = artifacts[name]
    const receipt = await wallet.sendTransactionSync({
      data: encodeDeployData({ abi, bytecode: bytecode.object, args }),
      gas: 28_000_000n,
      throwOnReceiptRevert: true,
    })
    assert(!!receipt.contractAddress, 'Missing ' + name + ' address')
    console.log(`Endpoint fixture · ${name} ${receipt.contractAddress}`)
    return receipt.contractAddress
  }
  async function configure(name: Name, address: Address, fn: string, args: readonly unknown[]) {
    const result = await wallet.writeContractSync({
      address,
      abi: artifacts[name].abi,
      functionName: fn,
      args,
      throwOnReceiptRevert: true,
    })
    const logs = parseEventLogs({
      abi: configAbi,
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
    return { portal, org, input, output, recovery, maxInput: maxUint128 }
  }
  /** Every route needs a signer for the token it returns to this Portal. The fixture uses the operator. */
  async function check(name: Name, endpoint: Address, tokens: readonly Address[]) {
    for (const token of tokens)
      await wallet.writeContractSync({
        address: endpoint,
        abi: artifacts[name].abi,
        functionName: 'setChecker',
        args: [portal, token, operator.address],
        throwOnReceiptRevert: true,
      })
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
  async function earn(
    endpoint: Address,
    vault: Address,
    pool: Address,
    customerId: Hex,
    cash: Address,
    share: Address,
    orgId: bigint,
    recovery: Address,
  ) {
    await check('EarnEndpoint', endpoint, [cash, share])
    const bind = (deposit: boolean) =>
      configure('EarnEndpoint', endpoint, 'registerVault', [
        route(orgId, deposit ? cash : share, deposit ? share : cash, recovery),
        vault,
        pool,
        customerId,
        deposit,
        zeroHash,
      ])
    return { deposit: await bind(true), redeem: await bind(false) }
  }
  return {
    deploy,
    configure,
    route,
    check,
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
