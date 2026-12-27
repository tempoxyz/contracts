// The default stack uses one router for every operation. The T15 lane uses shared Earn and card
// endpoints, keeping a send-only router for SendSpender. Both exercise Earn deposit and
// redeem of a private stablecoin that converts to the vault asset at par through a DirectPropAMM pool,
// private payments through the program clone, sends through a SendSpender, refunds
// into the Zone, and the guards that bounce a withdrawal back into the Zone. Each flow is a real Zone
// withdrawal the sequencer batches to the L1, where the portal calls the router; the checks read the
// L1 settlement and the cardholder's Zone balance once any return lands.
import { writeFileSync } from 'node:fs'
import { resolve } from 'node:path'
import {
  encodeAbiParameters,
  erc20Abi,
  formatUnits,
  isAddressEqual,
  keccak256,
  parseAbi,
  parseAbiParameters,
  parseEventLogs,
  toFunctionSelector,
  toHex,
  zeroAddress,
  type Address,
  type Hex,
  type Log,
} from 'viem'
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from 'viem/accounts'
import { Actions } from 'viem/tempo'
import { bounceReserve, withdrawalCalls } from '../../../endpoints/interface.js'
import { callbackOutput } from '../../../modules/zone/delivery.js'
import { endpointPaid, paymentTarget, privatePayment } from './endpoints.js'

import {
  artifact,
  assert,
  CALLBACK_GAS,
  cardSpendType,
  findCall,
  names,
  inputNames,
  OP_SPEND,
  outbox,
  outboxAbi,
  pathUsd,
  revertData,
  spendDataType,
  step,
  waitFor,
  withdrawalRequested,
  withdrawalSettlement,
  type CallFrame,
} from './support.js'
import {
  portalAbi,
  root,
  type EarnTarget,
  type Prepared,
  type RouterFlowsTarget,
  routerFlowsDeposit,
} from './targets.js'

/** ZoneRouter.CallbackData, the callback data of ops 0 (deposit) and 1 (redeem). */
const earnDataType = parseAbiParameters([
  'CallbackData data',
  'struct CallbackData { uint8 op; uint128 minVaultAssets; uint128 minEarnShares; uint128 minOutputAmount; bytes32 actionId; ZoneReturn zoneReturn; }',
  'struct ZoneReturn { uint256 keyIndex; DepositPayload encrypted; address refundRecipient; }',
  'struct DepositPayload { bytes32 ephemeralPubkeyX; uint8 ephemeralPubkeyYParity; bytes ciphertext; bytes12 nonce; bytes16 tag; }',
])
/** SendSpender.Send: pay to exactly amount of token, redeemed from vault's EarnShare when vault is set. */
const sendType = parseAbiParameters([
  'Send send',
  'struct Send { address to; address token; uint128 amount; address vault; bytes32 ref; }',
])
const OP_DEPOSIT = 0
const OP_REDEEM = 1

const vaultAbi = parseAbi([
  'function previewRedeem(uint256 earnShares) view returns (uint256)',
  'function previewWithdraw(uint256 assets) view returns (uint256)',
  'function deposit(uint256 assets, address receiver, uint256 minEarnShares) returns (uint256)',
  'event Deposited(address indexed caller, address indexed receiver, uint256 assets, uint256 earnShares)',
])
const funderAbi = parseAbi(['function fund(address token, address receiver, uint256 amount)'])
const poolAbi = parseAbi([
  'function pause()',
  'function unpause()',
  'function setGuardian(address guardian)',
])
const portalAdminAbi = parseAbi([
  'function setAccessMode(bool enforced)',
  'function setGatewayMode(bool enforced)',
  'function setGateway(address account, bool allowed)',
  'function setAllowedAccount(address account, bool allowed)',
  'function depositEncrypted(address token, uint128 amount, uint256 keyIndex, (bytes32 ephemeralPubkeyX, uint8 ephemeralPubkeyYParity, bytes ciphertext, bytes12 nonce, bytes16 tag) encrypted, address tempoRefundRecipient) returns (bytes32)',
  'error AccountNotAllowed(address account)',
])

const onWithdrawal = toFunctionSelector(
  'onWithdrawalReceived(uint32,address,bytes32,address,uint128,bytes)',
)
const deliverWithdrawal = toFunctionSelector(
  'deliverWithdrawal(address,address,uint128,bytes32,uint64,bytes)',
)

/** Bridge quotes an Earn spend at the live share cost plus this tolerance. */
const SHARE_TOLERANCE_BPS = 50n
const usd = (amount: bigint) => formatUnits(amount, 6)

/** One flow's L1 settlement: whether the router's callback succeeded, its receipt and callback gas. */
type Settlement = {
  gateway: Address
  ok: boolean
  /** The outbox withdrawal fee, taken from the withdrawn token on top of the amount. */
  fee: bigint
  logs: Log[]
  callbackGas?: bigint
  /** What a failed callback reverted with: the gateway or, once the gateway accepted, the Portal. */
  refusal?: string
}

/** Steps 18 to 28, 25 to 27 only with the admin keys. Returns each flow's callback gas for the report. */
export async function routerFlows(
  t: Prepared,
  run: string,
  r: RouterFlowsTarget,
  earn: EarnTarget,
) {
  const { cardholder, program, refundRecipient } = t
  const l1Public = t.l1Public
  const userZone = await t.zoneClient(cardholder, true)
  const ref = (label: string) => keccak256(toHex(`zone-e2e.${run}.router.${label}`))
  const gas: Record<string, bigint | null> = {}

  const zoneBalance = (token: Address) =>
    userZone.readContract({
      address: token,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [cardholder.address],
    })
  const l1Balance = (token: Address, account: Address) =>
    l1Public.readContract({
      address: token,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [account],
    })
  // Sent, then awaited by hash: a synchronous send can outlast the public RPC proxy's 1 s limit.
  const l1Write = async (account: PrivateKeyAccount, request: object) => {
    const hash = await t.l1Wallet(account).writeContract({ ...request, feeToken: pathUsd } as never)
    const receipt = await l1Public.waitForTransactionReceipt({ hash, timeout: 180_000 })
    // A replacement at the same nonce resolves with its own receipt, which proves nothing about ours.
    assert(
      receipt.transactionHash === hash && receipt.status === 'success',
      `L1 transaction ${hash} succeeded`,
    )
    return receipt
  }
  const [depositFee, bouncebackFee] = await Promise.all([
    l1Public.readContract({
      address: t.zone.portal,
      abi: portalAbi,
      functionName: 'calculateDepositFee',
    }),
    bounceReserve(l1Public, t.zone.portal),
  ])
  // A spend or send returns what its spender (the CardSpender or the SendSpender) did not use as an
  // encrypted deposit, which the portal rejects below its fees, so each carries change that covers
  // them.
  const change = depositFee + bouncebackFee + 1n

  /** An encrypted deposit of amount token from account into the cardholder's Zone balance. */
  async function depositIntoZone(account: PrivateKeyAccount, token: Address, amount: bigint) {
    await l1Write(account, {
      address: token,
      abi: erc20Abi,
      functionName: 'approve',
      args: [t.zone.portal, amount],
    })
    const hash = await t.l1Wallet(account).zone.encryptedDeposit({
      amount,
      portalAddress: t.zone.portal,
      recipient: cardholder.address,
      token,
      zoneId: t.zone.id,
    })
    const receipt = await l1Public.waitForTransactionReceipt({ hash, timeout: 180_000 })
    assert(receipt.status === 'success', 'the encrypted deposit succeeded')
    return receipt
  }

  /** The encrypted return to the cardholder that the router deposits back into the Zone. */
  const zoneReturn = async (sender = r.router) => {
    const recipient = await Actions.zone.encryptedDeposit.prepareRecipient(l1Public, {
      recipient: cardholder.address,
      sender,
      portalAddress: t.zone.portal,
      zoneId: t.zone.id,
    })
    return {
      keyIndex: recipient.keyIndex,
      encrypted: {
        ephemeralPubkeyX: recipient.encrypted.ephemeralPubkeyX,
        ephemeralPubkeyYParity: recipient.encrypted.ephemeralPubkeyYParity,
        ciphertext: recipient.encrypted.ciphertext,
        nonce: recipient.encrypted.nonce,
        tag: recipient.encrypted.tag,
      },
      refundRecipient,
    }
  }
  // amount is the withdrawal amount, in the input token.
  // The router's minimums are gross and the endpoint's is net. A redemption returns its vault assets
  // at par, so both of its floors are net floors after the fee.
  const netFloor = (op: number, minVaultAssets: bigint, minOutputAmount: bigint) => {
    const gross =
      op === OP_DEPOSIT || minVaultAssets < minOutputAmount ? minOutputAmount : minVaultAssets
    return gross > depositFee ? gross - depositFee : 1n
  }
  const earnData = async (
    op: number,
    amount: bigint,
    minVaultAssets: bigint,
    minOutputAmount: bigint,
    label: string,
  ) =>
    t.endpoints?.extra
      ? {
          to: t.endpoints.extra.gateway,
          data: await t.endpoints.encode(
            {
              route: op === OP_DEPOSIT ? t.endpoints.extra.deposit : t.endpoints.extra.redeem,
              ref: ref(label),
              payment: 0n,
              minNet: netFloor(op, minVaultAssets, minOutputAmount),
              feeCap: depositFee,
            },
            await zoneReturn(t.endpoints.extra.gateway),
          ),
        }
      : encodeAbiParameters(earnDataType, [
          {
            op,
            minVaultAssets,
            // EarnVault rejects a zero share minimum.
            minEarnShares: op === OP_DEPOSIT ? 1n : 0n,
            minOutputAmount,
            actionId: ref(label),
            zoneReturn: await zoneReturn(),
          },
        ])
  const spendData = async (spender: Address, maxInput: bigint, spenderData: Hex) =>
    encodeAbiParameters(spendDataType, [
      {
        op: OP_SPEND,
        spender,
        maxInput,
        spenderData,
        zoneReturn: { ...(await zoneReturn()), maxDepositFee: depositFee },
      },
    ])
  const cardData = async (
    token: Address,
    amount: bigint,
    vault: Address,
    maxShares: bigint,
    label: string,
    noChange = false,
  ) =>
    t.endpoints
      ? {
          to: t.endpoints.card,
          data: await t.endpoints.instruction({
            input: vault === zeroAddress ? token : earn.earnShare,
            amount: (vault === zeroAddress ? amount : maxShares) + (noChange ? 0n : change),
            payment: amount,
            ref: ref(label),
            feeCap: noChange ? 0n : depositFee,
            change: noChange ? 0n : change,
          }),
        }
      : spendData(
          program.program,
          vault === zeroAddress ? amount : maxShares,
          encodeAbiParameters(cardSpendType, [
            {
              program: program.program,
              token,
              amount,
              destination: program.settlement,
              destinationHint: 0n,
              vault,
              fromVault: vault === zeroAddress ? 0n : amount,
              maxShares,
              ref: ref(label),
            },
          ]),
        )
  const sendData = (
    to: Address,
    token: Address,
    amount: bigint,
    vault: Address,
    maxInput: bigint,
    label: string,
  ) =>
    spendData(
      r.sendSpender,
      maxInput,
      encodeAbiParameters(sendType, [{ to, token, amount, vault, ref: ref(label) }]),
    )
  const maxShares = async (assets: bigint) => {
    const live = await l1Public.readContract({
      address: earn.vault,
      abi: vaultAbi,
      functionName: 'previewWithdraw',
      args: [assets],
    })
    return live + (live * SHARE_TOLERANCE_BPS) / 10_000n + 1n
  }

  /**
   * Withdraws amount token from the cardholder's Zone balance to the router with callback data, waits
   * for the portal to process it on the L1, and returns that settlement.
   */
  async function withdraw(
    token: Address,
    amount: bigint,
    call: Hex | { to: Address; data: Hex },
    flow: string,
  ): Promise<Settlement> {
    const { to: gateway, data } = typeof call === 'string' ? { to: r.router, data: call } : call
    const fee = await userZone.readContract({
      address: outbox,
      abi: outboxAbi,
      functionName: 'calculateWithdrawalFee',
      args: [CALLBACK_GAS],
    })
    const fromBlock = await l1Public.getBlockNumber()
    const request = await userZone.sendTransactionSync({
      calls: withdrawalCalls(
        {
          token,
          to: gateway,
          amount,
          callbackGas: CALLBACK_GAS,
          fallbackRecipient: cardholder.address,
          data,
        },
        fee,
        typeof call === 'string' ? 'legacy' : true,
      ),
      feeToken: pathUsd,
    })
    assert(request.status === 'success', `${flow}: the Zone accepted the withdrawal request`)
    const { receipt, ok, logs } = await withdrawalSettlement(
      l1Public,
      t.zone.portal,
      request,
      fromBlock,
      'observe',
    )
    const settlement: Settlement = { gateway, ok, fee, logs }
    if (t.l1.tracesCalls) {
      const trace = (await l1Public.request({
        method: 'debug_traceTransaction',
        params: [receipt.transactionHash, { tracer: 'callTracer' }],
      } as never)) as CallFrame
      if (ok) {
        const frame = findCall(trace, gateway, onWithdrawal)
        if (frame?.gasUsed) settlement.callbackGas = BigInt(frame.gasUsed)
      } else {
        const { senderTag } = withdrawalRequested(request)
        const output = callbackOutput(trace, { receiver: gateway, senderTag })
        settlement.refusal = output?.startsWith(onWithdrawal)
          ? findCall(trace, t.zone.portal, deliverWithdrawal)?.output
          : output
      }
    }
    gas[flow] = settlement.callbackGas ?? null
    assert(
      !names(receipt.logs, cardholder.address) &&
        !inputNames(
          await l1Public.getTransaction({ hash: receipt.transactionHash }),
          cardholder.address,
        ),
      `${flow}: no L1 log of the settlement names the cardholder`,
    )
    return settlement
  }

  /**
   * The net token the settlement's own transfers moved into account. Read from its logs, not balances,
   * so other transfers to a shared account (testnet's pool and settlement wallet) never count.
   */
  const moved = (token: Address, account: Address, s: Settlement) =>
    parseEventLogs({
      abi: erc20Abi,
      eventName: 'Transfer',
      logs: s.logs.filter((log) => isAddressEqual(log.address, token)),
    }).reduce(
      (net, { args }) =>
        net +
        (isAddressEqual(args.to, account) ? args.value : 0n) -
        (isAddressEqual(args.from, account) ? args.value : 0n),
      0n,
    )
  const routerEvent = (s: Settlement, eventName: 'EarnDeposit' | 'EarnRedeem' | 'Spent') => {
    if (t.endpoints && eventName === 'Spent' && s.gateway === t.endpoints.card)
      return endpointPaid(s.logs, s.gateway, program.clone) as Record<string, bigint | Address>
    const events = parseEventLogs({
      abi: artifact('ZoneRouter').abi,
      eventName,
      logs: s.logs.filter((log) => isAddressEqual(log.address, s.gateway)),
    })
    assert(events.length === 1, `one router ${eventName} event in the settlement`)
    return (events[0] as unknown as { args: Record<string, bigint | Address> }).args
  }
  /** The callback failed with exactly this error, not out of gas or for another reason. */
  const requireRefusal = (s: Settlement, error: string, flow: string) =>
    assert(
      !s.ok && s.refusal === toFunctionSelector(error),
      `${flow}: expected ${error}, got ${s.ok ? 'a settlement' : (s.refusal ?? 'no callback')}`,
    )
  const gasNote = (s: Settlement) => (s.callbackGas ? `, callback ${s.callbackGas} gas` : '')
  /** Waits for the cardholder's Zone balance of token to reach expected, once any return lands. */
  const zoneSettles = (token: Address, expected: bigint, label: string) =>
    waitFor(
      label,
      () => zoneBalance(token),
      (v) => v === expected,
      500,
    )

  // Funds the cardholder's private stablecoin balance in the Zone.
  const funded = 500_000_000n
  await l1Write(cardholder, {
    address: earn.funder,
    abi: funderAbi,
    functionName: 'fund',
    args: [r.privateAsset, cardholder.address, funded],
  })
  const privateStart = await zoneBalance(r.privateAsset)
  const zoneDeposit = await depositIntoZone(cardholder, r.privateAsset, funded)
  await Actions.zone.waitForTempoBlock(userZone, {
    pollingInterval: 500,
    tempoBlockNumber: zoneDeposit.blockNumber,
    timeout: 180_000,
  })
  await zoneSettles(
    r.privateAsset,
    privateStart + funded - depositFee,
    'the private stablecoin deposit',
  )
  // The Earn deposit's own shares all go back out (step 20 redeems all but the converting send), so
  // the Earn spend and sends draw on an Earn position deposited straight into the vault.
  const earnFunded = 50_000_000n
  await l1Write(cardholder, {
    address: earn.funder,
    abi: funderAbi,
    functionName: 'fund',
    args: [earn.asset, cardholder.address, earnFunded],
  })
  await l1Write(cardholder, {
    address: earn.asset,
    abi: erc20Abi,
    functionName: 'approve',
    args: [earn.vault, earnFunded],
  })
  const vaultDeposit = await l1Write(cardholder, {
    address: earn.vault,
    abi: vaultAbi,
    functionName: 'deposit',
    args: [earnFunded, cardholder.address, 1n],
  })
  // Only this deposit's shares move into the Zone, never another credit to the cardholder.
  const deposited = parseEventLogs({
    abi: vaultAbi,
    eventName: 'Deposited',
    logs: vaultDeposit.logs.filter((log) => isAddressEqual(log.address, earn.vault)),
  })
  assert(
    deposited.length === 1 &&
      isAddressEqual(deposited[0]!.args.caller, cardholder.address) &&
      isAddressEqual(deposited[0]!.args.receiver, cardholder.address) &&
      deposited[0]!.args.assets === earnFunded,
    'the vault recorded the Earn position deposit',
  )
  const minted = deposited[0]!.args.earnShares
  const sharesStart = await zoneBalance(earn.earnShare)
  const sharesDeposit = await depositIntoZone(cardholder, earn.earnShare, minted)
  await Actions.zone.waitForTempoBlock(userZone, {
    pollingInterval: 500,
    tempoBlockNumber: sharesDeposit.blockNumber,
    timeout: 180_000,
  })
  await zoneSettles(earn.earnShare, sharesStart + minted - depositFee, 'the EarnShare deposit')
  step(
    18,
    `Cardholder moved ${usd(funded)} of the private stablecoin and ${usd(minted)} EarnShare into the Zone; send router ${r.router}`,
  )

  // The pool is shared on testnet: the redeem returns about the deposit less a send, and the
  // converting send in step 24 converts exactly the rest, so this run's conversions net to zero on it.
  const send = 10_000_000n
  let redeemed = 0n

  // Earn deposit: the private stablecoin converts to the vault asset at par, then into EarnShare.
  {
    const amount = routerFlowsDeposit
    const [privateBefore, sharesBefore] = await Promise.all([
      zoneBalance(r.privateAsset),
      zoneBalance(earn.earnShare),
    ])
    const s = await withdraw(
      r.privateAsset,
      amount,
      await earnData(OP_DEPOSIT, amount, amount, 0n, 'deposit'),
      'Earn deposit',
    )
    assert(s.ok, 'Earn deposit: the router callback succeeded')
    const event = routerEvent(s, 'EarnDeposit')
    assert(
      event.inputAmount === amount && event.vaultAssets === amount,
      'Earn deposit: converted 1:1 at par',
    )
    const [poolIn, poolOut] = [moved(r.privateAsset, r.pool, s), moved(earn.asset, r.pool, s)]
    assert(
      poolIn === amount && poolOut === -amount,
      'Earn deposit: the pool took the stablecoin and paid the vault asset 1:1',
    )
    const shares = event.earnShares as bigint
    await zoneSettles(
      earn.earnShare,
      sharesBefore + shares - depositFee,
      'Earn deposit: EarnShare back in the Zone',
    )
    assert(
      (await zoneBalance(r.privateAsset)) === privateBefore - amount - s.fee,
      'Earn deposit: only the deposit left the Zone',
    )
    step(
      19,
      `Earn deposit: ${usd(amount)} private stablecoin converted at par and deposited, ${usd(shares)} EarnShare back in the Zone${gasNote(s)}`,
    )
  }

  // Earn redeem: EarnShare redeems to the vault asset, which converts back to the private stablecoin.
  {
    const shares = await l1Public.readContract({
      address: earn.vault,
      abi: vaultAbi,
      functionName: 'previewWithdraw',
      args: [routerFlowsDeposit - send],
    })
    const expected = await l1Public.readContract({
      address: earn.vault,
      abi: vaultAbi,
      functionName: 'previewRedeem',
      args: [shares],
    })
    const privateBefore = await zoneBalance(r.privateAsset)
    const s = await withdraw(
      earn.earnShare,
      shares,
      await earnData(OP_REDEEM, shares, expected, expected, 'redeem'),
      'Earn redeem',
    )
    assert(s.ok, 'Earn redeem: the router callback succeeded')
    const event = routerEvent(s, 'EarnRedeem')
    const out = event.outputAmount as bigint
    assert(
      out === event.vaultAssets && out >= expected,
      'Earn redeem: converted 1:1 at par, at least the preview',
    )
    const [poolIn, poolOut] = [moved(earn.asset, r.pool, s), moved(r.privateAsset, r.pool, s)]
    assert(
      poolIn === out && poolOut === -out,
      'Earn redeem: the pool took the vault asset and paid the stablecoin 1:1',
    )
    redeemed = out
    await zoneSettles(
      r.privateAsset,
      privateBefore + out - depositFee,
      'Earn redeem: the stablecoin back in the Zone',
    )
    step(
      20,
      `Earn redeem: ${usd(shares)} EarnShare redeemed and converted at par, ${usd(out)} private stablecoin back in the Zone${gasNote(s)}`,
    )
  }

  // Both gateways pay through the same program clone.
  const spend = 20_000_000n
  {
    const privateBefore = await zoneBalance(r.privateAsset)
    const s = await withdraw(
      r.privateAsset,
      spend + change,
      await cardData(r.privateAsset, spend, zeroAddress, 0n, 'card.stablecoin'),
      'Card spend, private stablecoin',
    )
    assert(s.ok, 'stablecoin card spend: the router callback succeeded')
    const spent = routerEvent(s, 'Spent')
    assert(
      isAddressEqual(spent.spender as Address, paymentTarget(t)) &&
        spent.used === spend &&
        spent.change === change,
      'stablecoin card spend: the program used the spend, the router returned the change',
    )
    const carded = privatePayment(t, s.logs, ref('card.stablecoin'))
    assert(
      carded.isPrivate && isAddressEqual(carded.payer, s.gateway),
      'stablecoin card spend: the program recorded a private spend paid by the router',
    )
    assert(
      moved(r.privateAsset, program.settlement, s) === spend,
      'stablecoin card spend: settlement wallet paid',
    )
    await zoneSettles(
      r.privateAsset,
      privateBefore - spend - depositFee - s.fee,
      'stablecoin card spend: change back in the Zone',
    )
    step(
      21,
      `Card spend from the private stablecoin: settlement wallet paid ${usd(spend)}, change back in the Zone${gasNote(s)}`,
    )
  }
  {
    const quote = await maxShares(spend)
    const sharesBefore = await zoneBalance(earn.earnShare)
    const s = await withdraw(
      earn.earnShare,
      quote + change,
      await cardData(earn.asset, spend, earn.vault, quote, 'card.earn'),
      'Card spend, private Earn',
    )
    assert(s.ok, 'Earn card spend: the router callback succeeded')
    const spent = routerEvent(s, 'Spent')
    const used = spent.used as bigint
    assert(used <= quote, "Earn card spend: burned no more shares than Bridge's quote")
    const carded = privatePayment(t, s.logs, ref('card.earn'))
    assert(
      carded.isPrivate && isAddressEqual(carded.payer, s.gateway) && carded.sharesUsed === used,
      'Earn card spend: the program recorded a private spend of the shares the router used',
    )
    assert(
      moved(earn.asset, program.settlement, s) === spend,
      'Earn card spend: settlement wallet paid in the vault asset',
    )
    await zoneSettles(
      earn.earnShare,
      sharesBefore - used - depositFee - s.fee,
      'Earn card spend: unused shares back in the Zone',
    )
    step(
      22,
      `Card spend from Earn: settlement wallet paid ${usd(spend)} of the vault asset for ${usd(used)} EarnShare, the rest back in the Zone${gasNote(s)}`,
    )
  }

  // Sends to a public address through the SendSpender.
  const recipient = privateKeyToAccount(generatePrivateKey()).address
  {
    const s = await withdraw(
      r.privateAsset,
      send + change,
      await sendData(recipient, r.privateAsset, send, zeroAddress, send, 'send.stablecoin'),
      'Send, stablecoin',
    )
    assert(
      s.ok && (await l1Balance(r.privateAsset, recipient)) === send,
      'stablecoin send: recipient paid',
    )
    const shares = (await zoneBalance(earn.earnShare)) / 10n
    const s2 = await withdraw(
      earn.earnShare,
      shares + change,
      await sendData(recipient, earn.earnShare, shares, zeroAddress, shares, 'send.share'),
      'Send, EarnShare',
    )
    assert(
      s2.ok && (await l1Balance(earn.earnShare, recipient)) === shares,
      'EarnShare send: recipient holds the shares',
    )
    step(
      23,
      `Sends: ${usd(send)} private stablecoin and ${usd(shares)} EarnShare paid to a public address${gasNote(s)}`,
    )
  }
  {
    const quote = await maxShares(send)
    const s = await withdraw(
      earn.earnShare,
      quote + change,
      await sendData(recipient, earn.asset, send, earn.vault, quote, 'send.redeem'),
      'Send, Earn as vault asset',
    )
    assert(
      s.ok && (await l1Balance(earn.asset, recipient)) === send,
      'Earn send: recipient paid the vault asset',
    )
    assert(moved(earn.asset, r.pool, s) === 0n, 'Earn send: no conversion')
    // The redeem's share quote rounds up, and the shared venue prices shares from its live balance, so
    // the redeem may return more than the deposit less a send, leaving nothing of the run's to convert.
    const converted = routerFlowsDeposit - redeemed
    assert(converted <= send, 'converting send: the redeem left at most a send to convert')
    if (converted <= 0n)
      step(
        24,
        `Sends from Earn: ${usd(send)} of the vault asset; the redeem returned the whole deposit, so no converting send${gasNote(s)}`,
      )
    else {
      const quote2 = await maxShares(converted)
      const before = await l1Balance(r.privateAsset, recipient)
      const s2 = await withdraw(
        earn.earnShare,
        quote2 + change,
        await sendData(recipient, r.privateAsset, converted, earn.vault, quote2, 'send.convert'),
        'Send, Earn converted at par',
      )
      assert(
        s2.ok && (await l1Balance(r.privateAsset, recipient)) - before === converted,
        'converting send: recipient paid the stablecoin',
      )
      const [poolIn, poolOut] = [moved(earn.asset, r.pool, s2), moved(r.privateAsset, r.pool, s2)]
      assert(
        poolIn === converted && poolOut === -converted,
        'converting send: the pool converted 1:1 at par',
      )
      step(
        24,
        `Sends from Earn: ${usd(send)} of the vault asset, and ${usd(converted)} converted to the private stablecoin at par${gasNote(s2)}`,
      )
    }
  }

  // An explicitly converted payment is a stablecoin payment in the program, not a TS share burn.
  if (t.endpoints?.extra) {
    const amount = 3_000_000n
    const input = (await maxShares(amount)) + change
    const before = await zoneBalance(earn.earnShare)
    const id = ref('card.convert')
    const to = t.endpoints.card
    const data = await t.endpoints.instruction({
      input: earn.earnShare,
      amount: input,
      payment: amount,
      ref: id,
      feeCap: depositFee,
      change,
      converted: true,
    })
    const s = await withdraw(earn.earnShare, input, { to, data }, 'Card spend, converted Earn')
    assert(s.ok, 'Converted card payment failed')
    const payment = endpointPaid(s.logs, to, program.clone)
    const carded = privatePayment(t, s.logs, id)
    assert(
      payment.id === t.endpoints.extra.converted &&
        payment.used <= input - change &&
        carded.amount === amount &&
        carded.sharesUsed === 0n &&
        moved(earn.asset, r.pool, s) === amount &&
        moved(r.privateAsset, r.pool, s) === -amount &&
        moved(r.privateAsset, program.settlement, s) === amount,
      'Converted payment must settle exactly through the pool and program',
    )
    await zoneSettles(
      earn.earnShare,
      before - payment.used - s.fee - depositFee,
      'Converted payment returned share change',
    )
  }

  // Steps 25 to 27 refund from the program wallet, pause the pool and close the Zone, so they run
  // only where the run holds those keys and owns the pool and Zone.
  if (r.admin) {
    const { poolOwner, programWallet, zoneAdmin } = r.admin
    // Refund: the program wallet deposits back into the cardholder's Zone balance; no router involved.
    {
      const refund = 12_340_000n
      await l1Write(programWallet, {
        address: earn.funder,
        abi: funderAbi,
        functionName: 'fund',
        args: [r.privateAsset, programWallet.address, refund],
      })
      const before = await zoneBalance(r.privateAsset)
      await depositIntoZone(programWallet, r.privateAsset, refund)
      await zoneSettles(r.privateAsset, before + refund - depositFee, 'the refund in the Zone')
      step(
        25,
        `Refund: the program wallet deposited ${usd(refund)} back into the cardholder's Zone balance`,
      )
    }

    // A paused pool bounces Earn ops back into the Zone in full; a stablecoin spend needs no pool.
    {
      await l1Write(poolOwner, {
        address: r.pool,
        abi: poolAbi,
        functionName: 'setGuardian',
        args: [poolOwner.address],
      })
      await l1Write(poolOwner, { address: r.pool, abi: poolAbi, functionName: 'pause' })
      const amount = 10_000_000n
      const before = await zoneBalance(r.privateAsset)
      const bounced = await withdraw(
        r.privateAsset,
        amount,
        await earnData(OP_DEPOSIT, amount, amount, 0n, 'paused'),
        'Earn deposit, pool paused',
      )
      requireRefusal(bounced, 'Paused()', 'paused pool')
      await zoneSettles(
        r.privateAsset,
        // A failed callback bounces the whole amount back, so only the withdrawal fee is spent.
        before - bounced.fee,
        'paused pool: the deposit bounced back into the Zone',
      )
      const s = await withdraw(
        r.privateAsset,
        spend + change,
        await cardData(r.privateAsset, spend, zeroAddress, 0n, 'paused.card'),
        'Card spend, pool paused',
      )
      assert(s.ok, 'paused pool: a stablecoin card spend still settles')
      // The change must land before the closed-loop step reads its starting balance.
      await zoneSettles(
        r.privateAsset,
        before - bounced.fee - spend - depositFee - s.fee,
        'paused pool: the card spend change back in the Zone',
      )
      await l1Write(poolOwner, { address: r.pool, abi: poolAbi, functionName: 'unpause' })
      step(
        26,
        'Paused pool: an Earn deposit bounced back into the Zone in full, a stablecoin card spend still settled',
      )
    }

    // Closed loop, as a production Zone runs: only admitted accounts deposit, only the registered
    // router takes callbacks, and a callback that returns nothing to the Zone bounces.
    {
      const admin = (functionName: string, args: readonly unknown[]) =>
        l1Write(zoneAdmin, { address: t.zone.portal, abi: portalAdminAbi, functionName, args })
      for (const account of [cardholder.address, refundRecipient, programWallet.address])
        await admin('setAllowedAccount', [account, true])
      await admin('setGateway', [r.router, true])
      if (t.endpoints?.extra) {
        await admin('setGateway', [t.endpoints.extra.gateway, true])
        await admin('setGateway', [t.endpoints.card, true])
      }
      await admin('setGatewayMode', [true])
      await admin('setAccessMode', [true])

      const before = await zoneBalance(r.privateAsset)
      const exact = await withdraw(
        r.privateAsset,
        spend,
        await cardData(r.privateAsset, spend, zeroAddress, 0n, 'closed.no-change', true),
        'Card spend without change, closed loop',
      )
      // The endpoint refuses an instruction without change. The router pays, then the Portal refuses.
      requireRefusal(
        exact,
        t.endpoints ? 'InvalidInstruction()' : 'CallbackDidNotReturnToZone()',
        'closed loop',
      )
      await zoneSettles(
        r.privateAsset,
        before - exact.fee,
        'closed loop: the spend bounced back into the Zone',
      )

      const amount = 10_000_000n
      const sharesBefore = await zoneBalance(earn.earnShare)
      const s = await withdraw(
        r.privateAsset,
        amount,
        await earnData(OP_DEPOSIT, amount, amount, 0n, 'closed.deposit'),
        'Earn deposit, closed loop',
      )
      assert(s.ok, 'closed loop: an Earn deposit through the registered router settles')
      await waitFor(
        'closed loop: EarnShare back in the Zone',
        () => zoneBalance(earn.earnShare),
        (v) => v > sharesBefore,
        500,
      )

      const stranger = privateKeyToAccount(generatePrivateKey())
      await l1Public.faucet.fundSync({ account: stranger.address, timeout: 180_000 })
      await l1Write(stranger, {
        address: earn.funder,
        abi: funderAbi,
        functionName: 'fund',
        args: [r.privateAsset, stranger.address, amount],
      })
      await l1Write(stranger, {
        address: r.privateAsset,
        abi: erc20Abi,
        functionName: 'approve',
        args: [t.zone.portal, amount],
      })
      const keyIndex = (await zoneReturn()).keyIndex
      const refused = await l1Public
        .simulateContract({
          account: stranger,
          address: t.zone.portal,
          abi: portalAdminAbi,
          functionName: 'depositEncrypted',
          args: [
            r.privateAsset,
            amount,
            keyIndex,
            (await zoneReturn()).encrypted,
            stranger.address,
          ],
        })
        .then(
          () => undefined,
          (error: unknown) => error,
        )
      assert(
        revertData(refused)?.startsWith(toFunctionSelector('AccountNotAllowed(address)')),
        'closed loop: a deposit from an unadmitted wallet is refused',
      )
      step(
        27,
        `Closed loop: a spend returning nothing bounced back into the Zone, an Earn deposit through the registered router settled${gasNote(s)}, and an unadmitted wallet's deposit is refused`,
      )
    }
  } else
    console.log(
      '    router flow steps 25-27 skipped: the refund, paused pool and closed loop need a disposable pool and Zone',
    )

  const report = resolve(root, `reports/zone-e2e-router-flows-${t.name}.json`)
  writeFileSync(
    report,
    `${JSON.stringify(Object.fromEntries(Object.entries(gas).map(([k, v]) => [k, v === null ? null : Number(v)])), null, 2)}\n`,
  )
  step(28, `Router callback gas per flow written to ${report}`)
  for (const [flow, used] of Object.entries(gas))
    if (used !== null) console.log(`    ${flow}: ${used}`)
}
