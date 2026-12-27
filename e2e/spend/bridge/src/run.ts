// Card spend on a real Tempo L1 and a real Tempo Zone, against a target (targets.ts):
//
//   pnpm e2e:bridge                             local: a disposable L1 and Zone in Docker
//   pnpm e2e:bridge -- --earn                   local, plus the e2e-moderato Earn stack for the
//                                               Earn steps
//   pnpm --filter e2e bridge:moderato           Moderato and its hosted Zone 3, with the recorded
//                                               program
//   pnpm --filter e2e bridge:moderato --admit   grants the router, cardholder, program wallet and
//                                               refund recipient the Portal roles they lack, with
//                                               ZONE_ADMIN_PRIVATE_KEY
//
// The default path uses the program's CardSpender through a ZoneRouter. The T15 local path
// registers a checked card endpoint, then pays through the same program clone. Only holder
// transactions can use Earn or sends after the fixture revokes both Outbox keys. The last step pays
// through the CardSpender's own router again, as a rollback would.
//
// A Zone receipt proves a request, not payment. Measure submission and L1 execution separately,
// then account for private change. The local T15 tests cover duplicate and misrouted instructions, the
// change's fee cap, recipient and recovery (returns.ts) and a second Zone, and check each refusal
// against its actual policy or endpoint error. Keep the open T14 control.
//
// --earn also exercises deposit, redemption, sends, program refunds, pool pause and a closed
// Portal. Callback gas and transaction timings go to reports/zone-e2e-*-<target>.json.
import { execFileSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { mkdirSync, writeFileSync } from 'node:fs'
import { resolve } from 'node:path'
import {
  encodeAbiParameters,
  encodeFunctionData,
  encodeErrorResult,
  erc20Abi,
  formatUnits,
  isAddressEqual,
  keccak256,
  parseAbi,
  parseEventLogs,
  toFunctionSelector,
  toHex,
  zeroAddress,
  type Address,
  type Hex,
  type Log,
} from 'viem'
import { generatePrivateKey, privateKeyToAccount } from 'viem/accounts'
import { Account, Actions } from 'viem/tempo'
import { bridgeCardEndpointAbi } from '@tempoxyz/contracts/abis'

import { bounceReserve, orgWithdrawal, withdrawalCalls } from '../../../endpoints/interface.js'
import { requireEndpointRefusal, type EndpointRefusal } from '../../../modules/zone/delivery.js'
import { cardGateway, endpointPaid, paymentTarget, privatePayment, retireKey } from './endpoints.js'
import { cardReturns } from './returns.js'
import { routerFlows } from './router.js'
import {
  CALLBACK_GAS,
  OP_SPEND,
  PROGRAM_SPEND_SELECTOR,
  artifact,
  assert,
  assertWithdrawalDebit,
  cardSpendType,
  cardSpent,
  findCall,
  inputNames,
  median,
  names,
  outbox,
  outboxAbi,
  pathUsd,
  programAbi,
  revertData,
  since,
  spendDataType,
  step,
  waitFor,
  withdrawalRequested,
  withdrawalSettlement,
  zoneTransactionFeeFromChain,
  zoneTokenAbi,
  type CallFrame,
  type CardSpendArgs as SpendArgs,
} from './support.js'
import {
  forgeEnv,
  hosted,
  local,
  portalAbi,
  root,
  sendL1Sync,
  type EarnTarget,
  type Prepared,
} from './targets.js'

const DEPOSIT = 100_000_000n // 100 pathUSD
const SPEND = 20_000_000n // 20 pathUSD
// Public spends timed on the L1. One is not a sample.
const PUBLIC_SPENDS = 5
/** Exit code when the private steps could not run because the Zone lacks a role grant. */
const EXIT_BLOCKED = 3

/** `CardSpend`, as a public spend passes it and a private one's spender data encodes it. */

/**
 * The router's Spend callback data: the CardSpender, as the router's spender, may use at most
 * `maxInput` of the withdrawal, paying `spend`, and the router returns the rest to `recipient` in
 * the Zone.
 */
function spendCallback(
  program: Prepared['program'],
  spend: SpendArgs,
  maxInput: bigint,
  zoneReturn: {
    recipient: Awaited<ReturnType<typeof Actions.zone.encryptedDeposit.prepareRecipient>>
    refundRecipient: Address
    maxDepositFee: bigint
  },
) {
  const { recipient } = zoneReturn
  return encodeAbiParameters(spendDataType, [
    {
      op: OP_SPEND,
      spender: program.program,
      maxInput,
      spenderData: encodeAbiParameters(cardSpendType, [spend]),
      zoneReturn: {
        keyIndex: recipient.keyIndex,
        encrypted: {
          ephemeralPubkeyX: recipient.encrypted.ephemeralPubkeyX,
          ephemeralPubkeyYParity: recipient.encrypted.ephemeralPubkeyYParity,
          ciphertext: recipient.encrypted.ciphertext,
          nonce: recipient.encrypted.nonce,
          tag: recipient.encrypted.tag,
        },
        refundRecipient: zoneReturn.refundRecipient,
        maxDepositFee: zoneReturn.maxDepositFee,
      },
    },
  ])
}

/** The router's `Spent` event in `logs`, which must hold exactly one. */
function routerSpent(logs: readonly Log[], router: Address) {
  const events = parseEventLogs({
    abi: artifact('ZoneRouter').abi,
    eventName: 'Spent',
    logs: logs.filter((log) => isAddressEqual(log.address, router)),
  })
  assert(events.length === 1, 'one router Spent event in the settlement transaction')
  return (
    events[0] as unknown as {
      args: { spender: Address; token: Address; used: bigint; change: bigint }
    }
  ).args
}

/** Whether `logs` hold a `token` transfer of exactly `SPEND` to `destination`. */
function paid(logs: readonly Log[], destination: Address, token: Address = pathUsd) {
  return parseEventLogs({ abi: erc20Abi, eventName: 'Transfer', logs: [...logs] }).some(
    (log) =>
      isAddressEqual(log.address, token) &&
      isAddressEqual(log.args.to, destination) &&
      log.args.value === SPEND,
  )
}

type ZoneWallet = Awaited<ReturnType<Prepared['zoneClient']>>

// Submit with explicit gas so a rejected request still leaves a receipt and a trace of the org check.
async function requireWithdrawalDenial(
  client: ZoneWallet,
  input: Parameters<typeof withdrawalCalls>[0],
  fee: bigint,
  reason:
    | 'OrgPolicyForbids(address,address,address)'
    | 'InvalidCallbackTarget()' = 'OrgPolicyForbids(address,address,address)',
) {
  const result = await client.sendTransactionSync({
    calls: withdrawalCalls(input, fee, input.callbackGas !== 0n),
    feeToken: pathUsd,
    gas: 12_000_000n,
  })
  assert(result.status === 'reverted', 'Expected withdrawal to be denied by the funding org')
  const trace = (await client.request({
    method: 'debug_traceTransaction',
    params: [result.transactionHash, { tracer: 'callTracer' }],
  } as never)) as { calls?: { to?: string; output?: Hex }[] }
  assert(
    trace.calls?.some(
      (call) =>
        call.to?.toLowerCase() === outbox.toLowerCase() &&
        call.output?.startsWith(toFunctionSelector(reason)),
    ),
    `Expected Outbox ${reason}, not a balance or key limit failure`,
  )
}

/** Steps 5 to 12: a private spend, a bounce, and delegated withdrawal boundaries. */
async function privateSpend(t: Prepared, run: string) {
  const programArtifact = artifact('CardSpender')
  const { cardholder, program, refundRecipient } = t
  const l1Public = t.l1Public
  const bridgeKeyPk = generatePrivateKey()
  const bridgeKey = privateKeyToAccount(bridgeKeyPk)
  const ref = (label: string) => keccak256(toHex(`zone-e2e.${run}.${label}`))

  // Encrypted deposit: the cardholder's spending balance.
  const userZone = await t.zoneClient(cardholder)
  const balance = () =>
    userZone.readContract({
      address: pathUsd,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [cardholder.address],
    })
  /** The balance as of a Zone block, such as the one holding a request, before any return lands. */
  const balanceAt = (blockNumber: bigint) =>
    userZone.readContract({
      address: pathUsd,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [cardholder.address],
      blockNumber,
    })
  const startBalance = await balance()
  // The portal credits the deposit net of its fee.
  const depositFee = await l1Public.readContract({
    address: t.zone.portal,
    abi: portalAbi,
    functionName: 'calculateDepositFee',
  })
  // Sent, then awaited: a synchronous send can outlast the public RPC proxy's 1 s limit.
  const depositHash = await t.l1Wallet(cardholder).zone.encryptedDeposit({
    amount: DEPOSIT,
    portalAddress: t.zone.portal,
    recipient: cardholder.address,
    token: pathUsd,
    zoneId: t.zone.id,
  })
  const deposit = await l1Public.waitForTransactionReceipt({ hash: depositHash, timeout: 180_000 })
  assert(deposit.status === 'success', 'the encrypted deposit succeeded')
  await Actions.zone.waitForTempoBlock(userZone, {
    pollingInterval: 500,
    tempoBlockNumber: deposit.blockNumber,
    timeout: 180_000,
  })
  await waitFor('encrypted deposit', balance, (v) => v - startBalance >= DEPOSIT - depositFee, 500)

  // Simulated, so nothing is sent: funds leave a Zone only by withdrawal (decision 8).
  const transferError = await userZone
    .simulateContract({
      account: cardholder,
      address: pathUsd,
      abi: zoneTokenAbi,
      functionName: 'transfer',
      args: [program.settlement, 1n],
    })
    .then(
      () => undefined,
      (error: unknown) => error,
    )
  const denied = t.endpoints ? 'OrgPolicyForbids' : 'Unauthorized'
  const expectedError = t.endpoints
    ? encodeErrorResult({
        abi: parseAbi(['error OrgPolicyForbids(address token,address from,address to)']),
        errorName: 'OrgPolicyForbids',
        args: [pathUsd, cardholder.address, program.settlement],
      })
    : toFunctionSelector('Unauthorized()')
  assert(
    revertData(transferError) === expectedError,
    `a Zone pathUSD transfer reverts with ${denied} (got ${transferError === undefined ? 'success' : String(transferError)})`,
  )
  step(
    5,
    `Cardholder deposited ${formatUnits(DEPOSIT, 6)} pathUSD privately into the Zone (fee ${formatUnits(depositFee, 6)}), and a Zone pathUSD transfer reverts with ${denied} in simulation: Zone funds leave only by withdrawal`,
  )

  const userZoneReceipts = await t.zoneClient(cardholder, true)
  await userZoneReceipts.accessKey.authorizeSync({
    accessKey: { accessKeyAddress: bridgeKey.address, keyType: 'secp256k1' },
    expiry: Math.floor(Date.now() / 1000) + 86_400,
    limits: [{ token: pathUsd, limit: 100_000_000n, period: 30 * 86_400 }],
    scopes: [
      { address: pathUsd, selector: 'approve(address,uint256)', recipients: [outbox] },
      {
        address: outbox,
        selector: t.endpoints
          ? orgWithdrawal
          : 'requestWithdrawal(address,address,uint128,bytes32,uint64,address,bytes,bytes)',
      },
    ],
    feeToken: pathUsd,
  })
  step(6, 'Cardholder authorized Bridge access key: 100 pathUSD per 30 days, outbox only')

  const bouncebackFee = await bounceReserve(l1Public, t.zone.portal)
  const withdrawalFee = await userZone.readContract({
    address: outbox,
    abi: outboxAbi,
    functionName: 'calculateWithdrawalFee',
    args: [CALLBACK_GAS],
  })
  // The router returns what the program did not use as an encrypted deposit, which the Portal
  // rejects below its fees, so the withdrawal carries the spend plus change that covers them.
  const change = depositFee + bouncebackFee + 1n

  async function callback(spendRef: Hex, destination: Address, gateway = cardGateway(t)) {
    if (t.endpoints && gateway === t.endpoints.card)
      return t.endpoints.instruction({
        input: pathUsd,
        amount: SPEND + change,
        payment: SPEND,
        ref: spendRef,
        feeCap: depositFee,
        change,
        destination,
      })
    const recipient = await Actions.zone.encryptedDeposit.prepareRecipient(l1Public, {
      recipient: cardholder.address,
      sender: gateway,
      portalAddress: t.zone.portal,
      zoneId: t.zone.id,
    })
    const spend = {
      program: program.program,
      token: pathUsd,
      amount: SPEND,
      destination,
      destinationHint: 0n,
      vault: zeroAddress,
      fromVault: 0n,
      maxShares: 0n,
      ref: spendRef,
    }
    // A stablecoin spend uses exactly its amount. The change already covers the deposit fee, so a
    // higher one at processing time bounces the spend.
    return spendCallback(program, spend, SPEND, {
      recipient,
      refundRecipient,
      maxDepositFee: depositFee,
    })
  }

  const bridgeZone = await t.zoneClient(
    Account.fromSecp256k1(bridgeKeyPk, { access: cardholder.address }),
    true,
  )
  async function requestWithdrawal(
    to: Address,
    amount: bigint,
    callbackData: Hex,
    gas = CALLBACK_GAS,
  ) {
    const fee =
      gas === CALLBACK_GAS
        ? withdrawalFee
        : await userZone.readContract({
            address: outbox,
            abi: outboxAbi,
            functionName: 'calculateWithdrawalFee',
            args: [gas],
          })
    return bridgeZone.sendTransactionSync({
      calls: withdrawalCalls(
        {
          token: pathUsd,
          to,
          amount,
          callbackGas: gas,
          fallbackRecipient: cardholder.address,
          data: callbackData,
        },
        fee,
        t.endpoints ? gas !== 0n : 'legacy',
      ),
      feeToken: pathUsd,
    })
  }
  const requestSpend = (callbackData: Hex) =>
    requestWithdrawal(cardGateway(t), SPEND + change, callbackData)

  // Settlement checks key on this run's `ref` and its own receipts, not the shared settlement
  // wallet's balance, so overlapping runs against one program do not trip each other.
  const settledEvents = (spendRef: Hex, fromBlock: bigint) =>
    t.endpoints
      ? l1Public.getContractEvents({
          address: t.endpoints.card,
          abi: bridgeCardEndpointAbi,
          eventName: 'Settled',
          args: { ref: spendRef },
          fromBlock,
        })
      : l1Public.getContractEvents({
          address: program.program,
          abi: programArtifact.abi,
          eventName: 'InputSpent',
          args: { ref: spendRef },
          fromBlock,
        })
  const zoneBefore = await balance()
  const fromBlock = await l1Public.getBlockNumber()
  const spendRef = ref('auth.1')
  const callbackData = await callback(spendRef, program.settlement)
  const requested = performance.now()
  const spend = await requestSpend(callbackData)
  const zoneReceiptMs = since(requested)
  const zoneAccepted = performance.now()
  assert(spend.status === 'success', 'Bridge access key requested the spend')
  step(
    7,
    `Bridge requested a ${formatUnits(SPEND, 6)} pathUSD private spend, ${(callbackData.length - 2) / 2}-byte callback (Zone tx ${spend.transactionHash})`,
  )

  const { receipt: settlementReceipt, logs: settlementLogs } = await withdrawalSettlement(
    l1Public,
    t.zone.portal,
    spend,
    fromBlock,
  )
  const l1SettlementMs = since(zoneAccepted)
  assert(
    paid(settlementLogs, program.settlement),
    'the settlement transaction paid the settlement wallet',
  )
  assert(
    !names(settlementReceipt.logs, cardholder.address) &&
      !inputNames(
        await l1Public.getTransaction({ hash: settlementReceipt.transactionHash }),
        cardholder.address,
      ),
    'no L1 log or input of the settlement, callback data included, names the cardholder',
  )
  const routed = t.endpoints
    ? endpointPaid(settlementLogs, t.endpoints.card, program.clone)
    : routerSpent(settlementLogs, cardGateway(t))
  const carded = privatePayment(t, settlementLogs, spendRef)
  assert(
    carded.isPrivate && isAddressEqual(carded.payer, cardGateway(t)) && carded.amount === SPEND,
    'the program recorded a private spend paid by the router, not the cardholder',
  )
  assert(
    isAddressEqual(routed.spender, paymentTarget(t)) &&
      routed.used === SPEND &&
      routed.change === change,
    `the router used exactly the spend and returned the change (used ${routed.used}, change ${routed.change})`,
  )
  step(
    8,
    `Settlement wallet paid on the L1; the router used ${formatUnits(routed.used, 6)} pathUSD and returned ${formatUnits(routed.change, 6)} to the Zone`,
  )
  console.log(
    `    latency: Zone request to Zone receipt ${zoneReceiptMs} ms, Zone receipt to L1 settlement ${l1SettlementMs} ms`,
  )

  const needle = cardholder.address.slice(2).toLowerCase()
  const leaked = settlementReceipt.logs.some(
    (log) =>
      log.data.toLowerCase().includes(needle) ||
      log.topics.some((topic) => topic?.toLowerCase().includes(needle)),
  )
  assert(!leaked, 'no L1 log of the settlement names the cardholder')
  step(
    9,
    `No L1 log in the settlement transaction (${settlementReceipt.logs.length} logs) names the cardholder`,
  )

  let callbackGas: bigint | undefined
  if (t.l1.tracesCalls) {
    const trace = (await l1Public.request({
      method: 'debug_traceTransaction',
      params: [settlementReceipt.transactionHash, { tracer: 'callTracer' }],
    } as never)) as CallFrame
    const onWithdrawal = toFunctionSelector(
      'onWithdrawalReceived(uint32,address,bytes32,address,uint128,bytes)',
    )
    const callbackFrame = findCall(trace, cardGateway(t), onWithdrawal)
    assert(callbackFrame?.gasUsed !== undefined, 'settlement trace contains the router callback')
    callbackGas = BigInt(callbackFrame.gasUsed)
    console.log(
      `    router callback used ${callbackGas} gas (limit ${CALLBACK_GAS}, settlement tx ${settlementReceipt.gasUsed})`,
    )
  }

  assert(
    withdrawalRequested(spend).fee === withdrawalFee,
    'the outbox charged the quoted withdrawal fee',
  )
  const spendTxFee = await zoneTransactionFeeFromChain(bridgeZone, spend, cardholder.address)
  assertWithdrawalDebit(
    zoneBefore,
    await balanceAt(spend.blockNumber),
    SPEND + change,
    withdrawalFee,
    spendTxFee,
  )
  // The router deposits the change back, which the portal credits net of its deposit fee.
  const expectedAfterSpend = zoneBefore - SPEND - withdrawalFee - spendTxFee - depositFee
  const zoneAfter = await waitFor(
    'the Zone balance after the spend and its change',
    balance,
    (v) => v === expectedAfterSpend,
  )
  step(
    10,
    `Private balance down exactly ${formatUnits(zoneBefore - zoneAfter, 6)} pathUSD: spend ${formatUnits(SPEND, 6)}, withdrawal fee ${formatUnits(withdrawalFee, 6)}, ` +
      `change back less its deposit fee ${formatUnits(depositFee, 6)}, Zone transaction fee ${formatUnits(spendTxFee, 6)}`,
  )

  const zoneBeforeBounce = zoneAfter
  const stranger = privateKeyToAccount(generatePrivateKey()).address
  const bounceFrom = await l1Public.getBlockNumber()
  const bounceRef = ref('auth.2')
  const outside = await requestSpend(await callback(bounceRef, stranger))
  assert(outside.status === 'success', 'spend outside the program requested in the Zone')
  const bounceRequest = withdrawalRequested(outside)
  const bounceTxFee = await zoneTransactionFeeFromChain(bridgeZone, outside, cardholder.address)
  assertWithdrawalDebit(
    zoneBeforeBounce,
    await balanceAt(outside.blockNumber),
    SPEND + change,
    bounceRequest.fee,
    bounceTxFee,
  )
  /** A failed callback, on the endpoint for exactly `reason`. The router path has no such trace check. */
  const refusal = async (
    source: Parameters<typeof withdrawalSettlement>[2],
    from: bigint,
    reason: EndpointRefusal,
  ) => {
    const { receipt } = await withdrawalSettlement(l1Public, t.zone.portal, source, from, false)
    if (t.endpoints)
      await requireEndpointRefusal(l1Public, {
        hash: receipt.transactionHash,
        endpoint: t.endpoints.card,
        senderTag: withdrawalRequested(source).senderTag,
        error: reason,
      })
    return receipt
  }
  const bounceReceipt = await refusal(outside, bounceFrom, 'InvalidRoute')
  assert(
    !names(bounceReceipt.logs, cardholder.address) &&
      !inputNames(
        await l1Public.getTransaction({ hash: bounceReceipt.transactionHash }),
        cardholder.address,
      ),
    'no L1 log or input of the refused settlement names the cardholder',
  )
  // The portal bounces the whole withdrawal back, so the cardholder is out only the fees.
  await waitFor(
    'the bounce back in the Zone',
    balance,
    (v) => v === zoneBeforeBounce - withdrawalFee - bounceTxFee,
  )
  assert(
    (await settledEvents(bounceRef, bounceFrom)).length === 0,
    'spend outside the program settled nothing on L1',
  )
  const strangerPaid = await l1Public.readContract({
    address: pathUsd,
    abi: erc20Abi,
    functionName: 'balanceOf',
    args: [stranger],
  })
  assert(strangerPaid === 0n, 'the outside destination received nothing')
  step(
    11,
    `Spend to an address outside the program bounced (callback failed on the L1): nothing paid, all ${formatUnits(SPEND + change, 6)} pathUSD back in the Zone`,
  )

  if (t.endpoints) {
    const { card, instruction } = t.endpoints
    const rawFee = await userZone.readContract({
      address: outbox,
      abi: outboxAbi,
      functionName: 'calculateWithdrawalFee',
      args: [0n],
    })
    const base = {
      token: pathUsd,
      amount: 1_000_000n,
      to: stranger,
      fallbackRecipient: cardholder.address,
    }
    await requireWithdrawalDenial(bridgeZone, { ...base, callbackGas: 0n, data: '0x' }, rawFee)
    await requireWithdrawalDenial(
      bridgeZone,
      { ...base, to: card, callbackGas: 0n, data: '0x' },
      rawFee,
      'InvalidCallbackTarget()',
    )
    await requireWithdrawalDenial(
      bridgeZone,
      {
        ...base,
        to: card,
        callbackGas: CALLBACK_GAS,
        data: '0x11223344',
        fallbackRecipient: t.endpoints.peer,
      },
      withdrawalFee,
    )
    const repeat = await callback(spendRef, program.settlement, program.router)
    await requireWithdrawalDenial(
      bridgeZone,
      {
        ...base,
        to: program.router,
        amount: SPEND + change,
        callbackGas: CALLBACK_GAS,
        data: repeat,
      },
      withdrawalFee,
      'InvalidCallbackTarget()',
    )

    if (t.routerFlows)
      await requireWithdrawalDenial(
        bridgeZone,
        {
          ...base,
          to: t.routerFlows.router,
          amount: SPEND + change,
          callbackGas: CALLBACK_GAS,
          data: await callback(spendRef, program.settlement, t.routerFlows.router),
        },
        withdrawalFee,
      )

    // A second request is not a transaction replay. It carries the same payment ref; the endpoint
    // must still refuse it.
    const before = await balance()
    const duplicate = await requestSpend(await callback(spendRef, program.settlement))
    assert(duplicate.status === 'success', 'Duplicate did not reach the endpoint')
    await refusal(duplicate, fromBlock, 'AlreadySettled')
    const duplicateFee = await zoneTransactionFeeFromChain(
      bridgeZone,
      duplicate,
      cardholder.address,
    )
    await waitFor(
      'duplicate input returned',
      balance,
      (v) => v === before - withdrawalFee - duplicateFee,
    )
    assert(
      (await settledEvents(spendRef, fromBlock)).length === 1,
      'Repeated authorization paid twice',
    )

    // An instruction for an unregistered route is not a payment. Reconcile both the failed delivery and
    // the private bounce before retrying. The bounce published its reference on the L1, where another
    // route to this program could use it first, so the retry signs a fresh one.
    const delayed = ref('late')
    const fresh = ref('late.retry')
    const payment = 4_000_000n
    const submit = async (misrouted: boolean) =>
      requestWithdrawal(
        card,
        payment + change,
        await instruction({
          input: pathUsd,
          amount: payment + change,
          payment,
          ref: misrouted ? delayed : fresh,
          feeCap: depositFee,
          change,
          misrouted,
        }),
      )
    const opening = await balance()
    const late = await submit(true)
    assert(late.status === 'success', 'Expected a well-formed misrouted request')
    await refusal(late, fromBlock, 'InvalidRoute')
    const fees =
      withdrawalFee + (await zoneTransactionFeeFromChain(bridgeZone, late, cardholder.address))
    await waitFor('misrouted input returned', balance, (v) => v === opening - fees)
    const retry = await submit(false)
    assert(retry.status === 'success', 'Expected retry after the bounce')
    const paidRetry = await withdrawalSettlement(l1Public, t.zone.portal, retry, fromBlock)
    const debit = privatePayment(t, paidRetry.logs, fresh)
    assert(
      debit.amount === payment &&
        (await settledEvents(fresh, fromBlock)).length === 1 &&
        !(await settledEvents(delayed, fromBlock)).length,
      'Only the retry pays, once',
    )
    const retryFee = await zoneTransactionFeeFromChain(bridgeZone, retry, cardholder.address)
    await waitFor(
      'retry change credited',
      balance,
      (v) => v === opening - fees - payment - withdrawalFee - retryFee - depositFee,
    )
    if (t.routerFlows?.admin) {
      const { programWallet } = t.routerFlows.admin
      const beforeRefund = await balance()
      const amount = 1_000_000n
      await t.l1Wallet(programWallet).zone.encryptedDepositSync({
        token: pathUsd,
        amount,
        recipient: cardholder.address,
        portalAddress: t.zone.portal,
        zoneId: t.zone.id,
        timeout: 180_000,
      })
      await waitFor(
        'program refund while the grant is active',
        balance,
        (v) => v === beforeRefund + amount - depositFee,
      )
      await requireWithdrawalDenial(
        bridgeZone,
        { ...base, to: programWallet.address, callbackGas: 0n, data: '0x' },
        rawFee,
      )
    }
    await retireKey(userZoneReceipts, cardholder.address, bridgeKey.address)
    step(
      12,
      'Direct exit, alternate fallback and legacy payment denied; duplicate and misrouted instructions bounced, retry paid once, key revoked',
    )
  } else if (t.disposable) {
    const outsider = privateKeyToAccount(generatePrivateKey()).address
    const leak = await requestWithdrawal(outsider, 1_000_000n, '0x', 0n)
    assert(leak.status === 'success', 'outbox-scoped key withdrew outside the program')
    await waitFor(
      'withdrawal to an outside address',
      () =>
        l1Public.readContract({
          address: pathUsd,
          abi: erc20Abi,
          functionName: 'balanceOf',
          args: [outsider],
        }),
      (v) => v === 1_000_000n,
    )
    step(
      12,
      'Accepted risk: the outbox-scoped Bridge key also withdrew 1 pathUSD to an address outside the program',
    )
  }

  return { zoneReceiptMs, l1SettlementMs, callbackGas, key: bridgeKey.address }
}

const earnVaultAbi = parseAbi([
  'function deposit(uint256 assets, address receiver, uint256 minEarnShares) returns (uint256)',
  'function previewWithdraw(uint256 assets) view returns (uint256)',
])
const funderAbi = parseAbi(['function fund(address token, address receiver, uint256 amount)'])
// Bridge quotes an Earn spend at the live share cost plus this tolerance.
const SHARE_TOLERANCE_BPS = 50n

/**
 * Steps 13 to 16: a private spend from Earn shares. Bridge's Zone key withdraws EarnShare to the
 * router with maxInput = maxShares, and the handler redeems exactly the spend from the vault for the
 * settlement wallet.
 */
async function earnSpend(t: Prepared, run: string, earn: EarnTarget) {
  const { cardholder, program, refundRecipient } = t
  const l1Public = t.l1Public
  const userL1 = t.l1Wallet(cardholder)
  // Moderato's gateway can drop a synchronous send that waits for its block, so send, then wait.
  const write = async (request: object) => {
    const hash = await userL1.writeContract({ ...request, feeToken: pathUsd } as never)
    const receipt = await l1Public.waitForTransactionReceipt({ hash, timeout: 180_000 })
    assert(receipt.status === 'success', `L1 transaction ${hash} succeeded`)
  }
  const userZone = await t.zoneClient(cardholder)
  const shares = () =>
    userZone.readContract({
      address: earn.earnShare,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [cardholder.address],
    })

  // The cardholder's Earn position, moved into the Zone like any private balance.
  const assets = 2n * SPEND
  await write({
    address: earn.funder,
    abi: funderAbi,
    functionName: 'fund',
    args: [earn.asset, cardholder.address, assets],
  })
  await write({
    address: earn.asset,
    abi: erc20Abi,
    functionName: 'approve',
    args: [earn.vault, assets],
  })
  const l1Shares = () =>
    l1Public.readContract({
      address: earn.earnShare,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [cardholder.address],
    })
  const l1SharesBefore = await l1Shares()
  await write({
    address: earn.vault,
    abi: earnVaultAbi,
    functionName: 'deposit',
    args: [assets, cardholder.address, 1n],
  })
  const minted = (await l1Shares()) - l1SharesBefore
  assert(minted > 0n, 'the Earn deposit minted EarnShare')
  const sharesBefore = await shares()
  const depositFee = await l1Public.readContract({
    address: t.zone.portal,
    abi: portalAbi,
    functionName: 'calculateDepositFee',
  })
  await write({
    address: earn.earnShare,
    abi: erc20Abi,
    functionName: 'approve',
    args: [t.zone.portal, minted],
  })
  const depositHash = await userL1.zone.encryptedDeposit({
    amount: minted,
    portalAddress: t.zone.portal,
    recipient: cardholder.address,
    token: earn.earnShare,
    zoneId: t.zone.id,
  })
  const deposit = await l1Public.waitForTransactionReceipt({ hash: depositHash, timeout: 180_000 })
  assert(deposit.status === 'success', 'the EarnShare deposit into the Zone succeeded')
  await Actions.zone.waitForTempoBlock(userZone, {
    pollingInterval: 500,
    tempoBlockNumber: deposit.blockNumber,
    timeout: 180_000,
  })
  await waitFor('EarnShare deposit', shares, (v) => v - sharesBefore >= minted - depositFee, 500)
  step(
    13,
    `Cardholder deposited ${formatUnits(assets, 6)} of the vault asset into Earn and moved ${formatUnits(minted, 6)} EarnShare privately into the Zone`,
  )

  const bridgeKeyPk = generatePrivateKey()
  const bridgeKey = privateKeyToAccount(bridgeKeyPk)
  const userZoneReceipts = await t.zoneClient(cardholder, true)
  await userZoneReceipts.accessKey.authorizeSync({
    accessKey: { accessKeyAddress: bridgeKey.address, keyType: 'secp256k1' },
    expiry: Math.floor(Date.now() / 1000) + 86_400,
    limits: [{ token: earn.earnShare, limit: minted, period: 30 * 86_400 }],
    scopes: [
      { address: earn.earnShare, selector: 'approve(address,uint256)', recipients: [outbox] },
      {
        address: outbox,
        selector: t.endpoints
          ? orgWithdrawal
          : 'requestWithdrawal(address,address,uint128,bytes32,uint64,address,bytes,bytes)',
      },
    ],
    feeToken: pathUsd,
  })
  step(
    14,
    `Cardholder authorized a Bridge Zone key for EarnShare: ${formatUnits(minted, 6)} per 30 days, outbox only`,
  )

  const [bouncebackFee, live] = await Promise.all([
    bounceReserve(l1Public, t.zone.portal),
    l1Public.readContract({
      address: earn.vault,
      abi: earnVaultAbi,
      functionName: 'previewWithdraw',
      args: [SPEND],
    }),
  ])
  const maxShares = live + (live * SHARE_TOLERANCE_BPS) / 10_000n + 1n
  // An Earn spend always returns leftover shares, and the portal rejects a deposit below its fees,
  // so the change covers them on every portal, not only an access-enforced one.
  const change = depositFee + bouncebackFee + 1n
  const input = maxShares + change
  const withdrawalFee = await userZone.readContract({
    address: outbox,
    abi: outboxAbi,
    functionName: 'calculateWithdrawalFee',
    args: [CALLBACK_GAS],
  })
  const legacyReturn = () =>
    Actions.zone.encryptedDeposit.prepareRecipient(l1Public, {
      recipient: cardholder.address,
      sender: cardGateway(t),
      portalAddress: t.zone.portal,
      zoneId: t.zone.id,
    })
  const spendRef = keccak256(toHex(`zone-e2e.${run}.earn`))
  const callbackData = t.endpoints
    ? await t.endpoints.instruction({
        input: earn.earnShare,
        amount: input,
        payment: SPEND,
        ref: spendRef,
        feeCap: depositFee,
        change,
      })
    : spendCallback(
        program,
        {
          program: program.program,
          token: earn.asset,
          amount: SPEND,
          destination: program.settlement,
          destinationHint: 0n,
          vault: earn.vault,
          fromVault: SPEND,
          maxShares,
          ref: spendRef,
        },
        maxShares,
        { recipient: await legacyReturn(), refundRecipient, maxDepositFee: depositFee },
      )
  const bridgeZone = await t.zoneClient(
    Account.fromSecp256k1(bridgeKeyPk, { access: cardholder.address }),
    true,
  )
  const zoneBalance = (token: Address, blockNumber?: bigint) =>
    userZone.readContract({
      address: token,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [cardholder.address],
      ...(blockNumber === undefined ? {} : { blockNumber }),
    })
  const zoneBefore = await shares()
  const feeTokenBefore = await zoneBalance(pathUsd)
  const fromBlock = await l1Public.getBlockNumber()
  const requested = performance.now()
  const request = await bridgeZone.sendTransactionSync({
    calls: withdrawalCalls(
      {
        token: earn.earnShare,
        to: cardGateway(t),
        amount: input,
        callbackGas: CALLBACK_GAS,
        fallbackRecipient: cardholder.address,
        data: callbackData,
      },
      withdrawalFee,
      t.endpoints ? true : 'legacy',
    ),
    feeToken: pathUsd,
  })
  const zoneReceiptMs = since(requested)
  assert(request.status === 'success', 'Bridge Zone key requested the Earn spend')
  const transactionFee = await zoneTransactionFeeFromChain(bridgeZone, request, cardholder.address)
  assert(
    withdrawalRequested(request).fee === withdrawalFee,
    'the Earn request charged its quoted withdrawal fee',
  )
  assertWithdrawalDebit(
    zoneBefore,
    await zoneBalance(earn.earnShare, request.blockNumber),
    input,
    withdrawalFee,
    0n,
  )
  assert(
    feeTokenBefore - (await zoneBalance(pathUsd, request.blockNumber)) === transactionFee,
    'the Earn request charged only its receipt fee in pathUSD',
  )
  step(
    15,
    `Bridge requested a ${formatUnits(SPEND, 6)} spend from Earn, up to ${formatUnits(maxShares, 6)} EarnShare (Zone tx ${request.transactionHash}, ${zoneReceiptMs} ms to receipt)`,
  )

  const { receipt: settlement, logs: settlementLogs } = await withdrawalSettlement(
    l1Public,
    t.zone.portal,
    request,
    fromBlock,
  )
  const events = t.endpoints
    ? parseEventLogs({
        abi: bridgeCardEndpointAbi,
        eventName: 'Settled',
        logs: settlementLogs.filter((log) => isAddressEqual(log.address, t.endpoints!.card)),
      }).filter((event) => event.args.ref === spendRef)
    : parseEventLogs({
        abi: programAbi,
        eventName: 'InputSpent',
        args: { ref: spendRef },
        logs: settlementLogs.filter((log) => isAddressEqual(log.address, program.program)),
      })
  assert(events.length === 1, 'one input debit for the Earn withdrawal')
  assert(
    paid(settlementLogs, program.settlement, earn.asset),
    'the settlement wallet received the vault asset',
  )
  assert(
    !names(settlement.logs, cardholder.address) &&
      !inputNames(
        await l1Public.getTransaction({ hash: settlement.transactionHash }),
        cardholder.address,
      ),
    'no L1 log or input of the settlement, callback data included, names the cardholder',
  )
  const debit = events[0]!.args
  const settled = {
    inputConsumed: 'output' in debit ? debit.input - debit.output : debit.inputConsumed,
  }
  assert(
    settled.inputConsumed <= maxShares,
    "the handler burned no more shares than Bridge's quote",
  )
  const routed = t.endpoints
    ? endpointPaid(settlementLogs, t.endpoints.card, program.clone)
    : routerSpent(settlementLogs, cardGateway(t))
  assert(
    isAddressEqual(routed.spender, paymentTarget(t)) &&
      routed.used === settled.inputConsumed &&
      routed.change === input - settled.inputConsumed,
    'the router used what the program consumed and returned the rest of the withdrawal',
  )
  const carded = privatePayment(t, settlementLogs, spendRef)
  assert(
    carded.isPrivate &&
      isAddressEqual(carded.payer, cardGateway(t)) &&
      carded.sharesUsed === settled.inputConsumed,
    'the program recorded a private Earn spend paid by the router, with the shares it consumed',
  )
  let callbackGas: bigint | undefined
  if (t.l1.tracesCalls) {
    const trace = (await l1Public.request({
      method: 'debug_traceTransaction',
      params: [settlement.transactionHash, { tracer: 'callTracer' }],
    } as never)) as CallFrame
    const callbackFrame = findCall(
      trace,
      cardGateway(t),
      toFunctionSelector('onWithdrawalReceived(uint32,address,bytes32,address,uint128,bytes)'),
    )
    assert(
      callbackFrame?.gasUsed !== undefined,
      'Earn settlement trace contains the router callback',
    )
    callbackGas = BigInt(callbackFrame.gasUsed)
    console.log(
      `    router callback used ${callbackGas} gas for the Earn spend (limit ${CALLBACK_GAS}, settlement tx ${settlement.gasUsed})`,
    )
  }
  const after = await waitFor(
    'EarnShare change back in the Zone',
    shares,
    (v) => v === zoneBefore - settled.inputConsumed - withdrawalFee - depositFee,
  )
  const spent = zoneBefore - after
  assert(
    spent === settled.inputConsumed + withdrawalFee + depositFee,
    'the Zone balance paid only the burned shares and fees',
  )
  step(
    16,
    `Settlement wallet paid ${formatUnits(SPEND, 6)} in the vault asset, ${formatUnits(spent, 6)} EarnShare spent including fees, the rest back in the Zone, no L1 log names the cardholder`,
  )
  if (t.endpoints) {
    const { extra, card } = t.endpoints
    assert(extra && t.routerFlows, 'Missing local Earn and send targets')
    const alternate = t.endpoints.peer
    const base = {
      token: earn.earnShare,
      amount: 3_000_000n,
      callbackGas: CALLBACK_GAS,
      fallbackRecipient: cardholder.address,
    }
    const encrypted = await Actions.zone.encryptedDeposit.prepareRecipient(l1Public, {
      recipient: alternate,
      sender: extra.gateway,
      portalAddress: t.zone.portal,
      zoneId: t.zone.id,
    })
    // Well-formed: the Zone, not the endpoint, must refuse this redirect to another org.
    const data = await t.endpoints.encode(
      {
        route: extra.redeem,
        ref: keccak256(toHex(run)),
        payment: 0n,
        feeCap: depositFee,
        minNet: 1n,
      },
      encrypted,
    )
    await requireWithdrawalDenial(bridgeZone, { ...base, to: extra.gateway, data }, withdrawalFee)
    await requireWithdrawalDenial(
      bridgeZone,
      { ...base, to: t.routerFlows.router, data },
      withdrawalFee,
    )
    await requireWithdrawalDenial(
      bridgeZone,
      { ...base, to: card, fallbackRecipient: alternate, data: '0x11223344' },
      withdrawalFee,
    )
    assert((await shares()) === after, 'A refused withdrawal took shares')
    await retireKey(userZoneReceipts, cardholder.address, bridgeKey.address)
  }
  return { callbackGas, key: bridgeKey.address }
}

/**
 * Step 29: with endpoints, one private spend through the CardSpender and its own router, which a
 * rollback would return to. The Zone still accepts the router's request, which discloses no org.
 */
async function rollbackSpend(t: Prepared, run: string) {
  const { cardholder, endpoints, l1Public, program, refundRecipient } = t
  assert(endpoints, 'Missing endpoints to roll back from')
  const holder = await t.zoneClient(cardholder, true)
  const balance = () =>
    holder.readContract({
      address: pathUsd,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [cardholder.address],
    })
  await endpoints.enableRouter()
  const amount = 5_000_000n
  const [depositFee, reserve, withdrawalFee, before, recipient, fromBlock] = await Promise.all([
    l1Public.readContract({
      address: t.zone.portal,
      abi: portalAbi,
      functionName: 'calculateDepositFee',
    }),
    bounceReserve(l1Public, t.zone.portal),
    holder.readContract({
      address: outbox,
      abi: outboxAbi,
      functionName: 'calculateWithdrawalFee',
      args: [CALLBACK_GAS],
    }),
    balance(),
    Actions.zone.encryptedDeposit.prepareRecipient(l1Public, {
      recipient: cardholder.address,
      sender: program.router,
      portalAddress: t.zone.portal,
      zoneId: t.zone.id,
    }),
    l1Public.getBlockNumber(),
  ])
  const change = depositFee + reserve + 1n
  const spendRef = keccak256(toHex(`zone-e2e.${run}.rollback`))
  const request = await holder.sendTransactionSync({
    calls: withdrawalCalls(
      {
        token: pathUsd,
        to: program.router,
        amount: amount + change,
        callbackGas: CALLBACK_GAS,
        fallbackRecipient: cardholder.address,
        data: spendCallback(
          program,
          {
            program: program.program,
            token: pathUsd,
            amount,
            destination: program.settlement,
            destinationHint: 0n,
            vault: zeroAddress,
            fromVault: 0n,
            maxShares: 0n,
            ref: spendRef,
          },
          amount,
          { recipient, refundRecipient, maxDepositFee: depositFee },
        ),
      },
      withdrawalFee,
      'legacy',
    ),
    feeToken: pathUsd,
  })
  assert(request.status === 'success', 'the Zone accepted the router request')
  const { logs } = await withdrawalSettlement(l1Public, t.zone.portal, request, fromBlock)
  const routed = routerSpent(logs, program.router)
  const carded = cardSpent(logs, program.program, spendRef, program.clone)
  assert(
    routed.used === amount &&
      routed.change === change &&
      carded.amount === amount &&
      carded.isPrivate &&
      isAddressEqual(carded.payer, program.router),
    'the CardSpender recorded a private spend paid by its own router',
  )
  const transactionFee = await zoneTransactionFeeFromChain(holder, request, cardholder.address)
  await waitFor(
    'the router change',
    balance,
    (v) => v === before - amount - withdrawalFee - transactionFee - depositFee,
  )
  step(
    29,
    `Rollback: the program's own router and CardSpender paid ${formatUnits(amount, 6)} on the same Portal, change back in the Zone`,
  )
}

/** Room in the public key's pathUSD limit for the fees its spends pay in pathUSD. */
const PUBLIC_FEE_BUDGET = 10_000_000n

/**
 * Step 17: public spends, each one L1 transaction from the cardholder's account that approves the
 * exact amount to the CardSpender, calls its `spend`, and clears the approval, signed with a Bridge
 * access key the cardholder scoped to those two calls. The program pays through the clone.
 */
async function publicSpend(t: Prepared, run: string) {
  const { cardholder, program } = t
  const l1Public = t.l1Public
  const bridgeKeyPk = generatePrivateKey()
  const bridgeKey = privateKeyToAccount(bridgeKeyPk).address
  const limit = BigInt(PUBLIC_SPENDS) * SPEND + PUBLIC_FEE_BUDGET
  // Sent, then awaited: a synchronous send can outlast the public RPC proxy's 1 s limit.
  const authorized = await t.l1Wallet(cardholder).accessKey.authorize({
    accessKey: { accessKeyAddress: bridgeKey, keyType: 'secp256k1' },
    expiry: Math.floor(Date.now() / 1000) + 86_400,
    limits: [{ token: pathUsd, limit, period: 30 * 86_400 }],
    scopes: [
      { address: pathUsd, selector: 'approve(address,uint256)', recipients: [program.program] },
      { address: program.program, selector: PROGRAM_SPEND_SELECTOR },
    ],
    feeToken: pathUsd,
  })
  const authorization = await l1Public.waitForTransactionReceipt({
    hash: authorized,
    timeout: 180_000,
  })
  assert(authorization.status === 'success', 'the cardholder authorized the public spend key')
  const bridgeL1 = t.l1Wallet(Account.fromSecp256k1(bridgeKeyPk, { access: cardholder.address }))
  const publicMs: number[] = []
  const publicGas: bigint[] = []
  let recovered = 0
  for (let i = 0; i < PUBLIC_SPENDS; i++) {
    const spend = {
      program: program.program,
      token: pathUsd,
      amount: SPEND,
      destination: program.settlement,
      destinationHint: 0n,
      vault: zeroAddress,
      fromVault: 0n,
      maxShares: 0n,
      ref: keccak256(toHex(`zone-e2e.${run}.public.${i}`)),
    }
    const sent = await sendL1Sync(bridgeL1, l1Public, [
      {
        to: pathUsd,
        data: encodeFunctionData({
          abi: erc20Abi,
          functionName: 'approve',
          args: [program.program, SPEND],
        }),
      },
      {
        to: program.program,
        data: encodeFunctionData({ abi: programAbi, functionName: 'spend', args: [spend] }),
      },
      {
        to: pathUsd,
        data: encodeFunctionData({
          abi: erc20Abi,
          functionName: 'approve',
          args: [program.program, 0n],
        }),
      },
    ])
    const receipt = sent.receipt
    publicMs.push(sent.ms)
    if (sent.recovered) recovered++
    assert(receipt.status === 'success', 'public spend settled in one L1 transaction')
    assert(paid(receipt.logs, program.settlement), 'public spend paid the settlement wallet')
    const carded = cardSpent(receipt.logs, program.program, spend.ref, program.clone)
    assert(
      !carded.isPrivate && isAddressEqual(carded.payer, cardholder.address),
      'the CardSpender recorded a public spend paid by the cardholder',
    )
    publicGas.push(receipt.gasUsed)
  }
  console.log(
    `    public spend used ${publicGas.join(', ')} gas (median ${median(publicGas.map(Number))})`,
  )
  const { remaining } = await l1Public.accessKey.getRemainingLimit({
    account: cardholder.address,
    accessKey: bridgeKey,
    token: pathUsd,
  })
  assert(
    remaining <= limit - BigInt(PUBLIC_SPENDS) * SPEND,
    "the spends counted against the access key's limit",
  )
  step(
    17,
    `Public spend with a Bridge access key: ${PUBLIC_SPENDS} single L1 transactions settled, submit to receipt ${publicMs.join(', ')} ms (median ${median(publicMs)})` +
      (recovered ? `; ${recovered} cut off by the RPC proxy at 1 s and read back by hash` : ''),
  )
  return { publicMs, publicGas }
}

async function main() {
  const args = process.argv.slice(2)
  const target = args.includes('--target') ? args[args.indexOf('--target') + 1] : 'local'
  if (target !== 'local' && target !== 'moderato')
    throw new Error(`unknown target ${target}: use local or moderato`)
  execFileSync('forge', ['build'], { cwd: root, stdio: 'ignore', env: forgeEnv() })

  const t =
    target === 'local'
      ? await local(step, { earn: args.includes('--earn') })
      : await hosted(step, { admit: args.includes('--admit') })
  const run = `${t.name}.${randomUUID()}`
  try {
    const privateResult = t.blocked.length === 0 ? await privateSpend(t, run) : undefined
    if (!privateResult)
      for (const reason of t.blocked) console.log(`BLOCKED private steps 5-16: ${reason}`)
    if (privateResult && t.endpoints) await cardReturns(t, run)
    const earnResult = privateResult && t.earn ? await earnSpend(t, run, t.earn) : undefined
    if (privateResult && !t.earn)
      console.log('    no Earn vault on this target: Earn steps 13-16 skipped')
    const { publicMs, publicGas } = await publicSpend(t, run)
    const keys = [privateResult?.key, earnResult?.key].filter((k): k is Address => !!k)
    if (privateResult && t.earn && t.routerFlows) {
      if (t.endpoints) await t.endpoints.enableHolderFlows(await t.zoneClient(t.cardholder), keys)
      await routerFlows(t, run, t.routerFlows, t.earn)
    } else console.log('    no additional router flows on this target: steps 18-28 skipped')
    if (t.endpoints) await rollbackSpend(t, run)
    if (t.endpoints) await t.endpoints.releaseHolder(await t.zoneClient(t.cardholder), keys)

    mkdirSync(resolve(root, 'reports'), { recursive: true })
    const latency = {
      target: t.name,
      l1ChainId: t.l1.chainId,
      zoneChainId: t.zone.chainId,
      zoneRequestToZoneReceiptMs: privateResult?.zoneReceiptMs ?? null,
      zoneReceiptToL1SettlementMs: privateResult?.l1SettlementMs ?? null,
      publicSubmitToReceiptMs: publicMs,
      privateCallbackGas: privateResult?.callbackGas?.toString() ?? null,
      earnCallbackGas: earnResult?.callbackGas?.toString() ?? null,
      publicSpendGas: publicGas.map(String),
      ...(t.l1.blockTime ? { l1BlockTime: t.l1.blockTime } : {}),
      ...(t.zone.batchIntervalBlocks
        ? { zoneBatchIntervalBlocks: t.zone.batchIntervalBlocks }
        : {}),
    }
    writeFileSync(
      resolve(root, `reports/zone-e2e-latency-${t.name}.json`),
      `${JSON.stringify(latency, null, 2)}\n`,
    )

    if (!privateResult) {
      console.log(`zone e2e (${t.name}): public checks passed, private steps BLOCKED`)
      process.exitCode = EXIT_BLOCKED
      return
    }
    console.log(`zone e2e (${t.name}): all checks passed`)
  } finally {
    await t.close()
  }
}

main().catch((error) => {
  console.error(error)
  process.exit(1)
})
