import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { dirname, join, normalize } from 'node:path'
import { fileURLToPath } from 'node:url'
import { toFunctionSelector, toFunctionSignature, type Abi } from 'viem'
import { describe, expect, test } from 'vitest'

import * as generated from './abis/generated.js'

/*
 * Repository boundaries that used to live only in the agent guides. Each test names the rule it
 * holds; a failure means the change crosses the boundary, not that the test needs widening.
 */

const root = fileURLToPath(new URL('../', import.meta.url))
const tracked = (...patterns: string[]) =>
  execFileSync('git', ['ls-files', '--', ...patterns], { cwd: root, encoding: 'utf8' })
    .split('\n')
    .filter(Boolean)
const read = (path: string) => readFileSync(join(root, path), 'utf8')

/** The source without comments, keeping strings and line breaks. */
function withoutComments(source: string) {
  return source.replace(/"(?:[^"\\\n]|\\.)*"|\/\/[^\n]*|\/\*[\s\S]*?\*\//g, (match) =>
    match.startsWith('"') ? match : match.replace(/[^\n]/g, ' '),
  )
}

const remappings = [...read('foundry.toml').matchAll(/^\s*"([^"=]+)=([^"]+)",?$/gm)].map(
  ([, from, to]) => [from!, to!] as const,
)

/** Every import of a Solidity file, resolved to a repository path. */
function imports(file: string) {
  return [...withoutComments(read(file)).matchAll(/\bimport\b[^;]*?"([^"]+)"/g)].map(([, path]) => {
    if (path!.startsWith('.')) return normalize(join(dirname(file), path!))
    const mapping = remappings.find(([from]) => path!.startsWith(from))
    return mapping ? mapping[1] + path!.slice(mapping[0].length) : path!
  })
}

const provider = (path: string) => /^src\/spend\/providers\/([^/]+)\//.exec(path)?.[1]

/** Why importing the target from the file crosses a domain boundary, if it does. */
function crossing(file: string, target: string): string | undefined {
  if (
    /^src\/(earn|interfaces\/earn)\//.test(file) &&
    /^src\/(zone|spend|interfaces\/(zone|spend))\//.test(target)
  )
    return 'Earn imports neither the Zone router nor card spend'
  if (
    /^src\/(zone|interfaces\/zone)\//.test(file) &&
    /^src\/(earn|spend|interfaces\/spend)\//.test(target)
  )
    return 'the Zone router imports only Earn interfaces'
  if (
    /^src\/(spend\/(?!providers\/)|interfaces\/spend\/)/.test(file) &&
    /^(src\/spend\/providers|vendor)\//.test(target)
  )
    return 'the card spend core names no provider'
  if (provider(file) && provider(target) && provider(file) !== provider(target))
    return 'one provider never imports another'
  if (/^src\/(earn|zone|interfaces)\//.test(file) && target.startsWith('vendor/'))
    return 'vendored provider code is reachable only from its provider'
  if (!file.startsWith('src/demo/') && target.startsWith('src/demo/'))
    return 'demo contracts are test scaffolding, never deployed'
  return undefined
}

describe('Solidity domain boundaries', () => {
  test('classifies crossings', () => {
    expect(crossing('src/earn/core/EarnVault.sol', 'src/zone/ZoneRouter.sol')).toBeDefined()
    expect(
      crossing('src/zone/ZoneRouter.sol', 'src/interfaces/earn/IEarnVault.sol'),
    ).toBeUndefined()
    expect(crossing('src/zone/ZoneRouter.sol', 'src/earn/core/EarnVault.sol')).toBeDefined()
    expect(
      crossing('src/spend/CardSpender.sol', 'src/spend/providers/rain/RainProvider.sol'),
    ).toBeDefined()
    expect(
      crossing('src/spend/providers/rain/X.sol', 'src/spend/providers/bridge/Y.sol'),
    ).toBeDefined()
    expect(crossing('src/spend/providers/bridge/X.sol', 'vendor/bridge/Y.sol')).toBeUndefined()
    expect(crossing('src/spend/CardSpender.sol', 'src/zone/ZoneRouter.sol')).toBeUndefined()
    expect(crossing('src/earn/core/EarnVault.sol', 'src/demo/DemoParPool.sol')).toBeDefined()
  })

  test('imports flow from spend to Zone to Earn, with providers kept apart', () => {
    const files = tracked('src/**.sol')
    expect(files.length).toBeGreaterThan(50)
    const problems = files.flatMap((file) =>
      imports(file).flatMap((target) => {
        const why = crossing(file, target)
        return why ? [file + ' imports ' + target + ': ' + why] : []
      }),
    )
    expect(problems).toEqual([])
  })
})

test('no contract names the Zone callback senderTag outside the external interface', () => {
  // Zones hide activity from outsiders: a contract that names the tag can emit or store it.
  const hits = tracked('src/**.sol', ':!src/interfaces/external/**').filter((file) =>
    /\bsenderTag\b/.test(withoutComments(read(file)).replace(/"(?:[^"\\\n]|\\.)*"/g, '""')),
  )
  expect(hits).toEqual([])
})

test('routers, spenders and card programs are immutable: no owner, setter, pause or upgrade', () => {
  const administrative =
    /^(owner|pendingOwner|transferOwnership|acceptOwnership|renounceOwnership|set[A-Z]\w*|pause|unpause|upgrade\w*|initialize|migrate\w*|grantRole|revokeRole)$/
  const immutable: Record<string, Abi> = {
    zoneRouterAbi: generated.zoneRouterAbi,
    zoneRouterFactoryAbi: generated.zoneRouterFactoryAbi,
    sendSpenderAbi: generated.sendSpenderAbi,
    earnRouterAbi: generated.earnRouterAbi,
    cardFactoryAbi: generated.cardFactoryAbi,
    cardSpenderAbi: generated.cardSpenderAbi,
    bridgeProviderAbi: generated.bridgeProviderAbi,
  }
  const found = Object.entries(immutable).flatMap(([name, abi]) =>
    abi.flatMap((item) =>
      item.type === 'function' && administrative.test(item.name) ? [name + '.' + item.name] : [],
    ),
  )
  expect(found).toEqual([])
})

test('the EarnVault proxy implementation has no upgrade entrypoint', () => {
  const names = (generated.earnVaultAbi as Abi).flatMap((item) =>
    item.type === 'function' ? [item.name] : [],
  )
  expect(names.filter((name) => /upgrade|proxiable/i.test(name))).toEqual([])
})

/**
 * Hand-written fragments of this repository's own ABIs, which drift from the build. The baseline
 * holds those that predate this check; remove an entry by importing the ABI from
 * '@tempoxyz/contracts/abis' instead. Generic ERC-20 and ownership reads are not ours alone.
 */
const handWrittenBaseline = new Set([
  'deployments/modules/zone-router/inspection.ts PROVIDER()',
  'deployments/modules/zone-router/inspection.ts ROUTER_FACTORY()',
  'deployments/modules/zone-router/inspection.ts convertVault()',
  'deployments/modules/zone-router/inspection.ts customerId()',
  'deployments/modules/zone-router/inspection.ts isDeployed(address)',
  'deployments/modules/zone-router/inspection.ts pool()',
  'deployments/modules/zone-router/seeds.ts convertAsset()',
  'deployments/modules/zone-router/seeds.ts parToken()',
  'e2e/spend/bridge/src/router.ts deposit(uint256,address,uint256)',
  'e2e/spend/bridge/src/router.ts fund(address,address,uint256)',
  'e2e/spend/bridge/src/run.ts deposit(uint256,address,uint256)',
  'e2e/spend/bridge/src/run.ts fund(address,address,uint256)',
  'e2e/spend/bridge/src/targets-provenance.ts CLONE()',
  'e2e/spend/bridge/src/targets-provenance.ts FACTORY()',
  'e2e/spend/bridge/src/targets-provenance.ts PAYOUT_TARGET()',
  'e2e/spend/bridge/src/targets-provenance.ts PROVIDER()',
  'e2e/spend/bridge/src/targets-provenance.ts ROUTER_FACTORY()',
  'e2e/spend/bridge/src/targets-provenance.ts SPENDER_ID()',
  'e2e/spend/bridge/src/targets-provenance.ts isDeployed(address)',
  'e2e/spend/bridge/src/targets-provenance.ts portal()',
  'e2e/spend/bridge/src/targets-provenance.ts predict(bytes32,address)',
  'e2e/spend/src/run.ts deposit(uint256,address,uint256)',
])

test('TypeScript imports this repository ABIs rather than hand-writing them', () => {
  const generic = new Set(
    [
      'owner()',
      'paused()',
      'treasury()',
      'transfer(address,uint256)',
      'approve(address,uint256)',
      'transferFrom(address,address,uint256)',
      'balanceOf(address)',
      'allowance(address,address)',
      'previewRedeem(uint256)',
      'previewWithdraw(uint256)',
    ].map((signature) => toFunctionSelector('function ' + signature)),
  )
  const ours = new Map<string, string>()
  for (const [name, abi] of Object.entries(generated)) {
    if (!Array.isArray(abi) || /Script|bridgeSpenderFactory/.test(name)) continue
    for (const item of abi as Abi)
      if (item.type === 'function' && !generic.has(toFunctionSelector(item)))
        ours.set(toFunctionSelector(item), toFunctionSignature(item))
  }
  const found = new Set<string>()
  for (const file of tracked('*.ts', ':!deployments/abis/**', ':!*.test.ts')) {
    for (const [, fragment] of read(file).matchAll(
      /['"\x60](function\s+\w+\s*\([^'"\x60]*?\)[^'"\x60]*)['"\x60]/g,
    )) {
      const signature = fragment!
        .replace(/\s+returns\s*\(.*\)$/, '')
        .replace(/\s+(external|public|view|pure|payable|nonpayable)\b/g, '')
      let selector: string
      try {
        selector = toFunctionSelector(signature)
      } catch {
        continue
      }
      const name = ours.get(selector)
      if (name) found.add(file + ' ' + name)
    }
  }
  expect([...found].filter((entry) => !handWrittenBaseline.has(entry)).sort()).toEqual([])
  expect([...handWrittenBaseline].filter((entry) => !found.has(entry)).sort()).toEqual([])
})

test('agent guidance is the one root AGENTS.md, kept short', () => {
  // An ablation found nested guides and a longer root changed no outcome or made agents worse:
  // put a rule in a test, or in the docs page that owns the behavior, instead.
  expect(tracked('AGENTS.md', '**/AGENTS.md', 'CLAUDE.md', '**/CLAUDE.md')).toEqual(['AGENTS.md'])
  expect(read('AGENTS.md').length).toBeLessThanOrEqual(2_500)
})

/**
 * Accepted mutation survivors per contract. Accepting a survivor instead of killing it with a test
 * is a review decision, so growing a count means editing this table; lower it when survivors die.
 */
const acceptedSurvivors: Record<string, number> = {
  CardSpender: 1,
  ERC4626Engine: 2,
  EarnFeeMath: 7,
  EarnFees: 23,
  EarnRewardsFactory: 2,
  EarnVault: 19,
  PropAMMEngine: 2,
  RainProvider: 3,
  SingleZoneEarnRouter: 6,
  SpenderTempoSpend: 4,
  UpshiftEngine: 3,
  VedaEngine: 6,
  VedaForwardingSolver: 3,
  ZoneRouter: 4,
}

test('accepted mutation survivors change only with this table', () => {
  const { survivors } = JSON.parse(read('test/mutation-survivors.json')) as {
    survivors: { contract: string }[]
  }
  const counts: Record<string, number> = {}
  for (const { contract } of survivors) counts[contract] = (counts[contract] ?? 0) + 1
  expect(counts).toEqual(acceptedSurvivors)
})
