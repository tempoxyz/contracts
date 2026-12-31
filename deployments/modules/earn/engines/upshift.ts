import {
  getAddress,
  isAddressEqual,
  toFunctionSelector,
  zeroAddress,
  type Address,
  type PublicClient,
} from 'viem'

import { upshiftEngineAbi, upshiftVaultAbi } from '../../../abis/index.js'
import { defineEngine, type EngineReadiness } from './engine.js'

// The ERC-165 IDs of the exits the definition declares: immediate and queued redemption.
const requiredInterfaces = [
  ['previewRedeem(uint256)', 'redeem(uint256,address,uint256)'],
  ['requestRedeem(uint256,bytes)', 'cancelRedeem(bytes32)'],
  ['isFeeValuationFresh()'],
].map(
  (signatures) =>
    `0x${signatures
      .reduce((id, signature) => id ^ BigInt(toFunctionSelector(signature)), 0n)
      .toString(16)
      .padStart(8, '0')}` as const,
)

/**
 * The engine's vault bindings and capabilities, plus a deposit-readiness snapshot: deposits revert
 * once the vault's NAV report is older than the engine's `maxNavAge`, which the engine's own
 * `isFeeValuationFresh` reads at chain time.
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
  const [vaultAsset, lpToken, fresh, interfaces] = await Promise.all([
    client.readContract({ ...venue, functionName: 'asset' }),
    client.readContract({ ...venue, functionName: 'lpTokenAddress' }),
    client.readContract({ ...contract, functionName: 'isFeeValuationFresh' }),
    Promise.all(
      requiredInterfaces.map((interfaceId) =>
        client.readContract({
          ...contract,
          functionName: 'supportsInterface',
          args: [interfaceId],
        }),
      ),
    ),
  ])
  if (!isAddressEqual(vaultAsset, asset))
    throw new Error('Upshift vault asset does not match the engine')
  if (!isAddressEqual(lpToken, shareToken))
    throw new Error('Upshift vault receipt token does not match the engine')
  if (maxNavAge === 0n) throw new Error('Upshift engine NAV age bound must be nonzero')
  if (!interfaces.every(Boolean))
    throw new Error('Upshift engine does not advertise its declared exit capability')
  const blockers = fresh ? [] : [`vault NAV report is older than the engine's ${maxNavAge}s bound`]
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
  // Every queued redemption is paid to a clone of it.
  createdContract: {
    contract: 'UpshiftRedeemReceiver',
    source: 'src/earn/engines/upshift/UpshiftRedeemReceiver.sol',
    readAddress: (client, engine) =>
      client.readContract({
        address: engine,
        abi: upshiftEngineAbi,
        functionName: 'receiverImplementation',
      }),
  },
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
  quoteDeposit: async (client, { engine }, assets) =>
    (await quoteUpshiftDeposit(client, engine, assets)).most,
  quoteDepositRange: (client, { engine }, assets) => quoteUpshiftDeposit(client, engine, assets),
})

/**
 * Receipt tokens at the vault's NAV per receipt token. The vault exposes no deposit preview, so this
 * inverts its redemption value before fees. That value rounds down, so the true NAV lies in
 * [navPerShare, navPerShare + 1) and the mint between the two inversions.
 */
async function quoteUpshiftDeposit(
  client: Pick<PublicClient, 'readContract'>,
  engine: Address,
  assets: bigint,
) {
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
  return {
    least: (assets * shareScale) / (navPerShare + 1n),
    most: (assets * shareScale) / navPerShare,
  }
}
