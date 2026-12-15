import {
  encodeAbiParameters,
  encodeFunctionData,
  isAddressEqual,
  keccak256,
  parseAbi,
  parseAbiParameters,
  parseEventLogs,
  zeroAddress,
  zeroHash,
  type Address,
  type Hex,
  type Log,
  type PrivateKeyAccount,
} from 'viem'
import { generatePrivateKey, privateKeyToAccount } from 'viem/accounts'
import { Actions } from 'viem/tempo'
import { zoneRouterAbi } from '@tempoxyz/contracts/abis'
import { portalDeposit } from '../../../modules/zone/delivery.js'
import { encodeOrder, randomId, withdrawalCalls } from '../../../endpoints/interface.js'
import {
  identity,
  localEndpoints,
  type LocalChain,
  type LocalZone,
} from '../../../endpoints/local.js'
import type { EarnTarget, Prepared, Program, RouterFlowsTarget } from './targets.js'
import {
  assert,
  cardSpent,
  pathUsd,
  tempoSpendAbi,
  withdrawalRequested,
  CALLBACK_GAS,
} from './support.js'

export const paidAbi = parseAbi([
  'event Paid(bytes32 indexed id, bytes32 indexed ref, address indexed clone, uint256 used, uint256 change, bytes32 zoneDepositHash)',
  'function confirm(bytes32 id, bytes32 digest)',
  'function disabled(bytes32 id) view returns (bool)',
  'function route(bytes32 id) view returns ((address portal,uint64 org,address input,address output,address recovery,address checker,uint128 maxInput))',
  'function program(bytes32 id) view returns ((bytes32 id,address destination,address token,address clone,address handler,address delegator,(address target,address asset,address engine) vault,(address pool,bytes32 customerId,address oracle,uint256 par) conversion))',
])

type HolderClient = Awaited<ReturnType<Prepared['zoneClient']>>

// The generic metadata helper drops the caller. T15 requires an authorized reader on the Zone.
export async function requireRevoked(client: HolderClient, account: Address, accessKey: Address) {
  const key = await client.readContract({
    ...Actions.accessKey.getMetadata.call({ account, accessKey }),
    account,
  })
  assert(key.isRevoked, 'Revoke card grants before enabling holder withdrawals')
}

/** Same local program, vault, pool and recipients. Only the three private entry points change. */
export async function setupCards(
  network: LocalChain,
  zone: LocalZone & { id: number },
  operator: PrivateKeyAccount,
  admin: PrivateKeyAccount,
  program: Program & { programWallet: Address },
  holder: Address,
  recovery: Address,
  vault?: EarnTarget,
  flows?: RouterFlowsTarget,
) {
  const local = localEndpoints(network, zone, operator, admin)
  const card = await local.deploy('BridgeCardEndpoint', operator.address, program.factory)
  const route = (input: Address) => local.route(1n, input, input, recovery, operator.address)
  const bind = (input: Address, token: Address, earn: Address = zeroAddress) =>
    local.configure('BridgeCardEndpoint', card, 'registerProgram', [
      route(input),
      program.spenderId,
      program.settlement,
      token,
      earn,
      zeroHash,
    ])
  const stable = await bind(pathUsd, pathUsd)
  const shares = vault ? await bind(vault.earnShare, vault.asset, vault.vault) : undefined
  const tokens = [
    pathUsd,
    ...(vault ? [vault.earnShare] : []),
    ...(flows ? [flows.privateAsset] : []),
  ]
  // Fresh org: only the checked card endpoint is reachable while an Outbox grant exists.
  const peer = privateKeyToAccount(generatePrivateKey()).address
  const permissions = [
    ...local.org(1n, [holder]),
    ...local.org(2n, [peer]),
    local.policy(1n, holder, tokens, true, false),
    // Merchant refunds are inbound deposits, independent of holder withdrawals.
    local.policy(
      1n,
      program.programWallet,
      flows ? [pathUsd, flows.privateAsset] : [pathUsd],
      true,
      false,
    ),
    local.policy(1n, card, tokens),
  ]
  const more = async (earn: EarnTarget, r: RouterFlowsTarget) => {
    const gateway = await local.deploy('EarnEndpoint', operator.address)
    await local.admit(r.pool, gateway)
    const positions = await local.earn(
      gateway,
      earn.vault,
      r.pool,
      randomId(),
      r.privateAsset,
      earn.earnShare,
      1n,
      recovery,
    )
    const cash = await bind(r.privateAsset, r.privateAsset)
    await local.admit(r.pool, card)
    const converted = await local.configure(
      'BridgeCardEndpoint',
      card,
      'registerConvertedProgram',
      [
        route(earn.earnShare),
        program.spenderId,
        program.settlement,
        r.privateAsset,
        earn.vault,
        r.pool,
        randomId(),
        zeroHash,
      ],
    )
    // The peer can receive Earn returns; only the payer's permissions should decide this request.
    permissions.push(local.policy(2n, gateway, [r.privateAsset], true, false))
    return { gateway, ...positions, cash, converted }
  }
  const extra = flows && vault ? await more(vault, flows) : undefined
  // The Portal can serve other orgs using Earn or sends. This funding org permits neither.
  await local.setupIdentity(extra && flows ? [card, extra.gateway, flows.router] : [card])
  await local.apply(permissions)

  // The legacy preflight predates these deployments. Read the actual payer and funding policy.
  const portal = {
    address: zone.portal,
    abi: parseAbi([
      'function isIdentityEnforced() view returns (bool)',
      'function isGatewayOpen() view returns (bool)',
      'function hasRole(address account, uint8 role) view returns (bool)',
    ]),
  } as const
  const org = { address: identity, abi: local.identityAbi } as const
  const [enforced, open, admitted, legacy, member] = await Promise.all([
    local.wallet.readContract({ ...portal, functionName: 'isIdentityEnforced' }),
    local.wallet.readContract({ ...portal, functionName: 'isGatewayOpen' }),
    local.wallet.readContract({ ...portal, functionName: 'hasRole', args: [card, 3] }),
    local.wallet.readContract({ ...portal, functionName: 'hasRole', args: [program.router, 3] }),
    local.registrar.readContract({ ...org, functionName: 'orgOf', args: [holder] }),
  ])
  assert(enforced && !open && admitted && !legacy && member === 1n, 'Unexpected card admission')
  async function check(id: Hex, token: Address, currency: Address, target: Address = zeroAddress) {
    const binding = { address: card, abi: paidAbi, args: [id] } as const
    const [terms, payment, disabled, policy, edge, peerEdge, [deposit, withdraw]] =
      await Promise.all([
        local.wallet.readContract({ ...binding, functionName: 'route' }),
        local.wallet.readContract({ ...binding, functionName: 'program' }),
        local.wallet.readContract({ ...binding, functionName: 'disabled' }),
        local.registrar.readContract({ ...org, functionName: 'l1Policy', args: [1n, token] }),
        local.registrar.readContract({ ...org, functionName: 'edge', args: [1n, 1n, token] }),
        local.registrar.readContract({ ...org, functionName: 'edge', args: [1n, 2n, token] }),
        local.registrar.readContract({ ...org, functionName: 'l1Target', args: [1n, card, token] }),
      ])
    assert(
      !disabled &&
        !policy.openWithdrawal &&
        !edge &&
        !peerEdge &&
        deposit &&
        withdraw &&
        terms.org === 1n &&
        isAddressEqual(terms.portal, zone.portal) &&
        isAddressEqual(terms.checker, operator.address) &&
        isAddressEqual(terms.recovery, recovery) &&
        isAddressEqual(terms.input, token) &&
        isAddressEqual(terms.output, token) &&
        payment.id === program.spenderId &&
        isAddressEqual(payment.clone, program.clone) &&
        isAddressEqual(payment.token, currency) &&
        isAddressEqual(payment.destination, program.settlement) &&
        isAddressEqual(payment.vault.target, target),
      'Unexpected card funding route',
    )
  }
  await check(stable, pathUsd, pathUsd)
  if (shares && vault) await check(shares, vault.earnShare, vault.asset, vault.vault)
  if (extra && flows && vault) {
    await check(extra.cash, flows.privateAsset, flows.privateAsset)
    await check(extra.converted, vault.earnShare, flows.privateAsset, vault.vault)
    const spender = (address: Address) =>
      local.wallet.readContract({
        address: flows.router,
        abi: zoneRouterAbi,
        functionName: 'isSpender',
        args: [address],
      })
    assert(
      (await spender(flows.sendSpender)) && !(await spender(program.program)),
      'Expected a send-only router',
    )
  }

  // Only after all fixture requests have settled or bounced and the delegated keys are revoked.
  async function enableHolderFlows(client: HolderClient, keys: readonly Address[]) {
    assert(
      extra && flows && vault && keys.length === 2 && new Set(keys).size === 2,
      'Missing card grants',
    )
    for (const key of keys) await requireRevoked(client, holder, key)
    const pair = [flows.privateAsset, vault.earnShare]
    await local.apply([local.policy(1n, extra.gateway, pair), local.policy(1n, flows.router, pair)])
  }

  async function releaseHolder(client: HolderClient, keys: readonly Address[]) {
    assert(keys.length === (vault ? 2 : 1) && prepared.size === 0, 'Outstanding card requests')
    for (const key of keys) await requireRevoked(client, holder, key)
    await local.apply([
      local.identityCall({ abi: local.identityAbi, functionName: 'removeMember', args: [holder] }),
    ])
    assert(
      (await local.registrar.readContract({ ...org, functionName: 'orgOf', args: [holder] })) ===
        0n,
      'Expected to leave the funding org',
    )
    for (const key of keys) await requireRevoked(client, holder, key)
  }

  // This is the fixture's payment authority. Only orders it prepared for the holder can be confirmed.
  type Funding = {
    id: Hex
    input: Address
    amount: bigint
    payment: bigint
    feeCap: bigint
    change: bigint
  }
  const prepared = new Map<Hex, Funding>()
  const authorized = new Map<Hex, Funding>()
  async function order(terms: {
    input: Address
    amount: bigint
    payment: bigint
    ref: Hex
    feeCap: bigint
    change: bigint
    destination?: Address
    converted?: boolean
  }) {
    const {
      input,
      amount,
      payment,
      ref,
      feeCap,
      change,
      destination = program.settlement,
      converted,
    } = terms
    const id = converted
      ? extra?.converted
      : isAddressEqual(input, pathUsd)
        ? stable
        : vault && isAddressEqual(input, vault.earnShare)
          ? shares
          : extra?.cash
    assert(id !== undefined, 'Missing funding route')
    // No payee field exists. A different destination needs a different, unconfigured route.
    const allowed = isAddressEqual(destination, program.settlement)
    // The checker constructs the ciphertext itself. A payer cannot supply an opaque redirect.
    const recipient = await Actions.zone.encryptedDeposit.prepareRecipient(local.wallet, {
      recipient: holder,
      sender: card,
      portalAddress: zone.portal,
      zoneId: zone.id,
    })
    const data = encodeOrder(
      {
        id: allowed ? id : keccak256(destination),
        ref,
        quote: payment,
        feeCap,
        minNet: change - feeCap,
      },
      recipient,
    )
    if (allowed) {
      // Keep the route and payment fixed even if a bounced attempt needs a new ciphertext.
      const prior = authorized.get(ref)
      const funding = { id, input, amount, payment, feeCap, change }
      assert(
        !prior ||
          (prior.id === id &&
            isAddressEqual(prior.input, input) &&
            prior.amount === amount &&
            prior.payment === payment &&
            prior.change === change &&
            prior.feeCap === feeCap),
        'Authorization terms changed',
      )
      authorized.set(ref, funding)
      prepared.set(data, funding)
    }
    return data
  }

  async function confirm(receipt: { logs: Log[]; transactionHash: Hex }) {
    const request = withdrawalRequested(receipt)
    const terms = prepared.get(request.data)
    if (!terms) return
    assert(
      isAddressEqual(request.sender, holder) &&
        isAddressEqual(request.to, card) &&
        isAddressEqual(request.token, terms.input) &&
        request.amount === terms.amount,
      'Mismatched card withdrawal',
    )
    // The outbox event omits the fallback. Match both signed calls, not just the event or reference.
    const tx = await local.registrar.getTransaction({ hash: receipt.transactionHash })
    const calls = withdrawalCalls(
      {
        token: terms.input,
        to: card,
        amount: terms.amount,
        callbackGas: CALLBACK_GAS,
        fallbackRecipient: holder,
        data: request.data,
      },
      request.fee,
    )
    assert(
      tx.hash === receipt.transactionHash &&
        isAddressEqual(tx.from, holder) &&
        tx.calls?.length === 2 &&
        calls.every(
          (call, index) =>
            isAddressEqual(call.to, tx.calls![index].to!) && call.data === tx.calls![index].data,
        ),
      'Unexpected payer, fallback, or call sequence',
    )
    prepared.delete(request.data)
    const callback = encodeFunctionData({
      abi: zoneRouterAbi,
      functionName: 'onWithdrawalReceived',
      args: [zone.id, zone.portal, request.senderTag, request.token, request.amount, request.data],
    })
    const digest = keccak256(
      encodeAbiParameters(parseAbiParameters('uint256, address, bytes32'), [
        BigInt(network.chainId),
        card,
        keccak256(callback),
      ]),
    )
    try {
      return await local.wallet.writeContractSync({
        address: card,
        abi: paidAbi,
        functionName: 'confirm',
        args: [terms.id, digest],
        gas: 1_000_000n,
        throwOnReceiptRevert: true,
      })
    } catch {
      // The write may have landed. Always reconcile the source withdrawal; never resubmit on an RPC error.
      console.warn(
        `Confirmation unverified for ${receipt.transactionHash}; checking Portal outcome`,
      )
      return undefined
    }
  }
  return {
    card,
    peer,
    shares,
    extra,
    order,
    confirm,
    enableHolderFlows,
    releaseHolder,
    funding: (ref: Hex) => authorized.get(ref),
  }
}

export function cardGateway(t: Prepared) {
  return t.endpoints?.card ?? t.program.router
}
export function paymentTarget(t: Prepared) {
  return t.endpoints ? t.program.clone : t.program.program
}

export function endpointPaid(logs: readonly Log[], endpoint: Address) {
  const events = parseEventLogs({
    abi: paidAbi,
    eventName: 'Paid',
    logs: logs.filter((log) => isAddressEqual(log.address, endpoint)),
  })
  assert(events.length === 1, 'One endpoint payment')
  const event = events[0]!.args
  assert(
    (event.zoneDepositHash === zeroHash) === (event.change === 0n),
    'Inconsistent change deposit',
  )
  return { ...event, spender: event.clone }
}

/** On the shared path, reconcile the endpoint's debit against the program clone's own evidence. */
export function privatePayment(t: Prepared, logs: readonly Log[], ref: Hex) {
  const { program, endpoints } = t
  if (!endpoints) return cardSpent(logs, program.program, ref, program.clone)
  const paid = endpointPaid(logs, endpoints.card)
  const executed = parseEventLogs({
    abi: tempoSpendAbi,
    eventName: 'TempoSpendExecuted',
    args: { ref },
    logs: logs.filter((log) => isAddressEqual(log.address, program.clone)),
  })
  assert(
    executed.length === 1 && paid.ref === ref && isAddressEqual(paid.clone, program.clone),
    'One matching program execution',
  )
  const e = executed[0]!.args
  const funding = endpoints.funding(ref)
  assert(
    funding && funding.id === paid.id && paid.used + paid.change === funding.amount,
    'Wrong funding route or withdrawal amount',
  )
  const converted = paid.id === endpoints.extra?.converted
  const shares = paid.id === endpoints.shares
  const currency = converted ? t.routerFlows?.privateAsset : shares ? t.earn?.asset : funding.input
  assert(
    currency &&
      isAddressEqual(e.token, currency) &&
      isAddressEqual(e.from, endpoints.card) &&
      isAddressEqual(e.destination, program.settlement) &&
      e.amount === funding.payment &&
      e.amount === e.fromStable + e.fromVault &&
      (shares
        ? e.fromStable === 0n && e.sharesBurned === paid.used
        : e.fromVault === 0n && e.sharesBurned === 0n && (converted || e.fromStable === paid.used)),
    'Program execution does not match the authorized payment',
  )
  if (paid.change !== 0n) {
    const deposit = portalDeposit(logs, {
      portal: t.zone.portal,
      sender: endpoints.card,
      token: funding.input,
      hash: paid.zoneDepositHash,
      gross: paid.change,
    })
    assert(
      deposit.fee <= funding.feeCap && deposit.netAmount >= funding.change - funding.feeCap,
      'Private change does not match the authorized return',
    )
  } else assert(funding.change === 0n, 'Missing required change')
  return {
    isPrivate: isAddressEqual(e.from, endpoints.card),
    payer: e.from,
    sharesUsed: e.sharesBurned,
    amount: e.amount,
  }
}
