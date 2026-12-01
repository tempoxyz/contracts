import { deployLocalUpshiftScriptAbi, upshiftEngineAbi } from '@tempoxyz/contracts/abis'
import {
  encodeAbiParameters,
  getAddress,
  isAddressEqual,
  parseAbiParameters,
  zeroAddress,
} from 'viem'

import * as Foundry from '../foundry.js'
import { expectAddress, type LocalEngine } from './local-engine.js'

const fixture = Foundry.fixtureScript('DeployLocalUpshift', deployLocalUpshiftScriptAbi)

/**
 * A stand-in Upshift vault with its receipt token and nonzero redemption fees, and the engine over
 * it. The deployer is the vault's operator, so a run can pay a queued redemption before its claim
 * date. The engine accepts a NAV report one day old, or ten years on a persistent chain, whose
 * fixture vault reports only at deployment.
 */
export const upshift: LocalEngine = {
  hostedFixture: {
    overPathUsd: true,
    async engineConstructorArgs(client, engine) {
      const contract = { address: engine, abi: upshiftEngineAbi } as const
      const [vault, owner, maxNavAge, name, symbol] = await Promise.all([
        client.readContract({ ...contract, functionName: 'vault' }),
        client.readContract({ ...contract, functionName: 'owner' }),
        client.readContract({ ...contract, functionName: 'maxNavAge' }),
        client.readContract({ ...contract, functionName: 'name' }),
        client.readContract({ ...contract, functionName: 'symbol' }),
      ])
      return encodeAbiParameters(parseAbiParameters('address, address, uint64, string, string'), [
        vault,
        owner,
        maxNavAge,
        name,
        symbol,
      ])
    },
  },
  async provision({ baseAsset, deploy, persistent, run }) {
    const maxNavAge = persistent ? 10n * 365n * 86_400n : 86_400n
    const shareToken = await deploy(fixture('shareToken', []))
    const vault = await deploy(fixture('vault', [baseAsset, shareToken.address]))
    await run(fixture('configure', [shareToken.address, vault.address]))
    const engine = await deploy(
      fixture('engine', [vault.address, maxNavAge], {
        rawGasEstimate: true,
        // The engine also creates its receiver implementation; accept only the unbound engine.
        async resolveAddress({ candidates, client }) {
          for (const candidate of candidates) {
            try {
              const contract = { address: candidate, abi: upshiftEngineAbi } as const
              const [engineVault, earnVault] = await Promise.all([
                client.readContract({ ...contract, functionName: 'vault' }),
                client.readContract({ ...contract, functionName: 'earnVault' }),
              ])
              if (
                isAddressEqual(engineVault, vault.address) &&
                isAddressEqual(earnVault, zeroAddress)
              )
                return getAddress(candidate)
            } catch {
              // Candidate is not the engine deployed by this step.
            }
          }
          throw new Error('Upshift engine broadcast did not identify the engine it deployed')
        },
      }),
    )
    return {
      vault: shareToken.address,
      engine: engine.address,
      engineFixtures: { upshiftVault: vault.address },
    }
  },
  /** The engine holds the fixture vault's receipt token over the base asset. */
  async validate(client, { baseAsset, engine, vault, engineFixtures: { upshiftVault } }) {
    if (!engine || !upshiftVault) throw new Error('Upshift fixtures need the engine and its vault')
    const contract = { address: engine, abi: upshiftEngineAbi } as const
    const [engineVault, shareToken, asset] = await Promise.all([
      client.readContract({ ...contract, functionName: 'vault' }),
      client.readContract({ ...contract, functionName: 'shareToken' }),
      client.readContract({ ...contract, functionName: 'asset' }),
    ])
    expectAddress(engineVault, upshiftVault, 'Upshift fixture vault')
    expectAddress(shareToken, vault, 'Upshift fixture receipt token')
    expectAddress(asset, baseAsset, 'Upshift fixture asset')
  },
  profileEngine: (address) => ({ kind: 'upshift', address }),
  metadata: {
    earnShare: { name: 'Local Upshift Vault (Earn)', symbol: 'upLOCALE', decimals: 6 },
    venue: { name: 'Local Upshift Vault', symbol: 'upLOCAL', decimals: 6 },
  },
}
