import { isAddressEqual, parseEventLogs, zeroAddress, zeroHash, type Address, type Hex } from 'viem'
import { zoneActionAbi } from '@tempoxyz/contracts/abis'
import { waitForWithdrawalProcessed, withdrawalDeliveryLogs } from '@tempoxyz/contracts/tempo/zone'
import type { E2eZoneContext } from '../../harness/context.js'
import { TIMEOUT_MS, assert } from '../../harness/support/utils.js'
import {
  fundPrivateFeeBuffer,
  waitForZoneCredit,
  withdrawalParameters,
  zoneBalance,
} from '../zone/actions.js'
import {
  assertRouterReceipt,
  callbackBounce,
  portalDeposit,
  receiptBalanceChange,
  sourceWithdrawal,
  waitForCallbackBounce,
  waitForDepositDelivery,
} from '../zone/delivery.js'
import { submitZoneWithdrawal } from '../zone/proof.js'

type Leg = {
  receiver: Address
  input: Address
  amount: bigint
  data: Hex
  gasLimit: bigint
}

/** A real signed withdrawal on the pinned runtime. Never submit proposed requestAction calldata as a withdrawal. */
export async function deliver(
  context: E2eZoneContext,
  leg: Leg,
  expectation:
    | { kind: 'bounce' | 'exact' }
    | { kind: 'paid'; ref: Hex }
    | { kind: 'return'; token: Address; ref: Hex },
) {
  const { receiver, input, amount, data, gasLimit } = leg
  const { portal } = context.deployment.network.zone
  const user = context.user.address
  await fundPrivateFeeBuffer(context)
  const output = expectation.kind === 'return' ? expectation.token : input
  const [fromBlock, zoneFromBlock, before, inputBefore] = await Promise.all([
    context.l1Public.getBlockNumber(),
    context.zoneProofClient.getBlockNumber(),
    zoneBalance(context, output),
    zoneBalance(context, input),
  ])
  const receipt = await submitZoneWithdrawal(context, 'user', {
    ...(await withdrawalParameters(context, 'user', true)),
    to: receiver,
    token: input,
    amount,
    data,
    callbackGas: gasLimit,
    fallbackRecipient: user,
  })
  const request = sourceWithdrawal(receipt, {
    sender: user,
    to: receiver,
    token: input,
    amount,
    data,
    gasLimit,
  })
  const processed = await waitForWithdrawalProcessed(context.l1Public, {
    portal,
    to: receiver,
    senderTag: request.senderTag,
    fromBlock,
    pollingInterval: context.pollingInterval,
    timeout: TIMEOUT_MS,
  })
  const delivery = await context.l1Public.getTransactionReceipt({ hash: processed.transactionHash })
  const logs = withdrawalDeliveryLogs(delivery.logs, processed)
  assert(
    processed.args.callbackSuccess === (expectation.kind !== 'bounce'),
    'Unexpected callback outcome in ' + processed.transactionHash,
  )
  assertRouterReceipt(logs, [input, output, context.assets.base], receiver)
  const events = parseEventLogs({
    abi: zoneActionAbi,
    logs,
    eventName: 'ActionSettled',
    strict: true,
  }).filter((log) => isAddressEqual(log.address, receiver))
  let credit = 0n
  if (expectation.kind === 'return' || expectation.kind === 'paid') {
    assert(events.length === 1, 'Missing or ambiguous L1 action event')
    const result = events[0].args
    assert(
      result.ref === expectation.ref &&
        isAddressEqual(result.portal, portal) &&
        isAddressEqual(result.input, input) &&
        result.amount === amount &&
        isAddressEqual(result.output, expectation.kind === 'paid' ? zeroAddress : output),
      'Action does not match signed input',
    )
    if (expectation.kind === 'paid') {
      assert(
        result.spent === amount &&
          result.gross === 0n &&
          result.fee === 0n &&
          result.queueHash === zeroHash,
        'Exact payment reported a return or retained funds',
      )
    } else {
      const deposit = portalDeposit(logs, {
        portal,
        sender: receiver,
        token: output,
        gross: result.gross,
        hash: result.queueHash,
      })
      assert(result.fee === deposit.fee, 'Incorrect return fee')
      assert(
        isAddressEqual(input, output)
          ? amount === result.spent + result.gross
          : result.spent === amount,
        'Action did not account for its entire input',
      )
      credit = deposit.netAmount
      await waitForDepositDelivery(context, {
        hash: deposit.hash,
        token: output,
        sender: receiver,
        recipient: user,
        amount: credit,
        fromBlock: zoneFromBlock,
      })
    }
  } else {
    assert(events.length === 0, 'Unexpected L1 settlement')
    if (expectation.kind === 'bounce') {
      const bounce = { portal, fallbackNonce: request.fallbackNonce, token: input, amount }
      const hash = callbackBounce(logs, bounce)
      await waitForCallbackBounce(context, {
        ...bounce,
        hash,
        recipient: user,
        fromBlock: zoneFromBlock,
      })
      credit = amount
    }
  }
  await waitForZoneCredit(context, {
    token: output,
    before,
    expected: credit + receiptBalanceChange(receipt.logs, output, user),
    exact: true,
    message: 'Private result does not match the authenticated delivery',
  })
  const debited = receiptBalanceChange(receipt.logs, input, user)
  assert(debited <= -amount, 'Source did not debit the signed input')
  assert(
    (await zoneBalance(context, input)) ===
      inputBefore + debited + (isAddressEqual(input, output) ? credit : 0n),
    'Incorrect final private input balance',
  )
  context.progress.step(
    'CHECK',
    expectation.kind + ' verified against both receipts and private balances',
    processed.transactionHash,
  )
  return { credit, spent: events[0]?.args.spent, logs }
}
