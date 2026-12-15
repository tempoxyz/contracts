import {
  erc20Abi,
  zeroAddress,
  isAddressEqual,
  parseAbi,
  parseEventLogs,
  type Address,
  type Hex,
} from 'viem'
import { Abis, Addresses } from 'viem/tempo'
import { waitForWithdrawalProcessed } from '@tempoxyz/contracts/tempo/zone'
import { encodeOrder, randomId, withdrawalCalls } from '../../endpoints/interface.js'
import { withSecondZone } from '../../endpoints/earn.js'
import { identity, identityAbi } from '../../endpoints/local.js'
import type { E2eCase } from '../../harness/case.js'
import { requireE2eZone, type E2eZoneContext } from '../../harness/context.js'
import { fundAsset, tokenBalance } from '../../harness/support/funding.js'
import { withdrawalLogs } from '../../harness/support/withdrawal.js'
import { write } from '../../harness/support/transactions.js'
import { redeem } from '../../harness/support/public.js'
import { assert, TIMEOUT_MS, ZONE_CASE_AMOUNT } from '../../harness/support/utils.js'
import {
  fundPrivateInput,
  fundPrivateFeeBuffer,
  waitForZoneCredit,
  zoneBalance,
  zoneDeposit,
  zoneDepositExpectRecipientBounce,
  zoneRedeem,
} from './actions.js'
import {
  sourceWithdrawal,
  portalDeposit,
  waitForDepositDelivery,
  receiptBalanceChange,
  assertRouterReceipt,
  callbackBounce,
  waitForCallbackBounce,
} from './delivery.js'

const marketAbi = parseAbi([
  'event Swapped(bytes32 indexed id,bytes32 indexed ref,uint128 amount,uint256 output,bytes32 zoneDepositHash)',
])

async function swap(
  context: E2eZoneContext,
  id: Hex,
  input: Address,
  amount: bigint,
  output: Address,
  expected: bigint,
  reveal = true,
) {
  const { address: to } = context.deployment.endpoints!.swap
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
    zoneBalance(context, expected === 0n ? input : output),
  ])
  const data = encodeOrder(
    { id, ref, quote: 0n, feeCap, minNet: expected ? expected - feeCap : 1n },
    recipient,
  )
  assert((data.length - 2) / 2 === 544, 'Unexpected withdrawal payload size')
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
  assertRouterReceipt(logs, [input, output], to)
  const fills = parseEventLogs({
    abi: marketAbi,
    logs: logs.filter((l) => isAddressEqual(l.address, to)),
    eventName: 'Swapped',
    args: { ref, id },
  })
  if (expected === 0n) {
    assert(
      !processed.args.callbackSuccess && fills.length === 0,
      'Org mismatch unexpectedly filled',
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
    return 0n
  }
  assert(
    processed.args.callbackSuccess &&
      fills.length === 1 &&
      fills[0].args.output === expected &&
      fills[0].args.amount === amount,
    'Wrong swap fill',
  )
  const deposit = portalDeposit(logs, {
    portal,
    sender: to,
    token: output,
    gross: expected,
    hash: fills[0].args.zoneDepositHash,
  })
  await waitForDepositDelivery(context, {
    hash: deposit.hash,
    token: output,
    sender: to,
    recipient: owner,
    amount: deposit.netAmount,
    fromBlock: zoneFromBlock,
  })
  await waitForZoneCredit(context, {
    token: output,
    before,
    expected: deposit.netAmount,
    exact: true,
    message: 'Missing swap output',
  })
  return deposit.netAmount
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
    id: 'zone-endpoint-market',
    description:
      'A synchronous inventory buy and sale, and the same endpoint refusing hidden and mismatched orgs.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 10,
    async run(context) {
      requireE2eZone(context)
      const { market, buy, sell, other } = context.deployment.endpoints!.swap
      const { alternate: cash, base: unit } = context.assets
      const amount = 10_000_000n
      await fundAsset(context, unit, amount)
      await write(context.actors.user.wallet, {
        address: unit,
        abi: erc20Abi,
        functionName: 'transfer',
        args: [market, amount],
      })
      await fundPrivateInput(context, amount)
      const inventory = await tokenBalance(context, unit, market)
      await swap(context, other, cash, amount, unit, 0n)
      await swap(context, buy, cash, amount, unit, 0n, false)
      assert(
        (await tokenBalance(context, unit, market)) === inventory,
        'Bounced trade moved inventory',
      )
      const units = await swap(context, buy, cash, amount, unit, amount / 10n)
      await swap(context, sell, unit, units, cash, units * 10n)
      assert(
        (await tokenBalance(context, unit, market)) === inventory - amount / 10n + units,
        'Wrong closing inventory',
      )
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
