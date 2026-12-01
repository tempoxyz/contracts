import { getContractAddress } from 'viem'

import { deployLocalUpshiftScriptAbi, upshiftEngineAbi } from '@tempoxyz/contracts/abis'
import * as Foundry from '../foundry.js'
import { expectAddress, type LocalEngine } from './local-engine.js'

const fixture = Foundry.fixtureScript('DeployLocalUpshift', deployLocalUpshiftScriptAbi)

/** Above any run's length: the fixture vault reports its NAV once, at deployment. */
const MAX_NAV_AGE = 30n * 86_400n

/**
 * A fee-free Upshift-compatible vault over the base asset, operated by the deployer, and the engine
 * over it. The engine belongs to a separate setup owner, as a factory-less engine does on a hosted
 * chain, so every Upshift stack exercises the `bind-core` owner handoff.
 */
export const upshift: LocalEngine = {
  hostedFixture: false,
  async provision({ baseAsset, deploy, deployAsEngineOwner }) {
    const vault = await deploy(fixture('vault', [baseAsset]))
    // The vault creates its receipt token in its constructor, its first CREATE; `validate` checks it.
    const receipt = getContractAddress({ from: vault.address, nonce: 1n })
    const engine = await deployAsEngineOwner(fixture('engine', [vault.address, MAX_NAV_AGE]))
    return {
      vault: receipt,
      engine: engine.address,
      engineFixtures: { upshiftVault: vault.address },
    }
  },
  /** The engine binds the fixture vault and its receipt token. */
  async validate(client, { baseAsset, engine, vault, engineFixtures }) {
    const { upshiftVault } = engineFixtures
    if (!engine || !upshiftVault) throw new Error('Upshift fixtures need the engine and its vault')
    const contract = { address: engine, abi: upshiftEngineAbi } as const
    const [engineVault, shareToken, asset] = await Promise.all([
      client.readContract({ ...contract, functionName: 'vault' }),
      client.readContract({ ...contract, functionName: 'shareToken' }),
      client.readContract({ ...contract, functionName: 'asset' }),
    ])
    expectAddress(engineVault, upshiftVault, 'Upshift engine vault')
    expectAddress(shareToken, vault, 'Upshift engine receipt token')
    expectAddress(asset, baseAsset, 'Upshift engine asset')
  },
  profileEngine: (address) => ({ kind: 'upshift', address }),
  metadata: {
    earnShare: { name: 'Local Upshift Vault (Earn)', symbol: 'teUPSE', decimals: 6 },
    venue: { name: 'Local Upshift Vault', symbol: 'teUPS', decimals: 6 },
  },
}
