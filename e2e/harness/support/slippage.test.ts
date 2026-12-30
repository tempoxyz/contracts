import { describe, expect, it } from 'vitest'
import { minimumPrivateOutput } from './slippage.js'

describe('minimum private output', () => {
  it('deducts the live fee before applying slippage and preserves the bounce reserve', () => {
    expect(minimumPrivateOutput(1_000_000n, 100_000n, 10_000n)).toBe(895_500n)
    expect(minimumPrivateOutput(1_000_000n, 100_000n, 900_000n)).toBe(900_000n)
  })
  it('does not prepare an impossible return or one with nothing to return', () => {
    expect(() => minimumPrivateOutput(10n, 10n, 0n)).toThrow('Portal fees')
    expect(() => minimumPrivateOutput(10n, 5n, 6n)).toThrow('Portal fees')
  })
})
