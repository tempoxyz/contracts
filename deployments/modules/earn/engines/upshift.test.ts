import { expect, test, vi } from 'vitest'
import { inspectUpshiftEngine, upshift } from './upshift.js'

const address = (n: number) => `0x${n.toString(16).padStart(40, '0')}` as const
const engine = address(1)
const vault = address(4)
const defaults: Record<string, unknown> = {
  vault,
  shareToken: address(3),
  asset: address(2),
  maxNavAge: 172800n,
  receiverImplementation: address(5),
  lpTokenAddress: address(3),
  isFeeValuationFresh: true,
  supportsInterface: true,
  shareScale: 1000000n,
}
function client(overrides: Record<string, unknown> = {}) {
  return {
    getCode: vi.fn(async () => '0x6000'),
    readContract: vi.fn(
      async ({
        address: target,
        functionName,
        args,
      }: {
        address: string
        functionName: string
        args?: readonly unknown[]
      }) => {
        const key = `${target}:${functionName}`
        if (key in overrides) return overrides[key]
        if (functionName in overrides) return overrides[functionName]
        // The vault's own asset read; the engine's is the default.
        if (target === vault && functionName === 'asset') return defaults.asset
        if (functionName === 'previewRedemption')
          return [args?.[0] === 1000000n ? 1250000n : 0n, 0n]
        if (functionName in defaults) return defaults[functionName]
        throw new Error(`Unexpected read ${functionName}`)
      },
    ),
  }
}

test('accepts an engine bound to its vault with a fresh NAV report', async () => {
  expect(await inspectUpshiftEngine(client() as never, engine)).toMatchObject({
    vault,
    shareToken: address(3),
    asset: address(2),
    readiness: { status: 'ready', blockers: [] },
  })
})

test.each([
  [{ [`${vault}:asset`]: address(9) }, 'vault asset'],
  [{ lpTokenAddress: address(9) }, 'receipt token'],
  [{ maxNavAge: 0n }, 'must be nonzero'],
  [{ supportsInterface: false }, 'capability'],
] as const)('rejects a mismatched Upshift binding %#', async (overrides, message) => {
  await expect(inspectUpshiftEngine(client(overrides) as never, engine)).rejects.toThrow(message)
})

test('rejects absent external runtime code', async () => {
  const rpc = client()
  rpc.getCode.mockResolvedValue('0x')
  await expect(inspectUpshiftEngine(rpc as never, engine)).rejects.toThrow('no runtime code')
})

test('reports a stale NAV report as blocked deposits without failing binding inspection', async () => {
  const rpc = client({ isFeeValuationFresh: false })
  const result = await inspectUpshiftEngine(rpc as never, engine, 'bindings')
  expect(result.readiness).toMatchObject({ scope: 'deposit', status: 'blocked' })
  expect(result.readiness.blockers[0]).toContain('NAV report')
  await expect(inspectUpshiftEngine(rpc as never, engine)).rejects.toThrow('deposits unavailable')
})

test('quotes a deposit at the NAV per receipt token, rounding down', async () => {
  const stack = { asset: address(2), engine, venue: address(3) }
  // 1.25 assets per receipt token: 10 assets buy 8 receipt tokens.
  expect(await upshift.quoteDeposit(client() as never, stack, 10000000n)).toBe(8000000n)
  await expect(
    upshift.quoteDeposit(client({ previewRedemption: [0n, 0n] }) as never, stack, 1n),
  ).rejects.toThrow('zero NAV')
})

test('quotes the pre-fee value of one receipt unit at the vault, not at the receipt token', async () => {
  const shareScale = 10n ** 18n
  const gross = 3_000_007n
  const assets = 2n ** 120n + 1n
  const rpc = client({ shareScale, previewRedemption: [gross, gross - 1n] })
  const stack = { asset: address(2), engine, venue: address(3) }

  expect(await upshift.quoteDeposit(rpc as never, stack, assets)).toBe(
    (assets * shareScale) / gross,
  )
  expect(rpc.readContract).toHaveBeenCalledWith(
    expect.objectContaining({
      address: vault,
      functionName: 'previewRedemption',
      args: [shareScale, false],
    }),
  )
})

test('recognizes an Upshift engine by its receiver implementation', async () => {
  expect(await upshift.recognizes(client() as never, engine)).toBe(true)
})
