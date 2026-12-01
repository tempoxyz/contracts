import { getAddress, isAddressEqual, zeroAddress, type Address, type PublicClient } from 'viem'

import { upshiftEngineAbi, upshiftVaultAbi } from '../../../abis/index.js'
import { defineEngine, type EngineReadiness } from './engine.js'

/**
 * The engine's vault bindings, plus a deposit-readiness snapshot of the vault's NAV report: deposits
 * revert once it is older than the engine's `maxNavAge`.
 */
export async function inspectUpshiftEngine(
  client: Pick<PublicClient, 'getCode' | 'readContract'>,
  engine: Address,
  mode: 'ready' | 'bindings' = 'ready',
) {
  const contract = { address: engine, abi: upshiftEngineAbi } as const
  const [vault, shareToken, asset, maxNavAge, receiverImplementation] = await Promise.all([
    client.readContract({ ...contract, functionName: 'vault' }),
    client.readContract({ ...contract, functionName: 'shareToken' }),
    client.readContract({ ...contract, functionName: 'asset' }),
    client.readContract({ ...contract, functionName: 'maxNavAge' }),
    client.readContract({ ...contract, functionName: 'receiverImplementation' }),
  ])
  for (const [label, address] of Object.entries({
    vault,
    shareToken,
    asset,
    receiverImplementation,
  })) {
    const code = await client.getCode({ address })
    if (!code || code === '0x') throw new Error(`Upshift ${label} has no runtime code`)
  }
  const venue = { address: vault, abi: upshiftVaultAbi } as const
  const [vaultAsset, lpToken, updatedAt] = await Promise.all([
    client.readContract({ ...venue, functionName: 'asset' }),
    client.readContract({ ...venue, functionName: 'lpTokenAddress' }),
    client.readContract({ ...venue, functionName: 'assetsUpdatedOn' }),
  ])
  if (!isAddressEqual(vaultAsset, asset))
    throw new Error('Upshift vault asset does not match the engine')
  if (!isAddressEqual(lpToken, shareToken))
    throw new Error('Upshift vault receipt token does not match the engine')
  const now = BigInt(Math.floor(Date.now() / 1000))
  const blockers =
    updatedAt === 0n || updatedAt > now
      ? ['Upshift NAV report timestamp is unset or in the future']
      : now - updatedAt > maxNavAge
        ? [`Upshift NAV report is ${now - updatedAt}s old, above the engine's ${maxNavAge}s bound`]
        : []
  const readiness: EngineReadiness = {
    scope: 'deposit',
    status: blockers.length ? 'blocked' : 'ready',
    blockers,
    warnings: [],
  }
  if (mode === 'ready' && blockers.length > 0)
    throw new Error(`Upshift deposits unavailable: ${blockers.join('; ')}`)
  return { vault, shareToken, asset, maxNavAge, readiness }
}

/** One Upshift (August) tokenized vault; see `docs/earn/modules/upshift.md`. */
export const upshift = defineEngine({
  label: 'Upshift',
  engineContract: 'UpshiftEngine',
  engineSource: 'src/earn/engines/upshift/UpshiftEngine.sol',
  venueLabel: 'Upshift receipt token',
  idleAssetResidue: true,
  periphery: [],
  capabilities: {
    inKindDeposit: false,
    redeem: true,
    boundedRedeem: true,
    exactWithdraw: false,
    asyncRedeem: true,
  },
  recognizes: async (client, engine) =>
    (await client.readContract({
      address: engine,
      abi: upshiftEngineAbi,
      functionName: 'receiverImplementation',
    })) !== zeroAddress,
  shareScale: (client, engine) =>
    client.readContract({ address: engine, abi: upshiftEngineAbi, functionName: 'shareScale' }),
  readVenue: async (client, engine) =>
    getAddress(
      await client.readContract({
        address: engine,
        abi: upshiftEngineAbi,
        functionName: 'shareToken',
      }),
    ),
  inspectBindings: async (client, engine, mode) =>
    (await inspectUpshiftEngine(client, engine, mode)).readiness,
  /**
   * Receipt tokens at the vault's NAV per receipt token. The vault exposes no deposit preview, so this
   * inverts its redemption value before fees, which rounds the price down and the estimate up by at
   * most a unit; callers bound it with slippage.
   */
  async quoteDeposit(client, { engine }, assets) {
    const contract = { address: engine, abi: upshiftEngineAbi } as const
    const [vault, shareScale] = await Promise.all([
      client.readContract({ ...contract, functionName: 'vault' }),
      client.readContract({ ...contract, functionName: 'shareScale' }),
    ])
    const [navPerShare] = await client.readContract({
      address: vault,
      abi: upshiftVaultAbi,
      functionName: 'previewRedemption',
      args: [shareScale, false],
    })
    if (navPerShare === 0n) throw new Error('Upshift vault quoted a zero NAV per receipt token')
    return (assets * shareScale) / navPerShare
  },
})
