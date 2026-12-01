import { zeroAddress } from 'viem'

import { upshiftEngineAbi, upshiftVaultAbi } from '../../../abis/index.js'
import { defineEngine } from './engine.js'

/**
 * One Upshift vault, held through its separate receipt token; see `docs/earn/modules/upshift.md`.
 * Queued exits cannot be cancelled, and there is no exact withdrawal.
 */
export const upshift = defineEngine({
  label: 'Upshift',
  engineContract: 'UpshiftEngine',
  engineSource: 'src/earn/engines/upshift/UpshiftEngine.sol',
  venueLabel: 'Upshift receipt token',
  periphery: [{ name: 'vault' }],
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
  readVenue: (client, engine) =>
    client.readContract({ address: engine, abi: upshiftEngineAbi, functionName: 'shareToken' }),
  readPeriphery: async (client, engine) => ({
    vault: await client.readContract({
      address: engine,
      abi: upshiftEngineAbi,
      functionName: 'vault',
    }),
  }),
  /** The receipt tokens the vault previews for the deposit, which the engine holds as minted. */
  async quoteDeposit(client, { asset, engine }, assets) {
    const vault = await client.readContract({
      address: engine,
      abi: upshiftEngineAbi,
      functionName: 'vault',
    })
    const [shares] = await client.readContract({
      address: vault,
      abi: upshiftVaultAbi,
      functionName: 'previewDeposit',
      args: [asset, assets],
    })
    return shares
  },
})
