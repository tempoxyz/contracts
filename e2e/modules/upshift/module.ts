import {
  BaseError,
  ContractFunctionRevertedError,
  encodeFunctionData,
  parseAbi,
  parseEventLogs,
  type Address,
  type Hex,
} from 'viem'

import { earnVaultAbi, upshiftEngineAbi, upshiftVaultAbi } from '@tempoxyz/contracts/abis'
import { e2eEngines } from '../../engines/index.js'
import type { E2eCase } from '../../harness/case.js'
import type { E2eContext } from '../../harness/context.js'
import { approve, mintVaultAsset, tokenBalance } from '../../harness/support/funding.js'
import { deposit } from '../../harness/support/public.js'
import { expectRevertedWrite, write } from '../../harness/support/transactions.js'
import { assert } from '../../harness/support/utils.js'

const AMOUNT = 1_000_000n
const SETTLE_GAS_LIMIT = 3_000_000n
/** The vault's refusal of a claim before its claim date. */
const tooEarlyAbi = parseAbi(['error TooEarly()'])
const CLAIM_OPEN = 1
const CLAIM_SETTLED = 2

/**
 * Queued redemption through a venue whose operator pays queued exits and that cannot cancel them.
 * Engine edge cases are covered by the Upshift Solidity tests; this case proves the deployed request
 * lifecycle end to end. The launch feature it covers is owned by the Veda module.
 */
export const cases: readonly E2eCase[] = [
  {
    id: 'upshift-queued-redeem',
    description:
      'A queued Upshift redemption cannot settle before the vault pays it and stays open, then settles permissionlessly to its stored receiver for exactly what the vault paid.',
    default: false,
    launch: true,
    requiredCapabilities: ['asyncRedeem'],
    requiredEngineHooks: ['queueOperator'],
    coverage: { 'queued-redeem': ['positive', 'recovery'] },
    async run(context) {
      const { vault } = requireOperatedVault(context)
      const { requestId, engineShares } = await request(context)
      const claim = await readClaim(context, requestId)
      assert(claim.status === CLAIM_OPEN, 'queued request is not open')
      assert(claim.engineShares === engineShares, 'claim holds the wrong engine-share amount')
      const queued = await queuedShares(context, vault, claim)
      assert(queued >= engineShares, 'vault queued fewer shares than the request')

      // Before its claim date the vault refuses the claim, and the request stays open: the preflight
      // decodes the vault's reason, and the mined attempt proves nothing changes.
      await expectSettleRefused(context, requestId)
      await expectRevertedWrite(
        context,
        () =>
          context.actors.outsider.wallet.sendTransaction({
            to: context.contracts.engine,
            data: encodeFunctionData({
              abi: upshiftEngineAbi,
              functionName: 'settleRedeem',
              args: [requestId],
            }),
            gas: SETTLE_GAS_LIMIT,
          }),
        'Upshift settled a request the vault had not paid',
      )
      assert((await pendingCount(context)) === 1n, 'refused settlement closed the request')
      assert(
        (await readClaim(context, requestId)).status === CLAIM_OPEN,
        'refused settlement changed the claim',
      )

      // The vault's operator pays the date's queue to each receiver, as it does in production.
      const receiverBefore = await tokenBalance(context, context.assets.base, claim.receiver)
      await write(context.actors.operator.wallet, {
        address: vault,
        abi: upshiftVaultAbi,
        functionName: 'processAllClaimsByDate',
        args: [claim.year, claim.month, claim.day, 10n],
      })
      const paid =
        (await tokenBalance(context, context.assets.base, claim.receiver)) - receiverBefore
      assert(paid > 0n, 'vault operator paid the request nothing')
      assert((await queuedShares(context, vault, claim)) === 0n, 'vault left the request queued')

      // Anyone settles; the payout reaches only the stored receiver.
      const userBefore = await tokenBalance(context, context.assets.base, context.user.address)
      const receipt = await write(context.actors.outsider.wallet, {
        address: context.contracts.engine,
        abi: upshiftEngineAbi,
        functionName: 'settleRedeem',
        args: [requestId],
      })
      const userAfter = await tokenBalance(context, context.assets.base, context.user.address)
      const settled = parseEventLogs({
        abi: upshiftEngineAbi,
        eventName: 'RedeemSettled',
        logs: receipt.logs,
      }).find((event) => event.args.requestId === requestId)
      const finalized = parseEventLogs({
        abi: earnVaultAbi,
        eventName: 'RedeemFinalized',
        logs: receipt.logs,
      }).find((event) => event.args.requestId === requestId)
      assert(settled?.args.assets === paid, 'settlement reported the wrong amount')
      assert(
        finalized?.args.receiver === context.user.address,
        'settlement paid the wrong receiver',
      )
      assert(userAfter - userBefore === paid, 'stored receiver did not receive what the vault paid')
      assert(
        (await tokenBalance(context, context.assets.base, claim.receiver)) === 0n,
        'request receiver kept part of the payout',
      )
      assert(
        (await tokenBalance(context, context.assets.base, context.contracts.engine)) <= 1n,
        'engine holds base asset beyond its residue',
      )
      assert((await pendingCount(context)) === 0n, 'settled request remained pending')
      assert(
        (await readClaim(context, requestId)).status === CLAIM_SETTLED,
        'settled claim is not marked settled',
      )
    },
  },
]

/** Requires the settlement preflight to revert with the vault's own refusal of an early claim. */
async function expectSettleRefused(context: E2eContext, requestId: Hex) {
  try {
    await context.l1Public.simulateContract({
      account: context.outsider,
      address: context.contracts.engine,
      abi: [...upshiftEngineAbi, ...tooEarlyAbi],
      functionName: 'settleRedeem',
      args: [requestId],
    })
  } catch (error) {
    const reverted =
      error instanceof BaseError
        ? error.walk((cause) => cause instanceof ContractFunctionRevertedError)
        : undefined
    if (
      reverted instanceof ContractFunctionRevertedError &&
      reverted.data?.errorName === 'TooEarly'
    )
      return
    throw error
  }
  throw new Error('Upshift settlement preflight succeeded before the vault paid the request')
}

/** Requests a queued redemption of a fresh deposit to the user. */
async function request(context: E2eContext) {
  const wallet = context.actors.user.wallet
  await mintVaultAsset(context, AMOUNT)
  const { earnShares } = await deposit(context, {
    assets: AMOUNT,
    minimumEarnShares: 1n,
    receiver: context.user.address,
  })
  await approve(
    context,
    wallet,
    context.contracts.earnShare,
    context.contracts.earnVault,
    earnShares,
  )
  const engineShares = await context.l1Public.readContract({
    address: context.contracts.earnVault,
    abi: earnVaultAbi,
    functionName: 'convertToEngineShares',
    args: [earnShares],
  })
  assert(engineShares > 0n, 'queued redemption converted to zero engine shares')
  const receipt = await write(wallet, {
    address: context.contracts.earnVault,
    abi: earnVaultAbi,
    functionName: 'requestRedeem',
    args: [earnShares, '0x' as Hex, context.user.address],
  })
  const event = parseEventLogs({
    abi: earnVaultAbi,
    eventName: 'RedeemRequested',
    logs: receipt.logs,
  })[0]
  if (!event) throw new Error('EarnVault did not emit RedeemRequested')
  return { requestId: event.args.requestId, engineShares }
}

async function readClaim(context: E2eContext, requestId: Hex) {
  const [status, receiver, engineShares, year, month, day] = await context.l1Public.readContract({
    address: context.contracts.engine,
    abi: upshiftEngineAbi,
    functionName: 'getClaim',
    args: [requestId],
  })
  return { status, receiver, engineShares, year, month, day }
}

function queuedShares(
  context: E2eContext,
  vault: Address,
  claim: { receiver: Address; year: bigint; month: bigint; day: bigint },
) {
  return context.l1Public.readContract({
    address: vault,
    abi: upshiftVaultAbi,
    functionName: 'getBurnableAmountByReceiver',
    args: [claim.year, claim.month, claim.day, claim.receiver],
  })
}

function pendingCount(context: E2eContext) {
  return context.l1Public.readContract({
    address: context.contracts.earnVault,
    abi: earnVaultAbi,
    functionName: 'openRedeemRequestCount',
  })
}

function requireOperatedVault(context: E2eContext) {
  const operated = e2eEngines[context.engineKind].queueOperator?.(context)
  if (!operated) throw new Error('Upshift E2E case requires a vault the E2E operator operates')
  return operated
}
