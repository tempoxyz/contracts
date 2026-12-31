import { zeroAddress, type PublicClient } from 'viem'
import { expect, test, vi } from 'vitest'
import { parseEarnDeploymentProfile } from '../../../core/profile.js'
import { preflightEarnDeployment } from '../../../core/reconcile.js'
import { inspectUpshiftEngine, upshift } from './upshift.js'

const rpc = vi.hoisted(() => ({ client: undefined as PublicClient | undefined }))
vi.mock(import('../../../chain/runtime.js'), async (original) => ({
  ...(await original()),
  rpcClient: () => rpc.client as never,
}))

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
  // The rounded-down NAV may sit up to a unit below the true one, so the mint can be a little less.
  expect(await upshift.quoteDepositRange!(client() as never, stack, 10000000n)).toEqual({
    least: 7_999_993n,
    most: 8_000_000n,
  })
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

// A runtime reading its one address immutable at two offsets, as compiled and as deployed.
const receiverRuntime = (value: string) =>
  `0x73${value.slice(2).padStart(40, '0')}7f${value.slice(2).padStart(64, '0')}00` as const
const receiverReferences = [
  { start: 1, length: 20 },
  { start: 22, length: 32 },
]

test.each([
  ['built from other code', `${receiverRuntime(engine)}00`],
  ['bound to another engine', receiverRuntime(address(9))],
  ['without code', undefined],
] as const)('refuses an existing engine with a receiver %s', async (_, code) => {
  await expect(adopt(code)).rejects.toThrow("UpshiftRedeemReceiver does not match this checkout's")
})

test('adopts an existing engine whose receiver is this build bound to it', async () => {
  await expect(adopt(receiverRuntime(engine))).resolves.toBeUndefined()
})

/** Admits an unbound engine running this build whose receiver implementation holds `receiverCode`. */
function adopt(receiverCode: `0x${string}` | undefined) {
  const owner = address(6)
  const reads = client({ owner, earnVault: zeroAddress })
  rpc.client = {
    ...reads,
    getChainId: async () => 4217,
    getCode: async ({ address: target }: { address: string }) =>
      target === defaults.receiverImplementation ? receiverCode : '0x6000',
  } as never
  const profile = parseEarnDeploymentProfile(
    {
      version: 1,
      id: 'upshift',
      chainId: 4217,
      owner,
      engine: { kind: 'upshift', address: engine },
    },
    { deployer: owner, factories: { earn: address(7) } },
  )
  return preflightEarnDeployment(
    profile,
    'https://chain.invalid',
    undefined,
    undefined,
    'ready',
    {},
    {
      bytecode: '0x6000',
      references: [],
      referenceGroups: [],
      created: {
        bytecode: receiverRuntime('0x'),
        references: receiverReferences,
        referenceGroups: [receiverReferences],
      },
    },
  )
}
