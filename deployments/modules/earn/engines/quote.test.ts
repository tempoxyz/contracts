import { describe, expect, test } from 'vitest'
import { EarnShares } from 'viem/tempo'

import { quoteEarnDeposit, quoteEarnDepositRange } from './index.js'

const address = `0x${'1'.repeat(40)}` as const
const stack = {
  engineKind: 'erc4626',
  contracts: { asset: address, engine: address, venue: address, earnVault: address },
} as const

describe('quoteEarnDeposit', () => {
  test('quotes post-accrual supply and keeps requested slippage despite pending fees', async () => {
    const expected = await quoteEarnDeposit(quoteClient(), stack, 10_000_000n)
    expect(expected).toBe(11_000_000n)
    const minimum = EarnShares.minimumOutput(expected, 50)
    expect(minimum).toBe(10_945_000n)
    // A 1% venue deterioration would pass the old stale 9.95 minimum, but fails the fee-aware one.
    const deteriorated = (9_900_000n * 110_000_000n) / 100_000_000n
    expect(deteriorated).toBeLessThan(minimum)
    expect(deteriorated).toBeGreaterThan(EarnShares.minimumOutput(10_000_000n, 50))
  })
  test('uses managed custody, not quarantined raw surplus, for the accrual anchor', async () => {
    expect(
      await quoteEarnDeposit(quoteClient({ engineShares: 50_000_000n }), stack, 10_000_000n),
    ).toBe(22_000_000n)
  })
  test('refuses an entry the vault rejects for rounding away over one basis point', async () => {
    // One EarnShare unit is worth 1.05 engine shares: 5,000 mint 4,761 units worth 4,999.
    const rate = {
      totalEarnShares: 1_000_000_000n,
      engineShares: 1_050_000_000n,
      previewAccruedFees: { totalFeeEarnShares: 0n },
    }
    await expect(
      quoteEarnDeposit(quoteClient({ ...rate, previewDeposit: 5_000n }), stack, 5_000n),
    ).rejects.toThrow('Deposit is too small')
    // 10,000 mint 9,523 units worth 9,999, exactly one basis point less.
    expect(
      await quoteEarnDeposit(quoteClient({ ...rate, previewDeposit: 10_000n }), stack, 10_000n),
    ).toBe(9_523n)
    // An empty pool rounds at its own rate: an 8-decimal engine share into 6-decimal EarnShare.
    const empty = {
      totalEarnShares: 0n,
      previewAccruedFees: { totalFeeEarnShares: 0n },
      shareScale: 100_000_000n,
    }
    await expect(
      quoteEarnDeposit(quoteClient({ ...empty, previewDeposit: 5_050n }), stack, 5_050n),
    ).rejects.toThrow('Deposit is too small')
    expect(
      await quoteEarnDeposit(quoteClient({ ...empty, previewDeposit: 5_000n }), stack, 5_000n),
    ).toBe(50n)
  })
  test('holds an inexact quote to every amount the engine can mint', async () => {
    const upshift = { ...stack, engineKind: 'upshift' } as const
    const atPar = { vault: address, previewRedemption: [1_000_000n, 1_000_000n] }
    const noFees = { previewAccruedFees: { totalFeeEarnShares: 0n } }
    // Upshift's NAV inversion brackets the mint: 22 assets mint 21 or 22 receipt units.
    // At 1.05 engine shares per EarnShare unit 21 convert exactly, but 22 lose a unit to rounding.
    const rate = { ...noFees, totalEarnShares: 1_000_000_000n, engineShares: 1_050_000_000n }
    await expect(
      quoteEarnDeposit(quoteClient({ ...rate, ...atPar }), upshift, 22n),
    ).rejects.toThrow('Deposit is too small')
    // When every amount converts, the quote is the output of the smallest, so the minimum holds.
    expect(
      await quoteEarnDeposit(
        quoteClient({ ...noFees, ...atPar, engineShares: 100_000_000n }),
        upshift,
        22n,
      ),
    ).toBe(21n)
    // The range's top bounds what the deposit can mint.
    expect(
      await quoteEarnDepositRange(
        quoteClient({ ...noFees, ...atPar, engineShares: 100_000_000n }),
        upshift,
        22n,
      ),
    ).toEqual({ least: 21n, most: 22n })
    // A deposit that may mint nothing is refused: the engine reverts on a zero mint.
    const thin = { ...noFees, ...atPar, totalEarnShares: 3n, engineShares: 2n, totalAssets: 2n }
    await expect(quoteEarnDeposit(quoteClient(thin), upshift, 1n)).rejects.toThrow(
      'Deposit is too small',
    )
    // An 18-decimal receipt for a 6-decimal asset widens the bracket with the deposit; large mints
    // round within one basis point at any amount in it.
    const wide = {
      ...noFees,
      vault: address,
      shareScale: 10n ** 18n,
      previewRedemption: [1_000_000n, 1_000_000n],
      totalEarnShares: 100_000_000n,
      engineShares: 100n * 10n ** 18n,
    }
    const least = (6_000_000n * 10n ** 18n) / 1_000_001n
    expect(await quoteEarnDeposit(quoteClient(wide), upshift, 6_000_000n)).toBe(
      (least * 100_000_000n) / (100n * 10n ** 18n),
    )
    // A small first deposit spans billions of receipt amounts within a few EarnShare outputs, so the
    // check walks outputs, not amounts.
    const first = {
      ...noFees,
      vault: address,
      shareScale: 10n ** 18n,
      previewRedemption: [1_250_000n, 1_250_000n],
      totalEarnShares: 0n,
    }
    const range = await quoteEarnDepositRange(quoteClient(first), upshift, 12_001n)
    expect(range).toEqual({
      least: (12_001n * 10n ** 18n) / 1_250_001n / 10n ** 12n,
      most: (12_001n * 10n ** 18n) / 1_250_000n / 10n ** 12n,
    })
  })
  test('rejects an engine migration between stack inspection and snapshot', async () => {
    await expect(
      quoteEarnDeposit(quoteClient({ engine: `0x${'2'.repeat(40)}` }), stack, 10_000_000n),
    ).rejects.toThrow('engine changed')
  })
  test('preserves the contract decimal range above 18 and rejects scales beyond uint256', async () => {
    const empty = { totalEarnShares: 0n, previewAccruedFees: { totalFeeEarnShares: 0n } }
    expect(
      await quoteEarnDeposit(quoteClient({ ...empty, decimals: 19 }), stack, 10_000_000n),
    ).toBe(10n ** 20n)
    await expect(
      quoteEarnDeposit(quoteClient({ ...empty, decimals: 78 }), stack, 10_000_000n),
    ).rejects.toThrow('invalid scale')
  })
  test('retains empty-pool precision normalization and rejects zero backing with active supply', async () => {
    expect(
      await quoteEarnDeposit(
        quoteClient({ totalEarnShares: 0n, previewAccruedFees: { totalFeeEarnShares: 0n } }),
        stack,
        10_000_000n,
      ),
    ).toBe(10_000_000n)
    await expect(
      quoteEarnDeposit(quoteClient({ engineShares: 0n }), stack, 10_000_000n),
    ).rejects.toThrow('without managed backing')
  })
  test('quotes a restart of unbacked supply at the empty-pool rate only when it is negligible', async () => {
    const unbacked = { totalAssets: 0n, previewAccruedFees: { totalFeeEarnShares: 0n } }
    expect(
      await quoteEarnDeposit(
        quoteClient({ ...unbacked, totalEarnShares: 1n, engineShares: 0n }),
        stack,
        10_000_000n,
      ),
    ).toBe(10_000_000n)
    // Stranded engine shares a venue prices at zero for now are never written off.
    await expect(
      quoteEarnDeposit(
        quoteClient({ ...unbacked, totalEarnShares: 1n, engineShares: 5_000_000n }),
        stack,
        10_000_000n,
      ),
    ).rejects.toThrow('without managed backing')
    // An asset deposit carries its own value, so a venue whose shares are worth zero today still restarts.
    expect(
      await quoteEarnDeposit(
        quoteClient({ ...unbacked, totalEarnShares: 1n, engineShares: 0n, valueOf: 0n }),
        stack,
        10_000_000n,
      ),
    ).toBe(10_000_000n)
    // Supply that would dilute the entrant by more than one basis point keeps deposits closed.
    await expect(
      quoteEarnDeposit(
        quoteClient({ ...unbacked, totalEarnShares: 2_000n, engineShares: 0n }),
        stack,
        10_000_000n,
      ),
    ).rejects.toThrow('without managed backing')
    // Dilution must stay within one basis point of every entry an inexact quote can mint, not only the
    // smallest: of the 99,990,000 to 99,990,099 receipt units this deposit can mint, the smallest loses
    // 9,999 against its 9,999 allowance, but the largest loses 10,000.
    const upshift = { ...stack, engineKind: 'upshift' } as const
    const nav = { vault: address, previewRedemption: [999_999n, 999_999n] }
    const supply = { ...unbacked, totalEarnShares: 10_000n, engineShares: 0n, ...nav }
    await expect(quoteEarnDeposit(quoteClient(supply), upshift, 99_990_000n)).rejects.toThrow(
      'without managed backing',
    )
    // Each entry is held to its own EarnShare and allowance: every one of the 100,000,000 to
    // 100,000,100 units this deposit can mint loses exactly its 10,000 allowance, so it restarts.
    expect(
      await quoteEarnDeposit(
        quoteClient({ ...supply, totalEarnShares: 10_001n }),
        upshift,
        100_000_000n,
      ),
    ).toBe(100_000_000n)
    // The same holds over a bracket of thousands of entries: each of the 2,499,760,000 to
    // 2,499,762,499 units loses exactly its allowance to 250,001 units of supply.
    expect(
      await quoteEarnDeposit(
        quoteClient({ ...supply, totalEarnShares: 250_001n }),
        upshift,
        2_499_760_000n,
      ),
    ).toBe(2_499_760_000n)
  })
})

function quoteClient(overrides: Record<string, unknown> = {}) {
  const values: Record<string, unknown> = {
    previewDeposit: 10_000_000n,
    totalEarnShares: 100_000_000n,
    totalAssets: 100_000_000n,
    engineShares: 100_000_000n,
    earnFees: address,
    engine: address,
    shareScale: 1_000_000n,
    earnShare: address,
    decimals: 6,
    previewAccruedFees: { totalFeeEarnShares: 10_000_000n },
    convertEngineSharesToEarnShares: 10_000_000n,
    ...overrides,
  }
  return {
    getBlockNumber: async () => 99n,
    readContract: async ({
      functionName,
      blockNumber,
      abi,
    }: {
      functionName: string
      blockNumber: bigint
      abi: readonly { type: string; name?: string | undefined }[]
    }) => {
      expect(abi.some((item) => item.type === 'function' && item.name === functionName)).toBe(true)
      expect(blockNumber).toBe(99n)
      if (!(functionName in values)) throw new Error(`Unexpected read: ${functionName}`)
      return values[functionName]
    },
  } as unknown as Parameters<typeof quoteEarnDeposit>[0]
}
