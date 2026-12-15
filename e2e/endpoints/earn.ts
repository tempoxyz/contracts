import { isAddressEqual, parseAbi, zeroAddress, type Address, type Hex } from 'viem'
import { privateKeyToAccount } from 'viem/accounts'
import { Abis, Actions } from 'viem/tempo'
import { setAccessEligibility } from '@tempoxyz/contracts/deployments/operations'
import { Network, type Environment } from 'localnet'
import { environmentDefinitions } from '../harness/environments.js'
import {
  createE2eContext,
  requireE2eZone,
  type E2eContext,
  type E2eZoneContext,
} from '../harness/context.js'
import { assert } from '../harness/support/utils.js'
import { localEndpoints } from './local.js'
import { encodeOrder, randomId } from './interface.js'

export type EarnTargets = {
  address: Address
  user: { deposit: Hex; redeem: Hex }
  operator: { deposit: Hex; redeem: Hex }
  swap: { address: Address; market: Address; buy: Hex; sell: Hex; other: Hex }
}

// Keep ephemeral administrator keys out of the serialized fixture manifest.
const localRuns = new WeakMap<E2eContext, Environment.State>()

export async function setupEarn(context: E2eContext, environment: Environment.State) {
  requireE2eZone(context)
  const { network } = context.deployment
  const { earnShare, earnVault } = context.contracts
  const { alternate: cash } = context.assets
  const { operator, user, outsider } = context
  const conversion = context.funding?.conversionPool
  assert(!!conversion, 'Expected a local conversion pool')
  const local = localEndpoints(
    network,
    { ...network.zone, rpcUrl: environment.zone.publicRpcUrl },
    privateKeyToAccount(environment.accounts.deployer.privateKey),
    privateKeyToAccount(environment.accounts.zoneAdministrator.privateKey),
  )
  const address = await local.deploy('EarnEndpoint', operator.address)
  if (context.deployment.access.kind === 'tip403-whitelist') {
    await setAccessEligibility({
      client: context.l1Public,
      deployment: context.deployment,
      target: address,
      allowed: true,
      wallet: context.actors.accessAdministrator.wallet,
    })
  }
  await local.admit(conversion.pool, address)
  const bind = (org: bigint, recovery: Address) =>
    local.earn(
      address,
      earnVault,
      conversion.pool,
      conversion.customerId,
      cash,
      earnShare,
      org,
      recovery,
    )
  const unit = context.assets.base
  const swap = await local.deploy('SwapEndpoint', operator.address)
  const market = await local.deploy('InventoryMarket', cash, unit)
  const set = (org: bigint, input: Address, output: Address, recovery: Address) =>
    local.configure('SwapEndpoint', swap, 'registerMarket', [
      local.route(org, input, output, recovery),
      market,
      randomId(),
    ])
  const routes = {
    address,
    user: await bind(1n, user.address),
    operator: await bind(2n, operator.address),
    swap: {
      address: swap,
      market,
      buy: await set(1n, cash, unit, user.address),
      sell: await set(1n, unit, cash, user.address),
      other: await set(2n, cash, unit, operator.address),
    },
  }
  await local.setupIdentity([address, swap], [user.address, operator.address])
  const tokens = [network.pathUsd, cash, earnShare]
  // The third-party case crosses orgs. Each org chooses the same gateway but keeps its own recovery.
  await local.apply([
    ...local.org(1n, [user.address, outsider.address]),
    ...local.org(2n, [operator.address]),
    local.policy(1n, user.address, tokens, true, false),
    local.policy(2n, operator.address, tokens, true, false),
    local.policy(1n, swap, [cash, unit]),
    local.policy(2n, swap, [cash, unit]),
    local.policy(1n, address, [cash, earnShare]),
    local.policy(2n, address, [cash, earnShare]),
    // Let TIP-403 (not a missing org edge) decide the existing ineligible-transfer case.
    local.identityCall({
      abi: local.identityAbi,
      functionName: 'setEdge',
      args: [1n, 1n, [earnShare], true],
    }),
  ])
  localRuns.set(context, environment)
  return routes
}

export function earnGateway(context: E2eZoneContext) {
  return context.deployment.endpoints?.address ?? context.contracts.earnRouter
}

const bindingAbi = parseAbi([
  'struct Route {address portal; uint64 org; address input; address output; address recovery; address checker; uint128 maxInput;}',
  'struct Vault {address target; address asset; address engine;}',
  'struct Conversion {address pool; bytes32 customerId; address oracle; uint256 par;}',
  'struct Position {Vault vault; Conversion conversion; bool deposit;}',
  'function route(bytes32) view returns (Route)',
  'function position(bytes32) view returns (Position)',
  'function disabled(bytes32) view returns (bool)',
])

export async function prepareEarn(
  context: E2eZoneContext,
  common: {
    gateway: Address
    vault: Address
    zoneId: number
    portalAddress: Address
    recipient: Address
    fallbackRecipient: Address
    tempoRefundRecipient: Address
  },
  input: { deposit: boolean; amount: bigint; minOutput: bigint; minAssets: bigint },
): Promise<Actions.earn.privateDeposit.prepare.ReturnValue> {
  const endpoints = context.deployment.endpoints!
  const { gateway: to, zoneId, portalAddress, recipient, fallbackRecipient } = common
  // The fixture always signs a self fallback. A refund address is not evidence of org membership.
  const actor = isAddressEqual(fallbackRecipient, context.operator.address) ? 'operator' : 'user'
  assert(isAddressEqual(fallbackRecipient, context[actor].address), 'No route for this signer')
  const id = input.deposit ? endpoints[actor].deposit : endpoints[actor].redeem
  const token = input.deposit ? context.assets.alternate : context.contracts.earnShare
  const actionId = randomId()
  const binding = { address: to, abi: bindingAbi, args: [id] } as const
  const [terms, position, disabled, fromBlock, encrypted, feeCap] = await Promise.all([
    context.l1Public.readContract({ ...binding, functionName: 'route' }),
    context.l1Public.readContract({ ...binding, functionName: 'position' }),
    context.l1Public.readContract({ ...binding, functionName: 'disabled' }),
    context.l1Public.getBlockNumber({ cacheTime: 0 }),
    Actions.zone.encryptedDeposit.prepareRecipient(context.l1Public, {
      portalAddress,
      zoneId,
      recipient,
      sender: to,
    }),
    context.l1Public.readContract({
      address: portalAddress,
      abi: Abis.zonePortal,
      functionName: 'calculateDepositFee',
    }),
  ])
  // Retain the legacy prepare checks, with the route in place of immutable router getters.
  const output = input.deposit ? context.contracts.earnShare : context.assets.alternate
  const pool = context.funding?.conversionPool
  assert(
    !disabled &&
      isAddressEqual(terms.portal, portalAddress) &&
      terms.org === (actor === 'operator' ? 2n : 1n) &&
      isAddressEqual(terms.input, token) &&
      isAddressEqual(terms.output, output) &&
      terms.maxInput >= input.amount &&
      terms.checker === zeroAddress &&
      isAddressEqual(terms.recovery, common.tempoRefundRecipient) &&
      position.deposit === input.deposit &&
      isAddressEqual(position.vault.target, common.vault) &&
      isAddressEqual(position.vault.asset, context.contracts.asset) &&
      isAddressEqual(position.vault.engine, context.contracts.engine) &&
      !!pool &&
      isAddressEqual(position.conversion.pool, pool.pool) &&
      position.conversion.customerId === pool.customerId,
    'Earn route does not match this withdrawal',
  )
  const data = encodeOrder(
    { id, ref: actionId, quote: input.minAssets, minNet: input.minOutput, feeCap },
    encrypted,
  )
  return {
    actionId,
    amount: input.amount,
    callbackGas: 10_000_000n,
    chainId: context.deployment.network.chainId,
    data,
    fallbackRecipient,
    fromBlock,
    memo: undefined,
    to,
    token,
    zoneId,
  }
}

/** Reuse the installed vault, gateway and pool on a second, independently sequenced Zone. */
export async function withSecondZone(
  context: E2eZoneContext,
  test: (second: E2eZoneContext) => Promise<void>,
) {
  const env = localRuns.get(context)
  assert(!!env, 'Missing localnet state')
  const { accounts } = env
  const { network, endpoints } = context.deployment
  const pool = context.funding?.conversionPool
  assert(!!endpoints && !!pool, 'Missing shared gateway')
  const cash = context.assets.alternate
  const { earnVault, earnShare } = context.contracts
  const node = await Network.startZone({
    client: Network.createClient(network.rpcUrl, network.chainId),
    initialToken: cash,
    l1Port: Number(new URL(network.rpcUrl).port),
    privateKey: accounts.zoneAdministrator.privateKey,
  })
  try {
    assert(
      node.id !== network.zone.id && node.portal !== network.zone.portal,
      'Expected a different source Portal',
    )
    const chain = {
      ...network.zone,
      id: node.id,
      chainId: node.chainId,
      portal: node.portal,
      rpcUrl: node.rpcUrl,
    }
    const admin = privateKeyToAccount(accounts.zoneAdministrator.privateKey)
    const local = localEndpoints(
      network,
      { ...chain, rpcUrl: node.publicRpcUrl },
      privateKeyToAccount(accounts.deployer.privateKey),
      admin,
    )
    if (context.deployment.access.kind === 'tip403-whitelist') {
      await setAccessEligibility({
        client: context.l1Public,
        deployment: context.deployment,
        target: node.portal,
        allowed: true,
        wallet: context.actors.accessAdministrator.wallet,
      })
    }
    for (const token of [earnShare, network.pathUsd]) {
      await local.enable(token)
      await Network.waitForToken(node.publicRpcUrl, token)
    }
    const user = await local.earn(
      endpoints.address,
      earnVault,
      pool.pool,
      pool.customerId,
      cash,
      earnShare,
      1n,
      context.user.address,
    )
    await local.setupIdentity([endpoints.address], [context.user.address])
    await local.apply([
      ...local.org(1n, [context.user.address]),
      local.policy(1n, context.user.address, [cash, network.pathUsd], true, false),
      local.policy(1n, endpoints.address, [cash, earnShare]),
    ])
    const second = createE2eContext({
      deployment: {
        ...context.deployment,
        network: { ...network, zone: chain },
        endpoints: { ...endpoints, user },
      },
      environment: environmentDefinitions.local,
      zoneSubmissionRpcUrl: node.publicRpcUrl,
      localZoneProofRpcUrl: node.publicRpcUrl,
      privateKeys: {
        user: accounts.user.privateKey,
        operator: accounts.deployer.privateKey,
        outsider: accounts.outsider.privateKey,
        accessAdministrator: accounts.accessAdministrator.privateKey,
      },
    })
    requireE2eZone(second)
    await test(second)
  } finally {
    await node.container.stop()
  }
}
