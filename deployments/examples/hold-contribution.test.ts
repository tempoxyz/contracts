import { expect, test, vi } from 'vitest'
import { holdContribution, nextFundingStep, readFundedObservation } from './hold-contribution.js'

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

test('carries dust until the first whole unit, then recovers exactly that contribution', async () => {
  const client = {
    getTransactionReceipt: vi.fn().mockResolvedValue({ status: 'success', blockNumber: 42n }),
    readContract: vi.fn().mockResolvedValue(2n),
  }
  const first = await nextFundingStep(
    client,
    vault,
    { kind: 'ready', observation: { ...start, assets: 1n } },
    { assets: 1n, timestamp: year / 2n },
    10_000n,
  )
  expect(first).toEqual({
    kind: 'save',
    observation: { assets: 1n, timestamp: year / 2n, remainder: year * 5_000n },
  })
  if (first.kind !== 'save') throw new Error('Expected a checkpoint')
  const next = await nextFundingStep(
    client,
    vault,
    { kind: 'ready', observation: first.observation },
    { assets: 1n, timestamp: year },
    10_000n,
  )
  expect(next).toEqual({ kind: 'fund', amount: 1n, checkpoint: { timestamp: year, remainder: 0n } })
  expect(client.getTransactionReceipt).not.toHaveBeenCalled()
  expect(client.readContract).not.toHaveBeenCalled()
  if (next.kind !== 'fund') throw new Error('Expected funding')
  expect(
    await nextFundingStep(
      client,
      vault,
      { kind: 'pending', hash, ...next.checkpoint },
      start,
      500n,
    ),
  ).toEqual({ kind: 'save', observation: { assets: 2n, timestamp: year, remainder: 0n } })
})

test('recovery retries the same hash and never sizes another top-up on failed reads', async () => {
  const client = { getTransactionReceipt: vi.fn(), readContract: vi.fn() }
  const pending = Object.freeze({ kind: 'pending', hash, timestamp: year, remainder: 23n } as const)
  const recover = () =>
    nextFundingStep(client, vault, pending, { assets: 100n, timestamp: year * 2n }, 500n)
  client.getTransactionReceipt
    .mockRejectedValueOnce(new Error('pending'))
    .mockResolvedValueOnce({ status: 'reverted' })
    .mockResolvedValue({ status: 'success', blockNumber: 42n })
  await expect(recover()).rejects.toThrow('pending')
  await expect(recover()).rejects.toThrow('reverted')
  expect(client.readContract).not.toHaveBeenCalled()
  client.readContract.mockRejectedValueOnce(new Error('unavailable')).mockResolvedValueOnce(310n)
  await expect(recover()).rejects.toThrow('unavailable')
  await expect(recover()).resolves.toEqual({
    kind: 'save',
    observation: { assets: 310n, timestamp: year, remainder: 23n },
  })
  expect(client.getTransactionReceipt.mock.calls).toEqual(Array(4).fill([{ hash }]))
  expect(client.readContract.mock.calls).toEqual(
    Array(2).fill([
      expect.objectContaining({ address: vault, functionName: 'totalAssets', blockNumber: 42n }),
    ]),
  )
})
