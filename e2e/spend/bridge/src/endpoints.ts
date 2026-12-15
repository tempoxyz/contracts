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
import { Actions } from 'viem/tempo'
import { zoneRouterAbi } from '@tempoxyz/contracts/abis'
import { encodeOrder, randomId, withdrawalCalls } from '../../../endpoints/interface.js'
import { localEndpoints, type LocalChain, type LocalZone } from '../../../endpoints/local.js'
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
])

/** Same local program, vault, pool and recipients. Only the three private entry points change. */
export async function setupCards(
  network: LocalChain,
  zone: LocalZone & { id: number },
  operator: PrivateKeyAccount,
  admin: PrivateKeyAccount,
  program: Program,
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
  const permissions = [
    ...local.org(1n, [holder]),
    local.policy(1n, holder, tokens, true, false),
    local.policy(1n, card, tokens),
    // The existing unrestricted-withdrawal test exercises the access key, not an org denylist.
    local.identityCall({
      abi: local.identityAbi,
      functionName: 'setL1Policy',
      args: [1n, [pathUsd], { openDeposit: false, openWithdrawal: true }],
    }),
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
    permissions.push(
      local.policy(1n, gateway, [r.privateAsset, earn.earnShare]),
      local.policy(1n, r.router, tokens),
      local.policy(1n, program.programWallet!, [r.privateAsset], true, false),
    )
    return { gateway, ...positions, cash, converted }
  }
  const extra = flows && vault ? await more(vault, flows) : undefined
  await local.setupIdentity()
  await local.apply(permissions)

  // This is the fixture's payment authority. Only orders it prepared for the holder can be confirmed.
  const prepared = new Map<Hex, { id: Hex; input: Address; amount: bigint }>()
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
    if (allowed) prepared.set(data, { id, input, amount })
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
    await local.wallet.writeContractSync({
      address: card,
      abi: paidAbi,
      functionName: 'confirm',
      args: [terms.id, digest],
      gas: 1_000_000n,
      throwOnReceiptRevert: true,
    })
  }
  return { card, extra, order, confirm }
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
  assert(event.zoneDepositHash !== zeroHash, 'Missing change deposit')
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
  assert(
    isAddressEqual(e.destination, program.settlement) &&
      e.amount === e.fromStable + e.fromVault &&
      (e.fromVault === 0n
        ? e.fromStable === paid.used && e.sharesBurned === 0n
        : e.fromStable === 0n && e.sharesBurned === paid.used),
    'The program paid the configured destination from the measured input',
  )
  return {
    isPrivate: isAddressEqual(e.from, endpoints.card),
    payer: e.from,
    sharesUsed: e.sharesBurned,
    amount: e.amount,
  }
}
