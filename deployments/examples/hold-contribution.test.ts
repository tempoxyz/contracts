import { expect, test } from 'vitest'
import { holdContribution } from './hold-contribution.js'

const year = 365n * 24n * 60n * 60n

test.each([
  [0n, 10_000n, 0n],
  [10_000n, 0n, 0n],
  [10_000n, 100_000n, 500n],
  [100_000n, 10_000n, 500n],
  [1n, 1n, 0n],
])('funds the lower observed balance (%s to %s)', (before, after, annual) => {
  const previous = { assets: before, timestamp: 17n }
  expect(holdContribution(previous, { assets: after, timestamp: 17n + year }, 500n)).toBe(annual)
  expect(holdContribution(previous, { assets: after, timestamp: 17n }, 500n)).toBe(0n)
})

test('floors once in base units and refuses a backwards interval', () => {
  const previous = { assets: 3n, timestamp: 10n }
  expect(holdContribution(previous, { assets: 3n, timestamp: 10n + 2n * year }, 2_500n)).toBe(1n)
  expect(() => holdContribution(previous, { assets: 3n, timestamp: 9n }, 500n)).toThrow(RangeError)
})
