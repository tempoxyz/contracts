import { isAddressEqual, maxUint128, parseAbi, zeroHash, type Address, type Hex } from 'viem'
import { privateKeyToAccount } from 'viem/accounts'
import { Abis, Actions } from 'viem/tempo'
import { setAccessEligibility } from '@tempoxyz/contracts/deployments/operations'
import { earnEndpointAbi, zonePortalAbi } from '@tempoxyz/contracts/abis'
import { zonePortalRole } from '@tempoxyz/contracts/tempo/zone'
import { minimumPrivateOutput } from '../harness/support/slippage.js'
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
import { bounceReserve, encodeInstruction, randomId } from './interface.js'

export type EarnTargets = {
  address: Address
  user: { deposit: Hex; redeem: Hex }
  userRecovery: Address
  operator: { deposit: Hex; redeem: Hex }
}

// Keep ephemeral administrator keys out of the serialized fixture manifest.
const localRuns = new WeakMap<
  E2eContext,
  { environment: Environment.State; local: ReturnType<typeof localEndpoints> }
>()

/** The first Zone's fixture: endpoint operator, Portal administrator and identity registrar. */
export function localFixture(context: E2eContext) {
  const run = localRuns.get(context)
  assert(!!run, 'Missing localnet state')
  return run
}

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
  // A pool customer's credit belongs to one org on one Portal, so the second org gets its own ID.
  const terms = (org: bigint, recovery: Address, customerId: Hex) =>
    local.vaultRoutes(earnVault, conversion.pool, customerId, cash, earnShare, org, recovery)
  const { earn: address, earnRoutes: ids } = await local.deployEndpoints({
    earn: [
      ...terms(1n, user.address, conversion.customerId),
      ...terms(2n, operator.address, randomId()),
    ],
  })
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
  const routes = {
    address,
    user: { deposit: ids[0]!, redeem: ids[1]! },
    userRecovery: user.address,
    operator: { deposit: ids[2]!, redeem: ids[3]! },
  }
  await local.setupIdentity([address], [user.address, operator.address])
  const tokens = [network.pathUsd, cash, earnShare]
  // The third-party case crosses orgs. Each org chooses the same gateway but keeps its own recovery.
  await local.apply([
    ...local.org(1n, [user.address, outsider.address]),
    ...local.org(2n, [operator.address]),
    local.policy(1n, user.address, tokens, true, false),
    local.policy(2n, operator.address, tokens, true, false),
    local.policy(1n, address, [cash, earnShare]),
    local.policy(2n, address, [cash, earnShare]),
    // Let TIP-403 (not a missing org edge) decide the existing ineligible-transfer case.
    local.identityCall({
      abi: local.identityAbi,
      functionName: 'setEdge',
      args: [1n, 1n, [earnShare], true],
    }),
  ])
  localRuns.set(context, { environment, local })
  return routes
}

export function earnGateway(context: E2eZoneContext) {
  return context.deployment.endpoints?.address ?? context.contracts.earnRouter
}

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
  input: { deposit: boolean; amount: bigint; grossPreview: bigint; minAssets: bigint },
): Promise<Actions.earn.privateDeposit.prepare.ReturnValue> {
  const endpoints = context.deployment.endpoints!
  const { gateway: to, zoneId, portalAddress, recipient, fallbackRecipient } = common
  // The fixture always signs a self fallback. A refund address is not evidence of org membership.
  const actor = isAddressEqual(fallbackRecipient, context.operator.address) ? 'operator' : 'user'
  assert(isAddressEqual(fallbackRecipient, context[actor].address), 'No route for this signer')
  const id = input.deposit ? endpoints[actor].deposit : endpoints[actor].redeem
  const token = input.deposit ? context.assets.alternate : context.contracts.earnShare
  const actionId = randomId()
  const binding = { address: to, abi: earnEndpointAbi, args: [id] } as const
  const portal = { address: portalAddress, abi: zonePortalAbi } as const
  const output = input.deposit ? context.contracts.earnShare : context.assets.alternate
  const [terms, position, disabled, fromBlock, encrypted, feeCap, reserve, admitted] =
    await Promise.all([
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
      bounceReserve(context.l1Public, portalAddress),
      context.l1Public.readContract({
        ...portal,
        functionName: 'hasRole',
        args: [common.tempoRefundRecipient, zonePortalRole.account],
      }),
    ])
  // Retain the legacy prepare checks, with the route in place of immutable router getters.
  const pool = context.funding?.conversionPool
  assert(
    admitted &&
      !disabled &&
      isAddressEqual(terms.portal, portalAddress) &&
      terms.org === (actor === 'operator' ? 2n : 1n) &&
      isAddressEqual(terms.input, token) &&
      isAddressEqual(terms.output, output) &&
      terms.maxInput >= input.amount &&
      isAddressEqual(terms.recovery, common.tempoRefundRecipient) &&
      position.deposit === input.deposit &&
      isAddressEqual(position.vault.target, common.vault) &&
      isAddressEqual(position.vault.asset, context.contracts.asset) &&
      isAddressEqual(position.vault.engine, context.contracts.engine) &&
      !!pool &&
      isAddressEqual(position.conversion.pool, pool.pool) &&
      // Each route's org owns its pool customer. The endpoint refuses one another org registered.
      position.conversion.customerId !== zeroHash,
    'Earn route does not match this withdrawal',
  )
  // Conversion fills exactly at par, so the only bound is the net return. A deposit's vault assets
  // equal its input: carry an unmeetable asset minimum as an unmeetable share one. A redemption's
  // gross return is its vault assets, so its asset minimum is a net minimum after the fee cap.
  const preview = minimumPrivateOutput(input.grossPreview, feeCap, reserve)
  const assetFloor = input.minAssets > feeCap ? input.minAssets - feeCap : 0n
  const minNet = input.deposit
    ? input.minAssets > input.amount
      ? maxUint128
      : preview
    : preview > assetFloor
      ? preview
      : assetFloor
  // Encrypt the return for the holder's own account; the endpoint does not check the recipient.
  const data = encodeInstruction(
    { route: id, ref: actionId, payment: 0n, minNet, feeCap },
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
  test: (second: E2eZoneContext, peer: E2eZoneContext) => Promise<void>,
) {
  const { accounts } = localFixture(context).environment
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
    const recovery = context.operator.address
    const user = await local.earn(
      endpoints.address,
      earnVault,
      pool.pool,
      // Org numbers are local to a Zone. This Zone's org 1 is another org and needs its own customer.
      randomId(),
      cash,
      earnShare,
      1n,
      recovery,
    )
    const holders = [context.user.address, context.outsider.address]
    await local.setupIdentity([endpoints.address], [...holders, recovery])
    await local.apply([
      ...local.org(1n, holders),
      // This org does not admit incoming Earn returns.
      ...local.org(2n, [recovery]),
      ...holders.map((holder) => local.policy(1n, holder, [cash, network.pathUsd], true, false)),
      local.policy(1n, endpoints.address, [cash, earnShare]),
    ])
    await local.portalAdmin.writeContractSync({
      address: node.portal,
      abi: parseAbi(['function setZoneGasRate(uint128)']),
      functionName: 'setZoneGasRate',
      args: [1n],
      throwOnReceiptRevert: true,
    })
    const holder = (peer: boolean) =>
      createE2eContext({
        deployment: {
          ...context.deployment,
          network: { ...network, zone: chain },
          endpoints: { ...endpoints, user, userRecovery: recovery },
        },
        environment: environmentDefinitions.local,
        zoneSubmissionRpcUrl: node.publicRpcUrl,
        localZoneProofRpcUrl: node.publicRpcUrl,
        privateKeys: {
          user: (peer ? accounts.outsider : accounts.user).privateKey,
          operator: accounts.deployer.privateKey,
          outsider: (peer ? accounts.user : accounts.outsider).privateKey,
          accessAdministrator: accounts.accessAdministrator.privateKey,
        },
      })
    const second = holder(false)
    const peer = holder(true)
    requireE2eZone(second)
    requireE2eZone(peer)
    await test(second, peer)
  } finally {
    await node.container.stop()
  }
}
