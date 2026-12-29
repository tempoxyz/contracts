import { earnEndpointAbi } from '@tempoxyz/contracts/abis'
import { Network } from 'localnet'
import { isAddressEqual, parseAbi, parseEventLogs, zeroAddress, type Address, type Hex } from 'viem'
import { Abis, Addresses } from 'viem/tempo'
import { waitForWithdrawalProcessed } from '@tempoxyz/contracts/tempo/zone'
import {
  bounceReserve,
  earnTerms,
  encodeInstruction,
  randomId,
  withdrawalCalls,
} from '../../endpoints/interface.js'
import { localFixture, withSecondZone } from '../../endpoints/earn.js'
import { identity, identityAbi } from '../../endpoints/local.js'
import type { E2eCase } from '../../harness/case.js'
import { requireE2eZone, type E2eZoneContext } from '../../harness/context.js'
import { tokenBalance } from '../../harness/support/funding.js'
import { withdrawalLogs } from '../../harness/support/withdrawal.js'
import { redeem } from '../../harness/support/public.js'
import {
  minimumPrivateOutput,
  previewEarnDeposit,
  previewEarnRedeem,
} from '../../harness/support/slippage.js'
import { expectContractRevert, write } from '../../harness/support/transactions.js'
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
  portalDeposit,
  requireEndpointRefusal,
  waitForCallbackBounce,
  waitForDepositDelivery,
  type EndpointRefusal,
} from './delivery.js'
import { waitForRecipientRefund } from './refund-settlement.js'

const portalAdminAbi = parseAbi([
  'function setGateway(address gateway, bool on)',
  'function setZoneGasRate(uint128 rate)',
])
const AMOUNT = 10_000_000n

/** One instruction for the shared Earn endpoint. feeCap defaults to the Portal's current fee. */
type Terms = {
  route: Hex
  token: Address
  amount: bigint
  minNet?: bigint
  feeCap?: bigint
  expiry?: bigint
  /** Whether the withdrawal discloses the holder's org, which the endpoint requires. */
  reveal?: boolean
}

function conversionPool(context: E2eZoneContext) {
  const pool = context.funding?.conversionPool
  assert(!!pool, 'Expected a local conversion pool')
  return pool
}

/** The current deposit fee and the bounce-back reserve a private return must also cover. */
async function returnFees(context: E2eZoneContext) {
  const address = context.deployment.network.zone.portal
  const [fee, reserve] = await Promise.all([
    context.l1Public.readContract({
      address,
      abi: Abis.zonePortal,
      functionName: 'calculateDepositFee',
    }),
    bounceReserve(context.l1Public, address),
  ])
  return { fee, reserve }
}

/** Withdraws the holder's private input to the endpoint. The L1 callback is a later outcome. */
async function request(context: E2eZoneContext, terms: Terms) {
  const { address: to } = context.deployment.endpoints!
  const { portal, id: zoneId } = context.deployment.network.zone
  const { token, amount } = terms
  const owner = context.user.address
  const zone = context.actors.user.zone.submission
  const client = context.l1Public
  const ref = randomId()
  const callbackGas = 3_000_000n
  await fundPrivateFeeBuffer(context)
  const [fromBlock, zoneFromBlock, fee, fees, recipient, before] = await Promise.all([
    client.getBlockNumber({ cacheTime: 0 }),
    context.zoneProofClient.getBlockNumber(),
    zone.readContract({
      address: Addresses.zoneOutbox,
      abi: Abis.zoneOutbox,
      functionName: 'calculateWithdrawalFee',
      args: [callbackGas],
    }),
    returnFees(context),
    client.zone.encryptedDeposit.prepareRecipient({
      recipient: owner,
      portalAddress: portal,
      zoneId,
      sender: to,
    }),
    zoneBalance(context, token),
  ])
  const data = encodeInstruction(
    {
      route: terms.route,
      ref,
      payment: 0n,
      feeCap: terms.feeCap ?? fees.fee,
      minNet: terms.minNet ?? 1n,
      expiry: terms.expiry,
    },
    recipient,
  )
  assert((data.length - 2) / 2 === 544, 'Unexpected withdrawal payload size')
  const receipt = await zone.sendTransactionSync({
    calls: withdrawalCalls(
      { token, to, amount, callbackGas, fallbackRecipient: owner, data },
      fee,
      terms.reveal,
    ),
    gas: 10_000_000n,
    throwOnReceiptRevert: true,
  })
  const withdrawal = sourceWithdrawal(receipt, {
    sender: owner,
    to,
    token,
    amount,
    data,
    gasLimit: callbackGas,
  })
  return {
    ...terms,
    ref,
    withdrawal,
    fromBlock,
    zoneFromBlock,
    /** The holder's balance once this request has left, before any return. */
    balance: before + receiptBalanceChange(receipt.logs, token, owner),
  }
}

type Sent = Awaited<ReturnType<typeof request>>

function processedWithdrawal(context: E2eZoneContext, sent: Sent) {
  return waitForWithdrawalProcessed(context.l1Public, {
    portal: context.deployment.network.zone.portal,
    to: context.deployment.endpoints!.address,
    senderTag: sent.withdrawal.senderTag,
    fromBlock: sent.fromBlock,
    pollingInterval: context.pollingInterval,
    timeout: TIMEOUT_MS,
  })
}

/** Waits for this request's callback, whose outcome must be as expected and leave nothing behind. */
async function delivered(context: E2eZoneContext, sent: Sent, success: boolean) {
  const { address: to } = context.deployment.endpoints!
  const { portal } = context.deployment.network.zone
  const client = context.l1Public
  const processed = await processedWithdrawal(context, sent)
  assert(
    processed.args.callbackSuccess === success,
    `Expected the endpoint to ${success ? 'settle' : 'refuse'} this instruction`,
  )
  const receipt = await client.getTransactionReceipt({ hash: processed.transactionHash })
  const logs = withdrawalLogs(receipt.logs, portal, sent.withdrawal, success)
  const { alternate, base } = context.assets
  assertRouterReceipt(logs, [alternate, base, context.contracts.earnShare], to)
  const [settlements, used] = await Promise.all([
    client.getContractEvents({
      address: to,
      abi: earnEndpointAbi,
      eventName: 'Settled',
      args: { id: sent.route, ref: sent.ref },
      fromBlock: sent.fromBlock,
      strict: true,
    }),
    client.readContract({
      address: to,
      abi: earnEndpointAbi,
      functionName: 'isSettled',
      args: [sent.route, sent.ref],
    }),
  ])
  assert(
    settlements.length === (success ? 1 : 0) && used === success,
    'Expected one settlement per delivered instruction and none per refusal',
  )
  return { hash: processed.transactionHash, logs, settlement: settlements[0] }
}

/** The endpoint refuses for exactly this reason and the whole input returns privately. */
async function requireRefusal(context: E2eZoneContext, sent: Sent, error: EndpointRefusal) {
  const { portal } = context.deployment.network.zone
  const { token, amount } = sent
  const { fallbackNonce, senderTag } = sent.withdrawal
  const { hash, logs } = await delivered(context, sent, false)
  await requireEndpointRefusal(context.l1Public, {
    hash,
    endpoint: context.deployment.endpoints!.address,
    senderTag,
    error,
  })
  await waitForCallbackBounce(context, {
    hash: callbackBounce(logs, { portal, fallbackNonce, token, amount }),
    fallbackNonce,
    token,
    amount,
    recipient: context.user.address,
    fromBlock: sent.zoneFromBlock,
  })
  assert(
    (await zoneBalance(context, token)) === sent.balance + amount,
    'Wrong private bounce balance',
  )
  context.progress.step('RETURN', `input bounced after ${error}`, hash)
}

/** The Portal deposit one successful callback queued for `output`. */
async function requireReturn(context: E2eZoneContext, sent: Sent, output: Address) {
  const { logs, settlement } = await delivered(context, sent, true)
  const { input, output: gross, zoneDepositHash } = settlement!.args
  assert(input === sent.amount, 'Settlement does not consume the withdrawn input')
  const deposit = portalDeposit(logs, {
    portal: context.deployment.network.zone.portal,
    sender: context.deployment.endpoints!.address,
    token: output,
    gross,
    hash: zoneDepositHash,
  })
  return { ...deposit, gross, logs }
}

/** Runs `action` with a changed Portal setting, then restores it. */
async function withPortal(
  context: E2eZoneContext,
  change: PortalCall,
  restore: PortalCall,
  action: () => Promise<void>,
) {
  await portalCall(context, change)
  try {
    await action()
  } finally {
    await portalCall(context, restore)
  }
}
type PortalCall =
  | { functionName: 'setZoneGasRate'; args: readonly [bigint] }
  | { functionName: 'setGateway'; args: readonly [Address, boolean] }

/** One Portal administrator call, imported by the Zone before it returns. */
async function portalCall(context: E2eZoneContext, call: PortalCall) {
  const { portalAdmin, registrar } = localFixture(context).local
  const receipt = await portalAdmin.writeContractSync({
    address: context.deployment.network.zone.portal,
    abi: portalAdminAbi,
    ...call,
    throwOnReceiptRevert: true,
  } as never)
  await registrar.zone.waitForTempoBlock({
    tempoBlockNumber: receipt.blockNumber,
    timeout: TIMEOUT_MS,
    pollingInterval: context.pollingInterval,
  })
}

/** The endpoint's current operator, which alone registers, retires and activates. */
async function endpointOperator(context: E2eZoneContext) {
  const { wallet } = localFixture(context).local
  const operator = await context.l1Public.readContract({
    address: context.deployment.endpoints!.address,
    abi: earnEndpointAbi,
    functionName: 'operator',
  })
  assert(isAddressEqual(operator, wallet.account.address), 'Fixture is not the endpoint operator')
  return wallet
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
      const deposit = { token: context.assets.alternate, amount: AMOUNT }
      await fundPrivateInput(context, AMOUNT)
      for (const terms of [
        { ...deposit, route: operator.deposit },
        { ...deposit, route: user.deposit, reveal: false },
      ])
        await requireRefusal(context, await request(context, terms), 'InvalidSource')
    },
  },
  {
    id: 'zone-endpoint-retired',
    description: 'Unregister a route after its request leaves the Zone and before L1 delivers it.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 6,
    async run(context) {
      requireE2eZone(context)
      const { address } = context.deployment.endpoints!
      const { local } = localFixture(context)
      const { pool } = conversionPool(context)
      const { alternate: token } = context.assets
      const { earnShare, earnVault } = context.contracts
      const operator = await endpointOperator(context)
      const amount = AMOUNT
      // The holder's deposit terms with a recovery account of its own, so no other route shares the ID.
      // Unregister deletes the route, and registering the same terms again restores the same ID. The
      // Zone stops while its Portal is paused, so nothing holds the callback back: the operator's
      // transaction normally lands one L1 block ahead of it. Try again if the callback was first.
      const terms = local.route(1n, token, earnShare, `0x${randomId().slice(26)}`)
      let route: Hex | undefined
      let sent: Sent
      for (let attempt = 1; ; attempt += 1) {
        const id = await local.configure(
          'EarnEndpoint',
          address,
          terms,
          earnTerms({ vault: earnVault, pool }),
        )
        assert(route === undefined || id === route, 'The same terms registered under another ID')
        route = id
        await fundPrivateInput(context, amount)
        sent = await request(context, { route, token, amount })
        await operator.writeContractSync({
          address,
          abi: earnEndpointAbi,
          functionName: 'unregister',
          args: [route],
          gas: 1_000_000n,
          throwOnReceiptRevert: true,
        })
        if (!(await processedWithdrawal(context, sent)).args.callbackSuccess) break
        assert(attempt < 3, 'The callback always ran before the route was retired')
      }
      await requireRefusal(context, sent, 'InvalidRoute')
      const deleted = await context.l1Public.readContract({
        address,
        abi: earnEndpointAbi,
        functionName: 'route',
        args: [route],
      })
      assert(deleted.portal === zeroAddress, 'Route is still registered')
    },
  },
  {
    id: 'zone-endpoint-expired',
    description: 'An instruction that expires between its signature and the L1 callback.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 5,
    async run(context) {
      requireE2eZone(context)
      await fundPrivateInput(context, AMOUNT)
      const { timestamp: expiry } = await context.l1Public.getBlock()
      const sent = await request(context, {
        route: context.deployment.endpoints!.user.deposit,
        token: context.assets.alternate,
        amount: AMOUNT,
        expiry,
      })
      await requireRefusal(context, sent, 'InvalidInstruction')
    },
  },
  {
    id: 'zone-endpoint-fee-cap',
    description: 'A deposit fee that rises above the signed cap before the L1 callback.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 5,
    async run(context) {
      requireE2eZone(context)
      await fundPrivateInput(context, AMOUNT)
      const { fee: feeCap } = await returnFees(context)
      assert(feeCap === 0n, 'Expected an unpriced Portal')
      await withPortal(
        context,
        { functionName: 'setZoneGasRate', args: [1n] },
        { functionName: 'setZoneGasRate', args: [0n] },
        async () => {
          assert((await returnFees(context)).fee > feeCap, 'Expected a higher deposit fee')
          const sent = await request(context, {
            route: context.deployment.endpoints!.user.deposit,
            token: context.assets.alternate,
            amount: AMOUNT,
            feeCap,
          })
          await requireRefusal(context, sent, 'IncorrectAmount')
        },
      )
    },
  },
  {
    id: 'zone-endpoint-unconverted',
    description:
      'Deposit the vault asset itself through an Earn route without a pool, then redeem.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 8,
    async run(context) {
      requireE2eZone(context)
      const { address } = context.deployment.endpoints!
      const { environment, local } = localFixture(context)
      const { base: asset } = context.assets
      const { earnShare, earnVault } = context.contracts
      const { portal } = context.deployment.network.zone
      const owner = context.user.address
      const { pool } = conversionPool(context)
      const enabled = await context.l1Public.readContract({
        address: portal,
        abi: Abis.zonePortal,
        functionName: 'isTokenEnabled',
        args: [asset],
      })
      if (!enabled) await local.enable(asset)
      await Network.waitForToken(environment.zone.publicRpcUrl, asset)
      const route = await local.earn(address, earnVault, zeroAddress, asset, earnShare, 1n, owner)
      await local.apply([
        local.policy(1n, owner, [asset], true, false),
        local.policy(1n, address, [asset]),
      ])
      await fundPrivateInput(context, AMOUNT, asset)

      const leg = async (terms: Terms, preview: bigint, output: Address) => {
        const { fee, reserve } = await returnFees(context)
        const minNet = minimumPrivateOutput(preview, fee, reserve)
        const before = await zoneBalance(context, output)
        const sent = await request(context, { ...terms, minNet })
        const { hash, netAmount, logs } = await requireReturn(context, sent, output)
        assert(
          !logs.some((log) => isAddressEqual(log.address, pool)) &&
            [asset, context.assets.alternate].every(
              (token) => receiptBalanceChange(logs, token, pool) === 0n,
            ),
          'An unconverted route used the conversion pool',
        )
        await waitForDepositDelivery(context, {
          hash,
          token: output,
          sender: address,
          recipient: owner,
          amount: netAmount,
          fromBlock: sent.zoneFromBlock,
        })
        assert(
          netAmount >= minNet && (await zoneBalance(context, output)) === before + netAmount,
          'Wrong private return',
        )
        return netAmount
      }
      const shares = await leg(
        { route: route.deposit, token: asset, amount: AMOUNT },
        await previewEarnDeposit(context, AMOUNT),
        earnShare,
      )
      await leg(
        { route: route.redeem, token: earnShare, amount: shares },
        await previewEarnRedeem(context, shares),
        asset,
      )
    },
  },
  {
    id: 'zone-endpoint-removed-in-flight',
    description:
      'Remove the member between request and return. The deposit settles once and goes to recovery.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 8,
    async run(context) {
      requireE2eZone(context)
      const { address, user, userRecovery: recovery } = context.deployment.endpoints!
      const { earnShare: token } = context.contracts
      const owner = context.user.address
      const registrar = context.actors.operator.zone.submission
      await fundPrivateInput(context, AMOUNT)
      const [sharesBefore, recoveredBefore] = await Promise.all([
        zoneBalance(context, token),
        tokenBalance(context, token, recovery),
      ])
      const sent = await request(context, {
        route: user.deposit,
        token: context.assets.alternate,
        amount: AMOUNT,
      })
      await registrar.writeContractSync({
        address: identity,
        abi: identityAbi,
        functionName: 'removeMember',
        args: [owner],
        throwOnReceiptRevert: true,
      })
      let refunded: bigint
      try {
        // The request carries the org it disclosed, so the callback still settles.
        const { hash, netAmount } = await requireReturn(context, sent, token)
        refunded = await waitForRecipientRefund(context, {
          depositHash: hash,
          token,
          sender: address,
          recipient: recovery,
          netAmount,
          zoneFromBlock: sent.zoneFromBlock,
          l1FromBlock: sent.fromBlock,
        })
      } finally {
        await registrar.writeContractSync({
          address: identity,
          abi: identityAbi,
          functionName: 'addMembers',
          args: [1n, [owner]],
          throwOnReceiptRevert: true,
        })
      }
      const [shares, recovered] = await Promise.all([
        zoneBalance(context, token),
        tokenBalance(context, token, recovery),
      ])
      assert(
        refunded > 0n && recovered === recoveredBefore + refunded && shares === sharesBefore,
        'Return did not go to the route recovery account alone',
      )
      await delivered(context, sent, true)
      await redeem(context, { earnShares: refunded, receiver: owner })
    },
  },
  {
    id: 'zone-endpoint-returns-inactive',
    description: 'The operator cannot activate direct returns on a Portal without them.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    async run(context) {
      requireE2eZone(context)
      const operator = await endpointOperator(context)
      const { portal } = context.deployment.network.zone
      const endpoint = {
        address: context.deployment.endpoints!.address,
        abi: earnEndpointAbi,
        args: [portal],
      } as const
      const activate = { ...endpoint, functionName: 'activateReturns' } as const
      await expectContractRevert(
        () => operator.simulateContract(activate),
        'Activated returns this Portal does not have',
        { abi: earnEndpointAbi, errorName: 'ReturnsUnavailable' },
      )
      const receipt = await operator.writeContractSync({ ...activate, gas: 1_000_000n })
      assert(
        receipt.status === 'reverted' &&
          !(await context.l1Public.readContract({ ...endpoint, functionName: 'returnsActive' })),
        'Returns are active on a Portal without them',
      )
    },
  },
  {
    id: 'zone-endpoint-rollback',
    description: 'Deposit and redeem through the single-Zone router beside the shared endpoint.',
    environments: ['local'],
    requiredCapabilities: ['privateRouting'],
    default: false,
    launch: false,
    weight: 8,
    async run(context) {
      requireE2eZone(context)
      const { local } = localFixture(context)
      const { earnRouter, earnShare } = context.contracts
      const tokens = [context.assets.alternate, earnShare]
      const allow = (on: boolean) => local.apply([local.policy(1n, earnRouter, tokens, on, on)])
      const { endpoints: _, ...deployment } = context.deployment
      const previous: E2eZoneContext = { ...context, deployment }
      await withPortal(
        context,
        { functionName: 'setGateway', args: [earnRouter, true] },
        { functionName: 'setGateway', args: [earnRouter, false] },
        async () => {
          await allow(true)
          try {
            const { earnShares } = await zoneDeposit(previous, { amount: ZONE_CASE_AMOUNT })
            const { outputAmount } = await zoneRedeem(previous, { earnShares })
            assert(outputAmount > 0n, 'Router redemption returned no assets')
          } finally {
            await allow(false)
          }
        },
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
