// Card change on the shared endpoint, T15 only: exact payment under a fee cap, change that names
// another account, change the Zone refuses, and a second Zone on the same program. Every payment is
// signed by a Bridge key whose holder's org can reach nothing but the card endpoint.
import {
  erc20Abi,
  formatUnits,
  isAddressEqual,
  keccak256,
  parseAbi,
  parseEventLogs,
  toHex,
  zeroAddress,
  type Address,
  type Hex,
} from 'viem'
import { generatePrivateKey, privateKeyToAccount } from 'viem/accounts'
import { bridgeCardEndpointAbi } from '@tempoxyz/contracts/abis'
import { Account, Addresses } from 'viem/tempo'

import { bounceReserve, orgWithdrawal, withdrawalCalls } from '../../../endpoints/interface.js'
import {
  portalDeposit,
  requireEndpointRefusal,
  type EndpointRefusal,
} from '../../../modules/zone/delivery.js'
import { waitForRecipientRefund } from '../../../modules/zone/refund-settlement.js'
import { endpointPaid, privatePayment, retireKey } from './endpoints.js'
import {
  CALLBACK_GAS,
  assert,
  outbox,
  outboxAbi,
  pathUsd,
  step,
  tempoSpendAbi,
  waitFor,
  withdrawalRequested,
  withdrawalSettlement,
  zoneTransactionFeeFromChain,
} from './support.js'
import { portalAbi, type Prepared } from './targets.js'

const FUNDED = 60_000_000n
const usd = (amount: bigint) => formatUnits(amount, 6)
const policyAbi = parseAbi([
  'function setReceivePolicy(uint64 senderPolicyId, uint64 tokenFilterId, address recoveryAuthority)',
])
const refundAbi = parseAbi([
  'function refunds(address token, address account) view returns (uint256)',
  'function claimRefund(address token) returns (uint128)',
  'event RefundClaimed(address indexed recipient, address indexed token, uint128 amount)',
])

/** The spend's exact payment and least net change; amount withdrawn is payment plus change. */
type Terms = { ref: Hex; payment: bigint; change: bigint; feeCap: bigint; recipient?: Address }

/** Funds the cardholder on `t`'s Zone and authorizes a Bridge key that can only withdraw to the card. */
async function session(t: Prepared) {
  const { cardholder, l1Public, program, endpoints } = t
  assert(endpoints, 'Card change needs the shared endpoint')
  const { card } = endpoints
  const { portal } = t.zone
  const holder = await t.zoneClient(cardholder, true)
  const balance = () =>
    holder.readContract({
      address: pathUsd,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [cardholder.address],
    })
  const depositFee = () =>
    l1Public.readContract({ address: portal, abi: portalAbi, functionName: 'calculateDepositFee' })

  const opening = await balance()
  const entryFee = await depositFee()
  const hash = await t.l1Wallet(cardholder).zone.encryptedDeposit({
    amount: FUNDED,
    portalAddress: portal,
    recipient: cardholder.address,
    token: pathUsd,
    zoneId: t.zone.id,
  })
  const entry = await l1Public.waitForTransactionReceipt({ hash, timeout: 180_000 })
  assert(entry.status === 'success', 'the card funding deposit succeeded')
  await waitFor('card funding', balance, (v) => v === opening + FUNDED - entryFee, 250)

  const privateKey = generatePrivateKey()
  const accessKey = privateKeyToAccount(privateKey).address
  await holder.accessKey.authorizeSync({
    accessKey: { accessKeyAddress: accessKey, keyType: 'secp256k1' },
    expiry: Math.floor(Date.now() / 1000) + 86_400,
    limits: [{ token: pathUsd, limit: 2n * FUNDED, period: 30 * 86_400 }],
    scopes: [
      { address: pathUsd, selector: 'approve(address,uint256)', recipients: [outbox] },
      { address: outbox, selector: orgWithdrawal },
    ],
    feeToken: pathUsd,
  })
  const bridge = await t.zoneClient(
    Account.fromSecp256k1(privateKey, { access: cardholder.address }),
    true,
  )

  async function submit({ ref, payment, change, feeCap, recipient }: Terms) {
    const amount = payment + change
    const [data, fee, fromBlock, zoneFromBlock, before] = await Promise.all([
      endpoints!.instruction({ input: pathUsd, amount, payment, ref, feeCap, change, recipient }),
      holder.readContract({
        address: outbox,
        abi: outboxAbi,
        functionName: 'calculateWithdrawalFee',
        args: [CALLBACK_GAS],
      }),
      l1Public.getBlockNumber({ cacheTime: 0 }),
      holder.getBlockNumber({ cacheTime: 0 }),
      balance(),
    ])
    const request = await bridge.sendTransactionSync({
      calls: withdrawalCalls(
        {
          token: pathUsd,
          to: card,
          amount,
          callbackGas: CALLBACK_GAS,
          fallbackRecipient: cardholder.address,
          data,
        },
        fee,
      ),
      feeToken: pathUsd,
    })
    assert(request.status === 'success', 'the Zone accepted the card request')
    const cost = fee + (await zoneTransactionFeeFromChain(bridge, request, cardholder.address))
    return { ref, payment, amount, request, fromBlock, zoneFromBlock, rest: before - amount - cost }
  }
  type Sent = Awaited<ReturnType<typeof submit>>

  /** How often a reference paid the program, and settled on the endpoint, since the request. */
  async function payments({ ref, fromBlock }: Sent) {
    const [settled, executed] = await Promise.all([
      l1Public.getContractEvents({
        address: card,
        abi: bridgeCardEndpointAbi,
        eventName: 'Settled',
        args: { ref },
        fromBlock,
      }),
      l1Public.getContractEvents({
        address: program.clone,
        abi: tempoSpendAbi,
        eventName: 'TempoSpendExecuted',
        args: { ref },
        fromBlock,
      }),
    ])
    return [settled.length, executed.length] as const
  }

  /** The payment settles exactly once. Returns the change the Portal queued for the Zone. */
  async function paid(sent: Sent) {
    const { logs } = await withdrawalSettlement(l1Public, portal, sent.request, sent.fromBlock)
    const settled = endpointPaid(logs, card, program.clone)
    const { amount } = privatePayment(t, logs, sent.ref)
    assert(
      amount === sent.payment && settled.used === sent.payment,
      'the program received exactly the signed payment',
    )
    const [settlements, executions] = await payments(sent)
    assert(settlements === 1 && executions === 1, 'one settlement and one program payment')
    return portalDeposit(logs, {
      portal,
      sender: card,
      token: pathUsd,
      gross: settled.change,
      hash: settled.zoneDepositHash,
    })
  }

  /** The endpoint refuses for this reason, pays nothing and the whole withdrawal returns. */
  async function bounced(sent: Sent, error: EndpointRefusal) {
    const { receipt } = await withdrawalSettlement(
      l1Public,
      portal,
      sent.request,
      sent.fromBlock,
      false,
    )
    const { senderTag } = withdrawalRequested(sent.request)
    await requireEndpointRefusal(l1Public, {
      hash: receipt.transactionHash,
      endpoint: card,
      senderTag,
      error,
    })
    await waitFor('the refused input', balance, (v) => v === sent.rest + sent.amount, 250)
    const [settlements, executions] = await payments(sent)
    assert(settlements === 0 && executions === 0, 'a refused instruction paid nothing')
  }

  return {
    balance,
    depositFee,
    submit,
    paid,
    bounced,
    payments,
    holder,
    close: () => retireKey(holder, cardholder.address, accessKey),
  }
}
type Session = Awaited<ReturnType<typeof session>>

/** docs/endpoints/design.md: 12 in, exactly 10 paid, 0.1 fee cap, at least 1.9 back. */
async function workedExample(t: Prepared, s: Session, ref: (label: string) => Hex) {
  const { setDepositRate } = t.endpoints!
  const guide = { payment: 10_000_000n, change: 2_000_000n, feeCap: 100_000n }
  const fee = await s.depositFee()
  const reserve = await bounceReserve(t.l1Public, t.zone.portal)
  assert(
    fee === guide.feeCap && reserve > 0n,
    "Expected the guide's deposit fee and a bounce reserve",
  )
  const capped = { ...guide, feeCap: fee - 1n, ref: ref('capped') }
  await s.bounced(await s.submit(capped), 'IncorrectAmount')

  const priced = await s.submit({ ...guide, ref: ref('priced') })
  const pricedReturn = await s.paid(priced)
  assert(
    pricedReturn.fee === fee && pricedReturn.netAmount === guide.change - fee,
    'the change paid the live deposit fee',
  )
  await waitFor('priced change', s.balance, (v) => v === priced.rest + pricedReturn.netAmount, 250)

  // The same terms while the Portal charges nothing.
  await setDepositRate(0n)
  let freeReturn: Awaited<ReturnType<Session['paid']>>
  try {
    const free = await s.submit({ ...guide, ref: ref('guide') })
    freeReturn = await s.paid(free)
    assert(
      freeReturn.fee === 0n && freeReturn.netAmount === guide.change,
      'a lower fee returned as change, not as a larger payment',
    )
    await waitFor('unpriced change', s.balance, (v) => v === free.rest + guide.change, 250)
  } finally {
    await setDepositRate()
  }
  step(
    12,
    `12 pathUSD in pays exactly 10 under a ${usd(guide.feeCap)} fee cap: ${usd(pricedReturn.netAmount)} back at a ${usd(fee)} deposit fee, ${usd(freeReturn.netAmount)} back without one, and a private bounce when the cap is below the fee`,
  )
}

/** The endpoint pays the program and returns change to whoever the signer encrypted it for. */
async function redirectedChange(t: Prepared, s: Session, ref: (label: string) => Hex) {
  const { neighbor } = t.endpoints!
  const other = await t.zoneClient(neighbor)
  const received = () =>
    other.readContract({
      address: pathUsd,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [neighbor.address],
    })
  const before = await received()
  const sent = await s.submit({
    ref: ref('redirected'),
    payment: 1n,
    change: 5_000_000n,
    feeCap: await s.depositFee(),
    recipient: neighbor.address,
  })
  const { netAmount } = await s.paid(sent)
  await waitFor('redirected change', received, (v) => v === before + netAmount, 250)
  assert((await s.balance()) === sent.rest, 'the cardholder received none of the redirected change')
  step(
    12,
    `Until returns are active, change follows the encrypted recipient: Bridge's key paid 0.000001 and sent ${usd(netAmount)} to a cardholder in another org`,
  )
}

/** The Zone refuses change for an org that takes no deposits from the endpoint. The payment stands. */
async function refusedChange(t: Prepared, s: Session, ref: (label: string) => Hex) {
  const { l1Public, recovery } = t
  const { card, peer } = t.endpoints!
  const { portal } = t.zone
  assert(recovery, 'Missing recovery key')
  const wallet = t.l1Wallet(recovery)
  const held = () =>
    l1Public.readContract({
      address: pathUsd,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [recovery.address],
    })
  const parked = () =>
    l1Public.readContract({
      address: portal,
      abi: refundAbi,
      functionName: 'refunds',
      args: [pathUsd, recovery.address],
    })
  const feeCap = await s.depositFee()
  const refuse = async (label: string, expectParked: boolean) => {
    const sent = await s.submit({
      ref: ref(label),
      payment: 3_000_000n,
      change: 2_000_000n,
      feeCap,
      recipient: peer,
    })
    const { hash, netAmount } = await s.paid(sent)
    const refund = await waitForRecipientRefund(
      {
        deployment: { network: { zone: { portal } } },
        zoneProofClient: s.holder,
        l1Public,
        pollingInterval: 250,
      },
      {
        depositHash: hash,
        token: pathUsd,
        sender: card,
        recipient: recovery.address,
        netAmount,
        zoneFromBlock: sent.zoneFromBlock,
        l1FromBlock: sent.fromBlock,
        expectParked,
      },
    )
    assert(refund > 0n && refund < netAmount, 'recovery received the change less the bounce fee')
    assert(
      (await s.payments(sent)).every((count) => count === 1) && (await s.balance()) === sent.rest,
      'refused change neither repeated the payment nor reached the cardholder',
    )
    return refund
  }

  const before = await held()
  const direct = await refuse('refused.direct', false)
  assert((await held()) === before + direct, 'the Portal paid the recovery account')

  const setPolicy = (sender: bigint) =>
    wallet.writeContractSync({
      address: Addresses.tip403Registry,
      abi: policyAbi,
      functionName: 'setReceivePolicy',
      args: [sender, 1n, zeroAddress],
      feeToken: pathUsd,
      throwOnReceiptRevert: true,
    })
  await setPolicy(0n)
  let amount: bigint
  try {
    amount = await refuse('refused.parked', true)
    assert((await parked()) === amount, 'the Portal kept the change for the recovery account')
  } finally {
    await setPolicy(1n)
  }
  const claim = await wallet.writeContractSync({
    address: portal,
    abi: refundAbi,
    functionName: 'claimRefund',
    args: [pathUsd],
    feeToken: pathUsd,
    throwOnReceiptRevert: true,
  })
  const claimed = parseEventLogs({
    abi: refundAbi,
    eventName: 'RefundClaimed',
    args: { recipient: recovery.address, token: pathUsd },
    logs: claim.logs.filter((log) => isAddressEqual(log.address, portal)),
  })
  assert(
    claimed.length === 1 && claimed[0]!.args.amount === amount && (await parked()) === 0n,
    'the recovery account claimed the parked change once',
  )
  step(
    12,
    `Change the Zone refused went to the route's recovery account, ${usd(direct)} directly and ${usd(amount)} by claimRefund, each after exactly one payment`,
  )
}

/** The same program from another Zone. Its references are the program's, not the Zone's. */
async function secondZone(t: Prepared, used: Hex, ref: (label: string) => Hex) {
  assert(t.openZone, 'Missing second Zone')
  const other = await t.openZone()
  try {
    const { card, stable } = other.endpoints!
    assert(
      other.zone.portal !== t.zone.portal && stable !== t.endpoints!.stable,
      'Expected another Portal and route',
    )
    const s = await session(other)
    const terms = { payment: 4_000_000n, change: 1_000_000n, feeCap: await s.depositFee() }
    await s.bounced(await s.submit({ ...terms, ref: used }), 'AlreadySettled')
    // isSettled answers for the program. Only Settled, with its route, shows which route paid.
    const consumed = await t.l1Public.readContract({
      address: card,
      abi: bridgeCardEndpointAbi,
      functionName: 'isSettled',
      args: [stable, used],
    })
    const settled = await t.l1Public.getContractEvents({
      address: card,
      abi: bridgeCardEndpointAbi,
      eventName: 'Settled',
      args: { id: stable, ref: used },
      fromBlock: 0n,
    })
    assert(consumed === true && settled.length === 0, 'the reference belongs to the other route')

    const sent = await s.submit({ ...terms, ref: ref('second-zone') })
    const { netAmount } = await s.paid(sent)
    await waitFor('second Zone change', s.balance, (v) => v === sent.rest + netAmount, 250)
    await s.close()
    step(
      12,
      `Zone ${other.zone.id} paid the same program ${usd(terms.payment)}; the first Zone's reference bounced as already settled`,
    )
  } finally {
    await other.close()
  }
}

export async function cardReturns(t: Prepared, run: string) {
  const ref = (label: string) => keccak256(toHex(`zone-e2e.${run}.returns.${label}`))
  const s = await session(t)
  await workedExample(t, s, ref)
  await redirectedChange(t, s, ref)
  await refusedChange(t, s, ref)
  await s.close()
  await secondZone(t, ref('guide'), ref)
}
