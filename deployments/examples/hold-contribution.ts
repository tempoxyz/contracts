/** Sizes a Hold contribution on the lower of the two observed asset balances. */
export function holdContribution(
  previous: { assets: bigint; timestamp: bigint },
  current: { assets: bigint; timestamp: bigint },
  annualRateBps: bigint,
) {
  if (current.timestamp < previous.timestamp) throw new RangeError('Clock moved backward')
  if (annualRateBps < 0n || previous.assets < 0n || current.assets < 0n)
    throw new RangeError('Negative rate or assets')
  const held = previous.assets < current.assets ? previous.assets : current.assets
  return (held * annualRateBps * (current.timestamp - previous.timestamp)) / (10_000n * 31_536_000n)
}
