import { readFileSync } from 'node:fs'
import { describe, expect, test } from 'vitest'
import {
  baselinePath,
  compare,
  contractBaseline,
  importClosure,
  importPaths,
  lockedCommit,
  normalizeMessage,
  parseRows,
  plan,
  readBaseline,
  remappings,
  resolveImport,
  results,
  root,
  slowContracts,
  specContracts,
  staleness,
  type ContractBaseline,
  type Result,
} from './solar-verify.js'

const verified: Result = { checks: 2, messages: [], status: 'verified' }
const result = (status: Result['status'], ...messages: string[]): Result => ({
  checks: 0,
  messages,
  status,
})
const contract: ContractBaseline = {
  accepted: {
    'C.hard': { messages: ['postcondition not satisfied: x == 1'], status: 'unknown' },
    'C.slow': { messages: [], status: 'timeout' },
    'C.asm': { messages: ['assembly assignment to `p` of type Pair'], status: 'unsupported' },
  },
  file: 'src/C.sol',
  verified: ['C.a', 'C.b'],
}
const actual = (entries: Record<string, Result>) =>
  new Map<string, Result>(
    Object.entries({
      'C.a': verified,
      'C.asm': result('unsupported', 'assembly assignment to `p` of type Pair'),
      'C.b': verified,
      'C.hard': result('unknown', 'postcondition not satisfied: x == 1'),
      'C.slow': result('timeout'),
      ...entries,
    }),
  )

describe('compare', () => {
  test('passes when every result matches the baseline', () => {
    expect(compare(contract, actual({}))).toEqual({ failures: [], warnings: [] })
  })

  test('fails when a verified function no longer verifies or disappears', () => {
    const { failures } = compare(contract, actual({ 'C.a': result('timeout') }))
    expect(failures).toEqual(['C.a: verified in the baseline, now timeout'])
    const missing = actual({})
    missing.delete('C.b')
    expect(compare(contract, missing).failures).toEqual([
      'C.b: verified in the baseline, but the verifier no longer lists it',
    ])
  })

  test('fails on a failing obligation the baseline does not accept', () => {
    const { failures } = compare(
      contract,
      actual({ 'C.hard': result('unknown', 'postcondition not satisfied: x == 1', 'assert y') }),
    )
    expect(failures).toEqual([
      'C.hard: new non-verified result (baseline: unknown), now unknown\n  - assert y',
    ])
    // A counterexample is new even for an obligation the baseline lists as unknown.
    expect(
      compare(
        contract,
        actual({ 'C.hard': result('failed', 'postcondition not satisfied: x == 1') }),
      ).failures,
    ).toHaveLength(1)
  })

  test('fails on a new function that does not verify, and warns for one that does', () => {
    expect(compare(contract, actual({ 'C.new': result('failed', 'assert z') })).failures).toEqual([
      'C.new: not in the baseline, and failed\n  - assert z',
    ])
    expect(compare(contract, actual({ 'C.new': verified }))).toEqual({
      failures: [],
      warnings: ['C.new: verifies but is not in the baseline'],
    })
  })

  test('warns when a result improves, so the baseline can be tightened', () => {
    expect(compare(contract, actual({ 'C.hard': verified }))).toEqual({
      failures: [],
      warnings: ['C.hard: now verifies (baseline: unknown); tighten the baseline'],
    })
    const fewer = { ...contract, accepted: { 'C.hard': result('unknown', 'a', 'b') as never } }
    expect(compare(fewer, new Map([['C.hard', result('unknown', 'a')]])).warnings).toEqual([
      'C.hard: fewer failing obligations than the baseline; tighten the baseline',
    ])
  })

  test('accepts a timeout on either side of a non-verified result', () => {
    expect(compare(contract, actual({ 'C.hard': result('timeout') })).failures).toEqual([])
    expect(compare(contract, actual({ 'C.slow': result('unknown', 'assert w') })).failures).toEqual(
      [],
    )
  })

  test('fails on a counterexample, a refusal, or an error after a timeout in the baseline', () => {
    for (const status of ['failed', 'unsupported', 'error'] as const)
      expect(
        compare(contract, actual({ 'C.slow': result(status, 'assert w') })).failures,
        status,
      ).toEqual([expect.stringMatching(/^C\.slow: /)])
    expect(
      compare(contract, actual({ 'C.hard': result('error', 'no output') })).failures,
    ).toHaveLength(1)
  })

  test('compares only the selected functions', () => {
    const only = new Map([['C.a', verified]])
    expect(compare(contract, only, ['C.a'])).toEqual({ failures: [], warnings: [] })
  })
})

describe('verifier output', () => {
  test('drops line numbers and solver notes from messages', () => {
    expect(
      normalizeMessage('1210:precondition of `f` not satisfied: g(x) (solver returned unknown)'),
    ).toBe('precondition of `f` not satisfied: g(x)')
    expect(normalizeMessage('29:assembly access `$.slot` is not supported')).toBe(
      'assembly access `$.slot` is not supported',
    )
  })

  test('reads the JSON rows and keeps the worst result of overloads', () => {
    const output = [
      '✘ C.f (1 of 2 obligations failed)',
      'JSON [{"file":"src/C.sol","fn":"C.f","status":"verified","ms":1,"checks":2,"msgs":[]},' +
        '{"file":"src/C.sol","fn":"C.f","status":"unknown","ms":1,"checks":2,"msgs":["7:assert x (solver returned timeout)"]},' +
        '{"file":"src/C.sol","fn":"C.g","status":"weird","ms":1,"checks":0,"msgs":[]},' +
        '{"file":"src/C.sol","fn":"C.h","status":"unsupported","ms":1,"checks":9,"msgs":["3:the solver rejected a command of this encoding: the solver did not answer"]}]',
      'verification results:: 1 verified, 1 errors',
    ].join('\n')
    expect(Object.fromEntries(results(parseRows(output)!))).toEqual({
      'C.f': { checks: 4, messages: ['assert x'], status: 'unknown' },
      'C.g': { checks: 0, messages: [], status: 'error' },
      'C.h': { checks: 9, messages: [], status: 'timeout' },
    })
    expect(parseRows('error: could not start z3')).toBeUndefined()
    // A row without its obligation count could pass for a function with nothing to prove.
    expect(() => parseRows('JSON [{"fn":"C.f","status":"verified","msgs":[]}]')).toThrow('checks')
  })

  test('never records a verifier error', () => {
    expect(() =>
      contractBaseline('src/C.sol', new Map([['C.f', result('error', 'no output')]])),
    ).toThrow()
    expect(() =>
      readBaseline(
        JSON.stringify({
          contracts: {
            C: {
              accepted: { 'C.f': { messages: ['x'], status: 'error' } },
              file: 'src/C.sol',
              verified: [],
            },
          },
          functionTimeoutSeconds: 300,
          solar: 'a'.repeat(40),
          solverTimeoutMs: 120000,
        }),
      ),
    ).toThrow('accepted non-verified status')
  })

  test('writes baseline entries sorted, split into verified and accepted', () => {
    expect(
      contractBaseline(
        'src/C.sol',
        new Map([
          ['C.z', verified],
          ['C.b', result('unknown', 'assert x')],
          ['C.a', verified],
        ]),
      ),
    ).toEqual({
      accepted: { 'C.b': { messages: ['assert x'], status: 'unknown' } },
      file: 'src/C.sol',
      verified: ['C.a', 'C.z'],
    })
  })
})

describe('plan', () => {
  const sources: Record<string, string> = {
    'src/a/A.sol': 'import {B} from "../b/B.sol";\nimport "dep/D.sol";\n// import "./Ignored.sol";',
    'src/b/B.sol': 'import {\n  I\n} from "./I.sol";',
    'src/b/I.sol': '',
    'src/c/C.sol': '/* import "../b/B.sol"; */',
    'vendor/dep/D.sol': '',
  }
  const options = {
    contracts: { A: 'src/a/A.sol', C: 'src/c/C.sol', EarnFees: 'src/b/I.sol' },
    remapped: ['dep/=vendor/dep/', 'de/=nowhere/'],
    source: (path: string) => sources[path],
  }

  test('reads imports, skipping comments', () => {
    expect(importPaths(sources['src/a/A.sol']!)).toEqual(['../b/B.sol', 'dep/D.sol'])
    // Comments neither hide nor fake an import, and a path may hold comment markers.
    expect(
      importPaths(
        '/* a */ import "a.sol";\nimport "b//c.sol"; // import "d.sol";\n/* x\nimport "e.sol";\n*/import "f/*g.sol";',
      ),
    ).toEqual(['a.sol', 'b//c.sol', 'f/*g.sol'])
    expect(
      importPaths('pragma solidity 0.8.38; import"x.sol"; import {\n  A\n} from\n  "y.sol";'),
    ).toEqual(['x.sol', 'y.sol'])
    expect(importPaths('import * as X from "x.sol";\nimport "y.sol" as Y;')).toEqual([
      'x.sol',
      'y.sol',
    ])
    expect(resolveImport('src/a/A.sol', 'dep/D.sol', options.remapped)).toBe('vendor/dep/D.sol')
    expect([...importClosure('src/a/A.sol', options.remapped, options.source)].sort()).toEqual([
      'src/a/A.sol',
      'src/b/B.sol',
      'src/b/I.sol',
      'vendor/dep/D.sol',
    ])
  })

  test('selects the contracts whose import closure holds a changed file', () => {
    const select = (changed?: string[], includeSlow = false) =>
      plan({ ...options, changed, includeSlow })
    expect(select(['src/b/I.sol'])).toEqual(['A'])
    expect(select(['src/b/I.sol'], true)).toEqual(['A', 'EarnFees'])
    expect(select(['vendor/dep/D.sol', 'README.md'])).toEqual(['A'])
    expect(select(['src/c/C.sol'])).toEqual(['C'])
    expect(select(['docs/README.md', 'test/earn/core/EarnVault.t.sol'])).toEqual([])
  })

  test('selects every contract for a change to the verifier, its baseline, or the build', () => {
    for (const path of [
      'solar-verify.lock',
      baselinePath,
      'foundry.toml',
      'foundry.lock',
      'deployments/proofs/solar-verify.ts',
      '.github/actions/solar-verify/action.yml',
    ])
      expect(plan({ ...options, changed: [path], includeSlow: false })).toEqual(['A', 'C'])
    expect(plan({ ...options, includeSlow: false })).toEqual(['A', 'C'])
  })

  test("follows this repository's imports", () => {
    const contracts = specContracts()
    const remapped = remappings()
    const select = (path: string) =>
      plan({ changed: [path], contracts, includeSlow: false, remapped })
    expect(select('src/earn/core/EarnFeeMath.sol')).toEqual(
      expect.arrayContaining(['EarnFeeMath', 'EarnVault']),
    )
    expect(select('src/earn/core/EarnFeeMath.sol')).not.toContain('EarnFees')
    expect(select('src/spend/CardSpender.sol')).not.toContain('EarnVault')
    expect(select('src/interfaces/zone/ISpender.sol')).toEqual(
      expect.arrayContaining(['SendSpender', 'ZoneRouter']),
    )
  })
})

describe('committed baseline', () => {
  const baseline = readBaseline()

  test('covers every contract with specifications, at the pinned solar commit', () => {
    expect(staleness(baseline, specContracts(), lockedCommit())).toEqual([])
    for (const name of slowContracts) expect(baseline.contracts[name], name).toBeDefined()
  })

  test('lists each function once', () => {
    for (const [name, { accepted, verified }] of Object.entries(baseline.contracts)) {
      const functions = [...verified, ...Object.keys(accepted)]
      expect(new Set(functions).size, name).toBe(functions.length)
    }
  })

  test('is written as update writes it', () => {
    const text = readFileSync(`${root}/${baselinePath}`, 'utf8')
    expect(text).toBe(`${JSON.stringify(JSON.parse(text), null, 2)}\n`)
  })

  test('reports a stale baseline', () => {
    const contracts = { ...specContracts(), Added: 'src/Added.sol' }
    expect(staleness(baseline, contracts, 'a'.repeat(40))).toEqual([
      `the baseline was generated at solar ${baseline.solar}, not ${'a'.repeat(40)}`,
      'Added (src/Added.sol) has specifications but no baseline',
    ])
    expect(() => readBaseline('{"contracts":{},"solar":"x"}')).toThrow()
  })
})
