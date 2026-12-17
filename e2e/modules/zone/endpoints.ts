import { zoneRouterAbi } from '@tempoxyz/contracts/abis'
import { zeroAddress, isAddressEqual, parseEventLogs, type Hex } from 'viem'
import { Abis, Addresses } from 'viem/tempo'
import { waitForWithdrawalProcessed } from '@tempoxyz/contracts/tempo/zone'
import { encodeInstruction, randomId, withdrawalCalls } from '../../endpoints/interface.js'
import { withSecondZone } from '../../endpoints/earn.js'
import { identity, identityAbi } from '../../endpoints/local.js'
import type { E2eCase } from '../../harness/case.js'
import { requireE2eZone, type E2eZoneContext } from '../../harness/context.js'
import { tokenBalance } from '../../harness/support/funding.js'
import { withdrawalLogs } from '../../harness/support/withdrawal.js'
import { write } from '../../harness/support/transactions.js'
import { redeem } from '../../harness/support/public.js'
import { assert, TIMEOUT_MS, ZONE_CASE_AMOUNT } from '../../harness/support/utils.js'
import {
  fundPrivateInput,
  fundPrivateFeeBuffer,
  zoneBalance,
  zoneDeposit,
  zoneDepositExpectRecipientBounce,
  zoneRedeem,
} from './actions.js'
import {
  sourceWithdrawal,
  receiptBalanceChange,
  assertRouterReceipt,
  callbackBounce,
  waitForCallbackBounce,
} from './delivery.js'

// Submit a well-formed, signed Earn deposit the endpoint must refuse for its org, then require the
// input to bounce privately. The checker's signature alone does not admit another org's route.
async function refused(context: E2eZoneContext, id: Hex, amount: bigint, reveal = true) {
  const { address: to } = context.deployment.endpoints!
  const { alternate: input } = context.assets
  const { earnShare } = context.contracts
  const { portal, id: zoneId } = context.deployment.network.zone
  const owner = context.user.address
  const zone = context.actors.user.zone.submission
  const client = context.l1Public
  const ref = randomId()
  const callbackGas = 3_000_000n
  await fundPrivateFeeBuffer(context)
  const [fromBlock, zoneFromBlock, fee, feeCap, recipient, before] = await Promise.all([
    client.getBlockNumber({ cacheTime: 0 }),
    context.zoneProofClient.getBlockNumber(),
    zone.readContract({
      address: Addresses.zoneOutbox,
      abi: Abis.zoneOutbox,
      functionName: 'calculateWithdrawalFee',
      args: [callbackGas],
    }),
    client.readContract({
      address: portal,
      abi: Abis.zonePortal,
      functionName: 'calculateDepositFee',
    }),
    client.zone.encryptedDeposit.prepareRecipient({
      recipient: owner,
      portalAddress: portal,
      zoneId,
      sender: to,
    }),
    zoneBalance(context, input),
  ])
  const data = await encodeInstruction(
    { route: id, ref, payment: 0n, feeCap, minNet: 1n },
    recipient,
    {
      checker: context.operator,
      chainId: context.deployment.network.chainId,
      endpoint: to,
      amount,
    },
  )
  assert((data.length - 2) / 2 === 704, 'Unexpected withdrawal payload size')
  const receipt = await zone.sendTransactionSync({
    calls: withdrawalCalls(
      { token: input, to, amount, callbackGas, fallbackRecipient: owner, data },
      fee,
      reveal,
    ),
    gas: 10_000_000n,
    throwOnReceiptRevert: true,
  })
  const request = sourceWithdrawal(receipt, {
    sender: owner,
    to,
    token: input,
    amount,
    data,
    gasLimit: callbackGas,
  })
  const processed = await waitForWithdrawalProcessed(client, {
    portal,
    to,
    senderTag: request.senderTag,
    fromBlock,
    pollingInterval: context.pollingInterval,
    timeout: TIMEOUT_MS,
  })
  const callback = await client.getTransactionReceipt({ hash: processed.transactionHash })
  const logs = withdrawalLogs(callback.logs, portal, request, processed.args.callbackSuccess)
  assertRouterReceipt(logs, [input, earnShare], to)
  const deposits = parseEventLogs({
    abi: zoneRouterAbi,
    logs: logs.filter((l) => isAddressEqual(l.address, to)),
    eventName: 'EarnDeposit',
    args: { actionId: ref },
  })
  assert(
    !processed.args.callbackSuccess && deposits.length === 0,
    'Refused instruction unexpectedly settled',
  )
  const hash = callbackBounce(logs, {
    portal,
    fallbackNonce: request.fallbackNonce,
    token: input,
    amount,
  })
  await waitForCallbackBounce(context, {
    hash,
    fallbackNonce: request.fallbackNonce,
    token: input,
    amount,
    recipient: owner,
    fromBlock: zoneFromBlock,
  })
  assert(
    (await zoneBalance(context, input)) ===
      before + receiptBalanceChange(receipt.logs, input, owner) + amount,
    'Wrong private bounce balance',
  )
}

// The second holder uses the same route, input amount and recovery as the first. Only its
// encrypted deposit fails. Require the specific pending outcome before claiming the shared balance.
async function checkRecovery(peer: E2eZoneContext, first: Hex) {
  const { wallet, account } = peer.actors.operator
  const token = peer.contracts.earnShare
  const portal = { address: peer.deployment.network.zone.portal, abi: Abis.zonePortal } as const
  const pending = () =>
    peer.l1Public.readContract({
      ...portal,
      functionName: 'refunds',
      args: [token, account.address],
    })
  const policy = { address: Addresses.tip403Registry, abi: Abis.tip403Registry } as const
  const [set, sender, , filter, , recovery] = await peer.l1Public.readContract({
    ...policy,
    functionName: 'receivePolicy',
    args: [account.address],
  })
  let restored = false
  const restore = async () => {
    await write(wallet, {
      ...policy,
      functionName: 'setReceivePolicy',
      args: set ? [sender, filter, recovery] : [1n, 1n, zeroAddress],
    })
    restored = true
  }
  assert((await pending()) === 0n, 'Unexpected opening refund balance')
  await write(wallet, { ...policy, functionName: 'setReceivePolicy', args: [0n, 1n, zeroAddress] })
  try {
    const refund = await zoneDepositExpectRecipientBounce(
      peer,
      { amount: ZONE_CASE_AMOUNT, recipient: 'operator' },
      async (amount) => {
        assert(amount > 0n && (await pending()) === amount, 'Wrong parked balance')
        await restore()
        const claim = await write(wallet, { ...portal, functionName: 'claimRefund', args: [token] })
        const logs = parseEventLogs({
          abi: portal.abi,
          logs: claim.logs.filter((l) => isAddressEqual(l.address, portal.address)),
          eventName: 'RefundClaimed',
          args: { recipient: account.address, token },
        })
        assert(
          logs.length === 1 && logs[0].args.amount === amount && (await pending()) === 0n,
          'Incomplete refund claim',
        )
      },
    )
    assert(refund.hash !== first, 'Credited and refunded the same deposit')
  } finally {
    if (!restored) await restore()
  }
}

export const endpointCases: readonly E2eCase[] = [
  {
    id: 'zone-endpoint-shared',
    description:
      'Reuse Earn with fees on a second Zone. Credit one holder and claim a parked refund for another.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 10,
    async run(context) {
      requireE2eZone(context)
      await withSecondZone(context, async (second, peer) => {
        const original = context.deployment.endpoints!
        const other = second.deployment.endpoints!
        assert(
          original.address === other.address && original.user.deposit !== other.user.deposit,
          'Expected one gateway and two routes',
        )
        const fee = await second.l1Public.readContract({
          abi: Abis.zonePortal,
          address: second.deployment.network.zone.portal,
          functionName: 'calculateDepositFee',
        })
        assert(
          fee > 0n && !isAddressEqual(second.user.address, peer.user.address),
          'Expected fees and two holders',
        )
        const { earnShares, hash } = await zoneDeposit(second, { amount: ZONE_CASE_AMOUNT })
        await checkRecovery(peer, hash)
        const { outputAmount } = await zoneRedeem(second, { earnShares })
        assert(outputAmount > 0n, 'Second Zone received no redemption')
      })
    },
  },
  {
    id: 'zone-endpoint-org',
    description: "The shared Earn endpoint refusing another org's route and an undisclosed org.",
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 10,
    async run(context) {
      requireE2eZone(context)
      const { operator, user } = context.deployment.endpoints!
      const amount = 10_000_000n
      await fundPrivateInput(context, amount)
      await refused(context, operator.deposit, amount)
      await refused(context, user.deposit, amount, false)
    },
  },
  {
    id: 'zone-endpoint-member-exit',
    description:
      'Remove a member, withdraw shares to their admitted L1 account, then redeem directly.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 6,
    async run(context) {
      requireE2eZone(context)
      const { earnShares: amount } = await zoneDeposit(context, { amount: ZONE_CASE_AMOUNT })
      const { earnShare: token } = context.contracts
      const owner = context.user.address
      const { portal } = context.deployment.network.zone
      const registrar = context.actors.operator.zone.submission
      await fundPrivateFeeBuffer(context)
      const before = await tokenBalance(context, token, owner)
      await registrar.writeContractSync({
        address: identity,
        abi: identityAbi,
        functionName: 'removeMember',
        args: [owner],
        throwOnReceiptRevert: true,
      })
      try {
        const fromBlock = await context.l1Public.getBlockNumber()
        const zone = context.actors.user.zone.submission
        const receipt = await zone.sendTransactionSync({
          calls: withdrawalCalls(
            { token, to: owner, amount, callbackGas: 0n, fallbackRecipient: owner, data: '0x' },
            await zone.readContract({
              address: Addresses.zoneOutbox,
              abi: Abis.zoneOutbox,
              functionName: 'calculateWithdrawalFee',
              args: [0n],
            }),
            false,
          ),
          throwOnReceiptRevert: true,
        })
        const request = sourceWithdrawal(receipt, {
          sender: owner,
          to: owner,
          amount,
          token,
          data: '0x',
          gasLimit: 0n,
        })
        const outcome = await waitForWithdrawalProcessed(context.l1Public, {
          portal,
          to: owner,
          senderTag: request.senderTag,
          fromBlock,
          pollingInterval: context.pollingInterval,
          timeout: TIMEOUT_MS,
        })
        assert(
          outcome.args.callbackSuccess &&
            (await tokenBalance(context, token, owner)) === before + amount,
          'Removed holder did not receive shares on L1',
        )
        const result = await redeem(context, { earnShares: amount, receiver: owner })
        assert(
          result.assets > 0n && (await tokenBalance(context, token, owner)) === before,
          'Removed holder could not redeem',
        )
      } finally {
        await registrar.writeContractSync({
          address: identity,
          abi: identityAbi,
          functionName: 'addMembers',
          args: [1n, [owner]],
          throwOnReceiptRevert: true,
        })
      }
    },
  },
]
