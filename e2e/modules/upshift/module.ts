import { encodeFunctionData, parseEventLogs } from 'viem'

import { earnVaultAbi, upshiftEngineAbi, upshiftVaultAbi } from '@tempoxyz/contracts/abis'
import { e2eEngines } from '../../engines/index.js'
import type { E2eCase } from '../../harness/case.js'
import type { E2eContext } from '../../harness/context.js'
import { approve, mintVaultAsset, tokenBalance } from '../../harness/support/funding.js'
import { deposit } from '../../harness/support/public.js'
import { expectRevertedWrite, write } from '../../harness/support/transactions.js'
import { assert } from '../../harness/support/utils.js'

const AMOUNT = 1_000_000n
const REVERT_GAS_LIMIT = 1_000_000n

/**
 * Queued redemption through an Upshift vault. Engine and vault edge cases are covered by the Upshift
 * Solidity tests; this case proves the deployed request lifecycle end to end.
 */
export const cases: readonly E2eCase[] = [
  {
    id: 'upshift-async-redeem',
    description:
      'A queued Upshift redemption cannot be cancelled or settled before the vault pays it, and once the vault operator pays its receiver anyone settles it to the stored receiver.',
    default: false,
    launch: true,
    requiredCapabilities: ['asyncRedeem'],
    requiredEngineHooks: ['upshiftVault'],
    coverage: { 'queued-redeem': ['positive', 'recovery'] },
    async run(context) {
      const vault = e2eEngines[context.engineKind].upshiftVault?.(context)
      if (!vault) throw new Error('Upshift E2E case requires the fixture vault address')
      const user = context.actors.user.wallet
      const engine = { address: context.contracts.engine, abi: upshiftEngineAbi } as const

      await mintVaultAsset(context, AMOUNT)
      const { earnShares } = await deposit(context, {
        assets: AMOUNT,
        minimumEarnShares: 1n,
        receiver: context.user.address,
      })
      await approve(
        context,
        user,
        context.contracts.earnShare,
        context.contracts.earnVault,
        earnShares,
      )
      const requested = await write(user, {
        address: context.contracts.earnVault,
        abi: earnVaultAbi,
        functionName: 'requestRedeem',
        args: [earnShares, '0x', context.user.address],
      })
      const request = parseEventLogs({
        abi: earnVaultAbi,
        eventName: 'RedeemRequested',
        logs: requested.logs,
      })[0]
      if (!request) throw new Error('EarnVault did not emit RedeemRequested')
      const { requestId } = request.args
      assert((await pendingCount(context)) === 1n, 'request did not open a pending claim')

      await expectRevertedWrite(
        context,
        () =>
          user.sendTransaction({
            to: context.contracts.earnVault,
            data: encodeFunctionData({
              abi: earnVaultAbi,
              functionName: 'cancelRedeem',
              args: [requestId, 1n],
            }),
            gas: REVERT_GAS_LIMIT,
          }),
        'Upshift queued exit was cancelled',
      )
      await expectRevertedWrite(
        context,
        () =>
          user.sendTransaction({
            to: engine.address,
            data: encodeFunctionData({
              abi: upshiftEngineAbi,
              functionName: 'settleRedeem',
              args: [requestId],
            }),
            gas: REVERT_GAS_LIMIT,
          }),
        'Upshift queued exit settled before the vault paid it',
      )
      assert((await pendingCount(context)) === 1n, 'rejected cancel or settle closed the claim')

      const [, receiver, , year, month, day] = await context.l1Public.readContract({
        ...engine,
        functionName: 'getClaim',
        args: [requestId],
      })
      await write(context.actors.operator.wallet, {
        address: vault,
        abi: upshiftVaultAbi,
        functionName: 'claim',
        args: [year, month, day, receiver],
      })
      const assetsBefore = await tokenBalance(context, context.assets.base, context.user.address)
      const settled = await write(user, {
        ...engine,
        functionName: 'settleRedeem',
        args: [requestId],
      })
      const assetsAfter = await tokenBalance(context, context.assets.base, context.user.address)
      const settlement = parseEventLogs({
        abi: upshiftEngineAbi,
        eventName: 'RedeemSettled',
        logs: settled.logs,
      })[0]
      if (!settlement) throw new Error('UpshiftEngine did not emit RedeemSettled')
      assert((await pendingCount(context)) === 0n, 'settled claim remained pending')
      assert(settlement.args.assets > 0n, 'settlement paid nothing')
      assert(
        assetsAfter - assetsBefore === settlement.args.assets,
        'settlement paid the stored receiver the wrong asset amount',
      )
    },
  },
]

function pendingCount(context: E2eContext) {
  return context.l1Public.readContract({
    address: context.contracts.earnVault,
    abi: earnVaultAbi,
    functionName: 'openRedeemRequestCount',
  })
}
