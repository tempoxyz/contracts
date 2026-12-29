import {
  isAddressEqual,
  keccak256,
  parseAbi,
  parseEventLogs,
  toFunctionSelector,
  zeroAddress,
  zeroHash,
  type Address,
  type Hex,
  type Log,
  type PrivateKeyAccount,
} from 'viem'
import { generatePrivateKey, privateKeyToAccount } from 'viem/accounts'
import { Actions } from 'viem/tempo'
import { bridgeCardEndpointAbi, zoneRouterAbi } from '@tempoxyz/contracts/abis'
import { portalDeposit } from '../../../modules/zone/delivery.js'
import { cardTerms, encodeInstruction, type Recipient } from '../../../endpoints/interface.js'
import {
  identity,
  localEndpoints,
  type LocalChain,
  type LocalZone,
} from '../../../endpoints/local.js'
import type { EarnTarget, Prepared, Program, RouterFlowsTarget } from './targets.js'
import { assert, cardSpent, pathUsd, revertData, tempoSpendAbi } from './support.js'

/** ZonePortal.setZoneGasRate units: one makes a deposit cost 0.1, the smallest nonzero fee. */
const DEPOSIT_RATE = 1n
const BOUNCEBACK_GAS = 500_000n
const portalAdminAbi = parseAbi([
  'function setZoneGasRate(uint128 rate)',
  'function setBouncebackGas(uint64 gas)',
  'function setGateway(address gateway, bool on)',
])

type HolderClient = Awaited<ReturnType<Prepared['zoneClient']>>
type LocalFixture = ReturnType<typeof localEndpoints>

// The generic metadata helper drops the caller. T15 requires an authorized reader on the Zone.
export async function requireRevoked(client: HolderClient, account: Address, accessKey: Address) {
  const key = await client.readContract({
    ...Actions.accessKey.getMetadata.call({ account, accessKey }),
    account,
  })
  assert(key.isRevoked, 'Revoke card grants before enabling holder withdrawals')
}

export async function retireKey(client: HolderClient, account: Address, accessKey: Address) {
  await client.accessKey.revokeSync({ accessKey, feeToken: pathUsd })
  await requireRevoked(client, account, accessKey)
}

async function setDepositRate(local: LocalFixture, portal: Address, rate = DEPOSIT_RATE) {
  await local.portalAdmin.writeContractSync({
    address: portal,
    abi: portalAdminAbi,
    functionName: 'setZoneGasRate',
    args: [rate],
    throwOnReceiptRevert: true,
  })
}

/** Prices deposits and failed returns, so no payment, change or minimum passes only at zero fees. */
async function priceReturns(local: LocalFixture, portal: Address) {
  await setDepositRate(local, portal)
  await local.portalAdmin.writeContractSync({
    address: portal,
    abi: portalAdminAbi,
    functionName: 'setBouncebackGas',
    args: [BOUNCEBACK_GAS],
    throwOnReceiptRevert: true,
  })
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
  const route = (input: Address) => local.route(1n, input, input, recovery)
  // The payment token follows from the vault and pool. `check` reads it back.
  const terms = (input: Address, earn: Address = zeroAddress, pool: Address = zeroAddress) => ({
    route: route(input),
    programId: program.spenderId,
    destination: program.settlement,
    vault: earn,
    pool,
    version: zeroHash,
  })
  const stableTerms = cardTerms({
    program: program.spenderId,
    destination: program.settlement,
    vault: zeroAddress,
    pool: zeroAddress,
  })
  const { cards: card, cardRoutes } = await local.deployEndpoints({
    spenderFactory: program.factory,
    cards: [
      terms(pathUsd),
      ...(vault ? [terms(vault.earnShare, vault.vault)] : []),
      ...(vault && flows ? [terms(vault.earnShare, vault.vault, flows.pool)] : []),
    ],
  })
  const [stable, shares, converted] = cardRoutes
  assert(!!stable && !!shares === !!vault, 'Missing card routes')
  const tokens = [
    pathUsd,
    ...(vault ? [vault.earnShare] : []),
    ...(flows ? [flows.privateAsset] : []),
  ]
  // Fresh org: only the checked card endpoint is reachable while an Outbox grant exists.
  const peer = privateKeyToAccount(generatePrivateKey()).address
  // Another cardholder's org. Like the first, it accepts the endpoint's deposits for its own change.
  const neighbor = privateKeyToAccount(generatePrivateKey())
  const permissions = [
    ...local.org(1n, [holder]),
    ...local.org(2n, [peer]),
    ...local.org(3n, [neighbor.address]),
    local.policy(3n, card, tokens, true, false),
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
      r.privateAsset,
      earn.earnShare,
      1n,
      recovery,
    )
    const cash = await local.configure(
      'BridgeCardEndpoint',
      card,
      route(r.privateAsset),
      stableTerms,
      zeroHash,
    )
    await local.admit(r.pool, card)
    assert(!!converted, 'Missing converted card route')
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
  const clone = await local.wallet.readContract({
    address: card,
    abi: bridgeCardEndpointAbi,
    functionName: 'cloneOf',
    args: [program.spenderId],
  })
  assert(isAddressEqual(clone, program.clone), 'Unexpected program clone')
  async function check(
    id: Hex,
    token: Address,
    currency: Address,
    target: Address = zeroAddress,
    pool: Address = zeroAddress,
  ) {
    const binding = { address: card, abi: bridgeCardEndpointAbi, args: [id] } as const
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
        isAddressEqual(terms.recovery, recovery) &&
        isAddressEqual(terms.input, token) &&
        isAddressEqual(terms.output, token) &&
        payment.spenderId === program.spenderId &&
        isAddressEqual(payment.token, currency) &&
        isAddressEqual(payment.destination, program.settlement) &&
        isAddressEqual(payment.vault.target, target) &&
        isAddressEqual(payment.pool, pool),
      'Unexpected card funding route',
    )
  }
  await check(stable, pathUsd, pathUsd)
  if (shares && vault) await check(shares, vault.earnShare, vault.asset, vault.vault)
  if (extra && flows && vault) {
    await check(extra.cash, flows.privateAsset, flows.privateAsset)
    await check(extra.converted, vault.earnShare, flows.privateAsset, vault.vault, flows.pool)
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
    assert(keys.length === (vault ? 2 : 1), 'Unexpected card grants')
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

  await priceReturns(local, zone.portal)

  // The operator holds the only switch, and this Portal has no direct returns to switch to.
  const returns = { address: card, abi: bridgeCardEndpointAbi, args: [zone.portal] } as const
  const refused = await local.wallet
    .simulateContract({ ...returns, functionName: 'activateReturns' })
    .then(
      () => undefined,
      (error: unknown) => error,
    )
  assert(
    revertData(refused) === toFunctionSelector('ReturnsUnavailable()') &&
      !(await local.wallet.readContract({ ...returns, functionName: 'returnsActive' })),
    'Activated returns this Portal does not have',
  )

  /** An instruction for another endpoint of this fixture, such as the Earn gateway. */
  const encode = (terms: Parameters<typeof encodeInstruction>[0], recipient: Recipient) =>
    encodeInstruction(terms, recipient)
  const { instruction, funding } = cardInstructions({
    client: local.wallet,
    card,
    holder,
    zone,
    settlement: program.settlement,
    route: ({ input, converted }) =>
      converted
        ? extra?.converted
        : isAddressEqual(input, pathUsd)
          ? stable
          : vault && isAddressEqual(input, vault.earnShare)
            ? shares
            : extra?.cash,
  })

  /** Admits the holder on another Zone of the same L1 and registers this program's route there. */
  async function addZone(next: LocalZone & { id: number }) {
    const other = localEndpoints(network, next, operator, admin)
    const id = await other.configure(
      'BridgeCardEndpoint',
      card,
      other.route(1n, pathUsd, pathUsd, recovery),
      stableTerms,
      zeroHash,
    )
    await other.setupIdentity([card])
    await other.apply([
      ...other.org(1n, [holder]),
      other.policy(1n, holder, [pathUsd], true, false),
      other.policy(1n, card, [pathUsd]),
    ])
    await priceReturns(other, next.portal)
    return {
      stable: id,
      ...cardInstructions({
        client: other.wallet,
        card,
        holder,
        zone: next,
        settlement: program.settlement,
        route: () => id,
      }),
    }
  }

  /** Admits the program's own router again, for the holder's org only, as a rollback would. */
  async function enableRouter() {
    const { blockNumber } = await local.portalAdmin.writeContractSync({
      address: zone.portal,
      abi: portalAdminAbi,
      functionName: 'setGateway',
      args: [program.router, true],
      throwOnReceiptRevert: true,
    })
    await local.registrar.zone.waitForTempoBlock({
      tempoBlockNumber: blockNumber,
      timeout: 60_000,
      pollingInterval: 200,
    })
    await local.apply([local.policy(1n, program.router, [pathUsd])])
  }

  return {
    card,
    peer,
    neighbor,
    stable,
    shares,
    extra,
    instruction,
    encode,
    enableHolderFlows,
    releaseHolder,
    funding,
    addZone,
    enableRouter,
    setDepositRate: (rate?: bigint) => setDepositRate(local, zone.portal, rate),
  }
}

type Funding = {
  id: Hex
  input: Address
  amount: bigint
  payment: bigint
  feeCap: bigint
  change: bigint
}
type Payment = Omit<Funding, 'id'> & {
  ref: Hex
  destination?: Address
  converted?: boolean
  /** Name a route this endpoint never registered. The endpoint must refuse the instruction. */
  misrouted?: boolean
  /** Who the change is encrypted to: the holder, unless given. The endpoint does not check. */
  recipient?: Address
}

/** Builds one Zone's card instructions and remembers the terms each reference was signed with. */
function cardInstructions(options: {
  client: LocalFixture['wallet']
  card: Address
  holder: Address
  zone: { id: number; portal: Address }
  settlement: Address
  route: (payment: Payment) => Hex | undefined
}) {
  const { client, card, holder, zone, settlement } = options
  const authorized = new Map<Hex, Funding>()
  async function instruction(terms: Payment) {
    const { input, amount, payment, ref, feeCap, change, destination = settlement } = terms
    const id = options.route(terms)
    assert(id !== undefined, 'Missing funding route')
    // No payee field exists. A different destination needs a different, unconfigured route.
    const allowed = isAddressEqual(destination, settlement) && !terms.misrouted
    const recipient = await Actions.zone.encryptedDeposit.prepareRecipient(client, {
      recipient: terms.recipient ?? holder,
      sender: card,
      portalAddress: zone.portal,
      zoneId: zone.id,
    })
    const data = encodeInstruction(
      {
        route: allowed ? id : keccak256(destination),
        ref,
        payment,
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
    }
    return data
  }
  return { instruction, funding: (ref: Hex) => authorized.get(ref) }
}

export function cardGateway(t: Prepared) {
  return t.endpoints?.card ?? t.program.router
}
export function paymentTarget(t: Prepared) {
  return t.endpoints ? t.program.clone : t.program.program
}

/** The card endpoint's one Settled event: input withdrawn, change returned, and the program's clone. */
export function endpointPaid(logs: readonly Log[], endpoint: Address, clone: Address) {
  const events = parseEventLogs({
    abi: bridgeCardEndpointAbi,
    eventName: 'Settled',
    logs: logs.filter((log) => isAddressEqual(log.address, endpoint)),
  })
  assert(events.length === 1, 'One endpoint settlement')
  const { id, ref, zoneDepositHash, input, output } = events[0]!.args
  assert(zoneDepositHash !== zeroHash && output > 0n, 'Every card payment returns change')
  return { id, ref, zoneDepositHash, used: input - output, change: output, clone, spender: clone }
}

/** On the shared path, reconcile the endpoint's debit against the program clone's own evidence. */
export function privatePayment(t: Prepared, logs: readonly Log[], ref: Hex) {
  const { program, endpoints } = t
  if (!endpoints) return cardSpent(logs, program.program, ref, program.clone)
  const paid = endpointPaid(logs, endpoints.card, program.clone)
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
  return {
    isPrivate: isAddressEqual(e.from, endpoints.card),
    payer: e.from,
    sharesUsed: e.sharesBurned,
    amount: e.amount,
  }
}
