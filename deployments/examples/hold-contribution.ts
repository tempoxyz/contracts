import type { Address, Hash, PublicClient } from 'viem'
import { earnVaultAbi } from '../abis/index.js'

type Observation = { assets: bigint; timestamp: bigint }

type Checkpoint = { timestamp: bigint; remainder: bigint }
type Funded = Observation & Checkpoint

const divisor = 10_000n * 365n * 24n * 60n * 60n

/** At a constant balance and rate, carrying the fraction makes total funding independent of cadence. */
export function holdContribution(previous: Funded, current: Observation, annualRateBps: bigint) {
  if (current.timestamp < previous.timestamp) throw new RangeError('Clock moved backward')
  if (annualRateBps < 0n || previous.assets < 0n || current.assets < 0n)
    throw new RangeError('Negative rate or assets')
  if (previous.remainder < 0n || previous.remainder >= divisor)
    throw new RangeError('Invalid funding remainder')
  const held = previous.assets < current.assets ? previous.assets : current.assets
  const accrued =
    held * annualRateBps * (current.timestamp - previous.timestamp) + previous.remainder
  return { amount: accrued / divisor, remainder: accrued % divisor }
}

/** Recover the next observation from an already submitted contribution; this never sends a transaction. */
export async function readFundedObservation(
  client: Pick<PublicClient, 'getTransactionReceipt' | 'readContract'>,
  vault: Address,
  hash: Hash,
  checkpoint: Checkpoint,
) {
  const receipt = await client.getTransactionReceipt({ hash })
  if (receipt.status !== 'success') throw new Error(`Contribution reverted: ${hash}`)
  const assets = await client.readContract({
    address: vault,
    abi: earnVaultAbi,
    functionName: 'totalAssets',
    blockNumber: receipt.blockNumber,
  })
  return { assets, timestamp: checkpoint.timestamp, remainder: checkpoint.remainder }
}

export type FundingState =
  | { kind: 'ready'; observation: Funded }
  | ({ kind: 'pending'; hash: Hash } & Checkpoint)
export type FundingStep =
  | { kind: 'save'; observation: Funded }
  | { kind: 'fund'; amount: bigint; checkpoint: Checkpoint }

export async function nextFundingStep(
  client: Pick<PublicClient, 'getTransactionReceipt' | 'readContract'>,
  vault: Address,
  state: FundingState,
  current: Observation,
  annualRateBps: bigint,
): Promise<FundingStep> {
  if (state.kind === 'pending') {
    const { hash, timestamp, remainder } = state
    const observation = await readFundedObservation(client, vault, hash, { timestamp, remainder })
    return { kind: 'save', observation }
  }

  const { amount, remainder } = holdContribution(state.observation, current, annualRateBps)
  if (amount === 0n) return { kind: 'save', observation: { ...current, remainder } }
  return { kind: 'fund', amount, checkpoint: { timestamp: current.timestamp, remainder } }
}
