import { earnVaultAbi } from '@tempoxyz/contracts/abis'
import { quoteEarnDepositRange } from '@tempoxyz/contracts/deployments'
import { EarnShares } from 'viem/tempo'
import type { E2eContext } from '../context.js'

const LIVE_SLIPPAGE_BPS = 50

/** EarnShare a deposit of `assets` is sure to mint at the current state, through the engine's shared quote. */
export async function previewEarnDeposit(context: E2eContext, assets: bigint) {
  return (await previewEarnDepositRange(context, assets)).least
}

/** The least and most EarnShare a deposit of `assets` can mint at the current state. */
export function previewEarnDepositRange(context: E2eContext, assets: bigint) {
  const { engine, venue, earnVault } = context.contracts
  return quoteEarnDepositRange(
    context.l1Public,
    {
      engineKind: context.engineKind,
      contracts: { asset: context.assets.base, engine, venue, earnVault },
    },
    assets,
  )
}

/** The EarnVault's conservative valuation of `earnShares` in vault assets. */
export function previewEarnRedeem(context: E2eContext, earnShares: bigint) {
  return context.l1Public.readContract({
    address: context.contracts.earnVault,
    abi: earnVaultAbi,
    functionName: 'previewRedeem',
    args: [earnShares],
  })
}

export function minimumOutput(expected: bigint) {
  if (expected <= 0n) throw new Error('Preview returned zero output')
  return EarnShares.minimumOutput(expected, LIVE_SLIPPAGE_BPS)
}

/** A new private quote applies slippage to the expected credit, never to a signed minimum. */
export function minimumPrivateOutput(gross: bigint, fee: bigint, reserve: bigint) {
  const net = gross - fee
  if (net <= 0n || net < reserve) throw new Error('Earn return cannot cover the Portal fees')
  const floor = minimumOutput(net)
  const minimum = floor > reserve ? floor : reserve
  if (minimum === 0n) throw new Error('Earn return has no positive minimum')
  return minimum
}
