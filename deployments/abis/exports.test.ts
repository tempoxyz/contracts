import { erc20Abi, erc4626Abi, toEventSelector, type Abi } from 'viem'
import { expect, test, vi } from 'vitest'
import * as generated from './generated.js'

test('public ABIs and event aliases follow a rebuild that renames event parameters', async () => {
  const standard = new Set(
    [...erc20Abi, ...erc4626Abi].filter((i) => i.type === 'event').map((i) => toEventSelector(i)),
  )
  const topics = new Set<string>()
  const refresh = (item: Abi[number]) => {
    if (item.type !== 'event' || standard.has(toEventSelector(item))) return item
    topics.add(toEventSelector(item))
    return { ...item, inputs: item.inputs.map((input, i) => ({ ...input, name: `rebuilt${i}` })) }
  }
  const rebuilt = Object.fromEntries(
    Object.entries(generated).map(([name, abi]) => [name, (abi as Abi).map(refresh)]),
  )

  vi.resetModules()
  vi.doMock('./generated.js', () => rebuilt)
  try {
    const published = await import('@tempoxyz/contracts/abis')
    for (const [name, abi] of Object.entries(rebuilt))
      expect(Reflect.get(published, name), name).toEqual(abi)
    // External ABIs can independently implement ERC-20 and ERC-4626 events.
    for (const [name, value] of Object.entries(published)) {
      for (const item of (Array.isArray(value) ? value : [value]) as Abi) {
        if (item.type !== 'event' || !topics.has(toEventSelector(item))) continue
        expect(
          item.inputs.map((input) => input.name),
          `${name}: ${item.name}`,
        ).toEqual(item.inputs.map((_, i) => `rebuilt${i}`))
      }
    }
  } finally {
    vi.doUnmock('./generated.js')
    vi.resetModules()
  }
})
