type Observation = { assets: bigint; timestamp: bigint }

const divisor = 10_000n * 365n * 24n * 60n * 60n

/** At a constant balance and rate, carrying the fraction makes total funding independent of cadence. */
export function holdContribution(
  previous: Observation & { remainder: bigint },
  current: Observation,
  annualRateBps: bigint,
) {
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
