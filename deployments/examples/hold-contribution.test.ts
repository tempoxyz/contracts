import { expect, test, vi } from 'vitest'
import { holdContribution, readFundedObservation } from './hold-contribution.js'

const year = 365n * 24n * 60n * 60n
const start = { assets: 1_000_000n, timestamp: 0n, remainder: 0n }

test.each([
  [0n, 10_000n, 0n],
  [10_000n, 0n, 0n],
  [10_000n, 100_000n, 500n],
  [100_000n, 10_000n, 500n],
  [1n, 1n, 0n],
])('funds the lower observed balance (%s to %s)', (before, after, annual) => {
  const previous = { ...start, assets: before }
  expect(holdContribution(previous, { assets: after, timestamp: year }, 500n).amount).toBe(annual)
})

test('five-minute top-ups and a daily top-up pay the same whole units and carry the same fraction', () => {
  let state = start
  let paid = 0n
  for (let tick = 1n; tick <= 288n; tick++) {
    const current = { assets: start.assets, timestamp: tick * 300n }
    const { amount, remainder } = holdContribution(state, current, 500n)
    state = { ...current, remainder }
    paid += amount
  }
  const daily = holdContribution(start, { assets: start.assets, timestamp: 86_400n }, 500n)
  expect(daily.amount).toBe(136n)
  expect({ amount: paid, remainder: state.remainder }).toEqual(daily)
})

test('an empty or zero-length interval neither pays nor discards the previous fraction', () => {
  const previous = { ...start, remainder: 123n }
  for (const current of [start, { assets: 0n, timestamp: year }])
    expect(holdContribution(previous, current, 500n)).toEqual({ amount: 0n, remainder: 123n })
})

test('refuses backwards time, negative amounts and out-of-range carry', () => {
  expect(() => holdContribution(start, { ...start, timestamp: -1n }, 500n)).toThrow(RangeError)
  expect(() => holdContribution({ ...start, assets: -1n }, start, 500n)).toThrow(RangeError)
  expect(() => holdContribution(start, { ...start, assets: -1n }, 500n)).toThrow(RangeError)
  expect(() => holdContribution(start, start, -1n)).toThrow(RangeError)
  for (const remainder of [-1n, 10_000n * year])
    expect(() => holdContribution({ ...start, remainder }, start, 500n)).toThrow(RangeError)
})

const vault = '0x0000000000000000000000000000000000000001'
const hash = `0x${'1'.repeat(64)}` as const

test('the next interval includes the confirmed contribution, not just the sizing balance', async () => {
  const client = {
    getTransactionReceipt: vi.fn().mockResolvedValue({ status: 'success', blockNumber: 42n }),
    readContract: vi.fn().mockResolvedValue(10_500n),
  }
  const checkpoint = { timestamp: year, remainder: 0n }
  const funded = await readFundedObservation(client, vault, hash, checkpoint)
  expect(client.getTransactionReceipt).toHaveBeenCalledExactlyOnceWith({ hash })
  expect(client.readContract).toHaveBeenCalledExactlyOnceWith(
    expect.objectContaining({
      address: vault,
      functionName: 'totalAssets',
      blockNumber: 42n,
    }),
  )
  expect(funded).toEqual({ ...checkpoint, assets: 10_500n })
  expect(holdContribution(funded, { assets: 10_500n, timestamp: 2n * year }, 500n).amount).toBe(
    525n,
  )
})

test('receipt or historical read failures yield no new observation', async () => {
  const client = { getTransactionReceipt: vi.fn(), readContract: vi.fn() }
  const next = () => readFundedObservation(client, vault, hash, start)
  client.getTransactionReceipt.mockRejectedValueOnce(new Error('pending'))
  await expect(next()).rejects.toThrow('pending')
  client.getTransactionReceipt.mockResolvedValueOnce({ status: 'reverted', blockNumber: 42n })
  await expect(next()).rejects.toThrow('reverted')
  expect(client.readContract).not.toHaveBeenCalled()
  client.getTransactionReceipt.mockResolvedValueOnce({ status: 'success', blockNumber: 42n })
  client.readContract.mockRejectedValueOnce(new Error('unavailable'))
  await expect(next()).rejects.toThrow('unavailable')
})
