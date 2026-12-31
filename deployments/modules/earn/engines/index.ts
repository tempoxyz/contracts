import { erc20Abi, getAddress, zeroAddress, type Address, type PublicClient } from 'viem'

import { earnEngineBindingAbi, earnFeesAbi, earnVaultAbi } from '../../../abis/index.js'
import type { Engine, EngineFactory, EngineStack } from './engine.js'
import { erc4626 } from './erc4626.js'
import { propamm } from './propamm.js'
import { upshift } from './upshift.js'
import { veda } from './veda.js'

export { factoryReleaseEntryPoint, factoryReleaseStep } from './engine.js'
export type {
  Engine,
  EngineDeployInput,
  EngineFactory,
  EngineReadiness,
  EngineStack,
  PeripheryContract,
} from './engine.js'

/** Every engine kind. A new kind is its own `defineEngine` module plus one entry here. */
const registry = { erc4626, veda, propamm, upshift }

export type EngineKind = keyof typeof registry

/** Kinds the lifecycle can provision from a venue through their shared factory. */
export type FactoryEngineKind = {
  [Kind in EngineKind]: (typeof registry)[Kind] extends { factory: EngineFactory } ? Kind : never
}[EngineKind]

/** Release keys of the engine factories, e.g. `erc4626Engine`. */
export type EngineFactoryKey = (typeof registry)[FactoryEngineKind]['factory']['releaseKey']

export const engineDefinitions: Readonly<Record<EngineKind, Engine>> = registry

export const engineKinds = Object.keys(registry) as EngineKind[]

/** Every engine factory a shared release can carry, in registry order. */
export const engineFactories = engineKinds.flatMap((kind) => {
  const factory = engineDefinitions[kind].factory
  return factory ? [factory as EngineFactory & { releaseKey: EngineFactoryKey }] : []
})

type ReadClient = Pick<PublicClient, 'readContract'>

/** The venue a deployed engine holds shares of, read from the engine itself. */
export async function readEngineVenue(client: ReadClient, kind: EngineKind, engine: Address) {
  return getAddress(await engineDefinitions[kind].readVenue(client, engine))
}

/** An engine's asset, owner, and EarnVault binding, plus that EarnVault's operator once bound. */
export async function readEngineBinding(
  client: Pick<PublicClient, 'getCode' | 'readContract'>,
  engine: Address,
) {
  const contract = { address: engine, abi: earnEngineBindingAbi } as const
  const [asset, owner, earnVault] = (
    await Promise.all([
      client.readContract({ ...contract, functionName: 'asset' }),
      client.readContract({ ...contract, functionName: 'owner' }),
      client.readContract({ ...contract, functionName: 'earnVault' }),
    ])
  ).map((value) => getAddress(value)) as [Address, Address, Address]
  const vaultOperator = await (async () => {
    if (earnVault === zeroAddress) return undefined
    try {
      const code = await client.getCode({ address: earnVault })
      if (!code || code === '0x') throw new Error('bound address has no runtime code')
      return getAddress(
        await client.readContract({
          address: earnVault,
          abi: earnVaultAbi,
          functionName: 'operator',
        }),
      )
    } catch (cause) {
      throw new Error(
        `Engine ${engine} is already bound to ${earnVault}, which is not a readable EarnVault`,
        { cause },
      )
    }
  })()
  return { asset, owner, earnVault, vaultOperator }
}

/**
 * Engine-specific binding inspection beyond the shared stack checks, returning the engine's
 * deposit readiness when it has one.
 */
export async function inspectEngineBindings(
  client: Pick<PublicClient, 'getCode' | 'readContract'>,
  kind: EngineKind,
  engine: Address,
  mode: 'ready' | 'bindings' = 'bindings',
) {
  return engineDefinitions[kind].inspectBindings?.(client, engine, mode)
}

/** EarnShare a deposit of `assets` is sure to mint at the current state, through the engine's own quote. */
export async function quoteEarnDeposit(
  client: ReadClient & Pick<PublicClient, 'getBlockNumber'>,
  stack: { engineKind: EngineKind; contracts: EngineStack & { earnVault: Address } },
  assets: bigint,
) {
  return (await quoteEarnDepositRange(client, stack, assets)).least
}

/**
 * The least and most EarnShare a deposit of `assets` can mint at the current state. They differ only
 * when the engine's own quote is a range.
 */
export async function quoteEarnDepositRange(
  client: ReadClient & Pick<PublicClient, 'getBlockNumber'>,
  stack: { engineKind: EngineKind; contracts: EngineStack & { earnVault: Address } },
  assets: bigint,
) {
  // All venue and accrual reads use one block, so pending fees and supply cannot straddle a deposit.
  const blockNumber = await client.getBlockNumber({ cacheTime: 0 })
  const snapshot: ReadClient = {
    readContract: (parameters) => client.readContract({ ...parameters, blockNumber } as never),
  }
  const vault = { address: stack.contracts.earnVault, abi: earnVaultAbi } as const
  const definition = engineDefinitions[stack.engineKind]
  const [minted, supply, held, earnFees, currentEngine] = await Promise.all([
    definition.quoteDepositRange
      ? definition.quoteDepositRange(snapshot, stack.contracts, assets)
      : definition.quoteDeposit(snapshot, stack.contracts, assets).then((shares) => ({
          least: shares,
          most: shares,
        })),
    snapshot.readContract({ ...vault, functionName: 'totalEarnShares' }),
    snapshot.readContract({ ...vault, functionName: 'engineShares' }),
    snapshot.readContract({ ...vault, functionName: 'earnFees' }),
    snapshot.readContract({ ...vault, functionName: 'engine' }),
  ])
  if (getAddress(currentEngine) !== getAddress(stack.contracts.engine))
    throw new Error('EarnVault engine changed before the deposit quote; reload the stack')
  const fees = await snapshot.readContract({
    address: earnFees,
    abi: earnFeesAbi,
    functionName: 'previewAccruedFees',
  })
  const projectedSupply = supply + fees.totalFeeEarnShares
  const totalAssets = await snapshot.readContract({ ...vault, functionName: 'totalAssets' })
  // A deposit into supply with no backing restarts the pool at the empty-pool rate, like an empty pool.
  const restarts = projectedSupply !== 0n && totalAssets === 0n
  if (projectedSupply === 0n || restarts) {
    const [engineScale, share] = await Promise.all([
      engineDefinitions[stack.engineKind].shareScale(snapshot, currentEngine),
      snapshot.readContract({ ...vault, functionName: 'earnShare' }),
    ])
    const decimals = await snapshot.readContract({
      address: share,
      abi: erc20Abi,
      functionName: 'decimals',
    })
    if (engineScale <= 0n || decimals > 77)
      throw new Error('Earn engine or share has an invalid scale')
    const earnShareScale = 10n ** BigInt(decimals)
    const earnShares = acceptableEarnShares(minted, engineScale, earnShareScale)
    // The vault admits a restart only when the stranded position and the unbacked supply's dilution are
    // each within one basis point of the entry, for every entry the deposit can mint. The stranded
    // allowance is least at the smallest entry.
    if (!restarts) return earnShares
    if (held > minted.least / 10_000n)
      throw new Error('EarnVault has active supply without managed backing')
    const dilution = dilutesNegligibly(minted, engineScale, earnShareScale, projectedSupply)
    if (dilution === false) throw new Error('EarnVault has active supply without managed backing')
    if (dilution === undefined)
      throw new Error('Could not confirm the restart dilution for this amount; try another amount')
    return earnShares
  }

  if (held === 0n) throw new Error('EarnVault has active supply without managed backing')
  // Deposit accrues fee shares and reanchors to managed custody before converting venue output.
  return acceptableEarnShares(minted, held, projectedSupply)
}

/**
 * Whether unbacked supply dilutes every entry in the range by at most one basis point, as the vault's
 * restart guard checks with the EarnShare each entry mints at the empty-pool rate. Undefined when the
 * range could not be resolved within the work budget.
 */
function dilutesNegligibly(
  minted: { least: bigint; most: bigint },
  engineScale: bigint,
  earnShareScale: bigint,
  supply: bigint,
) {
  const shares = (entry: bigint) => (entry * earnShareScale) / engineScale
  const loss = (entry: bigint, earnShares: bigint) =>
    entry - (entry * earnShares) / (earnShares + supply)
  const fits = (entry: bigint) => loss(entry, shares(entry)) <= entry / 10_000n
  // An entry fits when entry * supply - allowance * EarnShare <= allowance * supply. Within one
  // allowance, each next entry adds supply to the left side and allowance times its EarnShare step,
  // `step` or `step + 1`, to the subtracted term. Where supply is at least the largest such
  // increment the left side never falls, so the interval's largest entry decides; where it is at most
  // the smallest it never rises, so the smallest decides.
  const step = earnShareScale / engineScale
  const largest = earnShareScale % engineScale === 0n ? step : step + 1n
  const pending = [[minted.least, minted.most] as const]
  for (let budget = 4_096; pending.length > 0; budget--) {
    if (budget === 0) return undefined
    const [low, high] = pending.pop()!
    const allowance = low / 10_000n
    if (high / 10_000n === allowance) {
      if (supply >= allowance * largest) {
        if (!fits(high)) return false
        continue
      }
      if (supply <= allowance * step) {
        if (!fits(low)) return false
        continue
      }
    }
    // More EarnShare only shrinks dilution, so the largest entry at the smallest entry's EarnShare
    // bounds every loss in the interval, held to the smallest entry's allowance.
    if (loss(high, shares(low)) <= allowance) continue
    if (low === high) return false
    const middle = (low + high) / 2n
    pending.push([middle + 1n, high], [low, middle])
  }
  return true
}

/**
 * The EarnShare range a deposit can receive. The vault refuses a zero mint, and an entry whose
 * floor-rounded EarnShare is worth over one basis point less at its rate. The quote must hold for
 * every amount the engine can mint, so any refused amount in the range refuses the deposit.
 */
function acceptableEarnShares(
  minted: { least: bigint; most: bigint },
  rateEngineShares: bigint,
  rateEarnShares: bigint,
) {
  const tooSmall = new Error(
    'Deposit is too small: rounding to whole EarnShare units would lose over one basis point',
  )
  const earnShares = (minted.least * rateEarnShares) / rateEngineShares
  if (earnShares === 0n) throw tooSmall
  // Rounding loses at most ceil((rateEngineShares - 1) / rateEarnShares), so larger mints all pass.
  const maxLoss = (rateEngineShares - 1n + rateEarnShares - 1n) / rateEarnShares
  // Within one EarnShare output the loss grows by one per unit and the threshold by at most one, so
  // only the largest amount of each output in the range can fail.
  let amount = minted.least
  while (amount <= minted.most && amount / 10_000n < maxLoss) {
    const output = (amount * rateEarnShares) / rateEngineShares
    const next = ((output + 1n) * rateEngineShares + rateEarnShares - 1n) / rateEarnShares
    const top = next - 1n < minted.most ? next - 1n : minted.most
    if (top - (output * rateEngineShares) / rateEarnShares > top / 10_000n) throw tooSmall
    amount = top + 1n
  }
  return { least: earnShares, most: (minted.most * rateEarnShares) / rateEngineShares }
}

/** Resolves a migrated engine's supported adapter; ambiguous or unknown interfaces fail closed. */
export async function readEngineKind(client: ReadClient, engine: Address): Promise<EngineKind> {
  const matches = await Promise.all(
    engineKinds.map(async (kind) => {
      try {
        return (await engineDefinitions[kind].recognizes(client, engine)) ? kind : undefined
      } catch {
        return undefined
      }
    }),
  )
  const supported = matches.filter((kind) => kind !== undefined)
  if (supported.length !== 1)
    throw new Error(`Current engine ${engine} has unknown or ambiguous engine interfaces`)
  return supported[0]!
}
