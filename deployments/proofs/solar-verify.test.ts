import { readFileSync } from 'node:fs'
import { describe, expect, test } from 'vitest'
import {
  baselinePath,
  compare,
  compareFingerprints,
  contractBaseline,
  functionResult,
  importClosure,
  importPaths,
  lockedCommit,
  normalizeMessage,
  obligations,
  parseRows,
  plan,
  readBaseline,
  remappings,
  resolveImport,
  results,
  root,
  slowContracts,
  settledChanges,
  specAnnotations,
  specContracts,
  staleness,
  verifierReport,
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
  obligations: {
    'C.a': ['postcondition not satisfied: y > 0'],
    'C.asm': [],
    'C.b': [],
    'C.hard': ['postcondition not satisfied: x == 1'],
    'C.slow': [],
  },
  specs: { C: ['@custom:invariant y > 0'], 'C.hard': ['@custom:ensures x == 1'] },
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
              obligations: { 'C.f': [] },
              specs: {},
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
      obligations: {},
      specs: {},
      verified: ['C.a', 'C.z'],
    })
  })

  test('records the obligations of functions with a result, and the specs, sorted', () => {
    const entry = contractBaseline(
      'src/C.sol',
      new Map([['C.a', verified]]),
      new Map([
        ['C.a', ['b', 'a']],
        ['C.gone', ['c']],
      ]),
      { 'C.a': ['@custom:ensures z', '@custom:assert y'], C: ['@custom:invariant x'] },
    )
    expect(entry.obligations).toEqual({ 'C.a': ['a', 'b'] })
    expect(Object.entries(entry.specs)).toEqual([
      ['C', ['@custom:invariant x']],
      ['C.a', ['@custom:assert y', '@custom:ensures z']],
    ])
  })
})

describe('obligations', () => {
  test('tells overloads apart and counts them', () => {
    const rows = parseRows(
      'JSON [{"file":"src/C.sol","fn":"C.f","status":"unknown","ms":1,"checks":1,"msgs":["3:assertion failed: x"]},' +
        '{"file":"src/C.sol","fn":"C.f","status":"verified","ms":0,"checks":0,"msgs":[]}]',
    )!
    expect(obligations(rows).get('C.f')).toEqual([
      'overload 1: assertion failed: x',
      'overloads: 2',
    ])
  })

  test("lists each function's distinct obligations without line numbers", () => {
    const rows = parseRows(
      'JSON [{"file":"src/C.sol","fn":"C.f","status":"unknown","ms":1,"checks":3,"msgs":[' +
        '"9:postcondition not satisfied: x > 0 (solver returned unknown (--dry-run))",' +
        '"4:contract invariant not preserved: y != 0 (solver returned unknown (--dry-run))",' +
        '"4:contract invariant not preserved: y != 0 (solver returned unknown (--dry-run))",' +
        '"12:assertion failed: z (solver returned unknown (--dry-run))"]},' +
        '{"file":"src/C.sol","fn":"C.g","status":"verified","ms":0,"checks":1,"msgs":[]}]',
    )!
    expect(Object.fromEntries(obligations(rows))).toEqual({
      'C.f': [
        'assertion failed: z',
        'contract invariant not preserved: y != 0',
        'postcondition not satisfied: x > 0',
      ],
      'C.g': [],
    })
  })
})

describe('specAnnotations', () => {
  const source = [
    '// SPDX-License-Identifier: MIT',
    'import { X } from "./X.sol"; // @custom:ensures not a spec',
    '/// @title C',
    '/// @custom:invariant total <= cap',
    '/// @custom:ghost uint256 paid',
    'contract C {',
    '    /// @custom:storage-location erc7201:c.main',
    '    struct Main { uint256 a; }',
    '    /// @custom:ensures result',
    '    ///     && paid == 0',
    '    /// @notice Not part of the tag.',
    '    function f(uint256 a) external returns (bool result) {',
    '        string memory s = "/// @custom:assert fake";',
    '        /// @custom:invariant i <= a',
    '        for (uint256 i; i < a; i++) {',
    '            /* @custom:assert not a doc comment */',
    '            /// @custom:assert   i < a',
    '        }',
    '        /// @custom:ghost paid = paid + a',
    '        result = true;',
    '    }',
    '    /// @custom:requires a > 0',
    '    function f() external {}',
    '    /// @custom:ensures x',
    '    function g() external view;',
    '    /** @custom:ensures y',
    '     *  && z */',
    '    constructor() {}',
    '    /// @custom:spec Helper.',
    '    uint256 public total;',
    '}',
    'library L {',
    '    /// @custom:assume ok',
    '    modifier m() { _; }',
    '}',
  ].join('\n')

  test('keys each annotation by the function holding or documenting it, else by contract', () => {
    expect(specAnnotations(source)).toEqual({
      C: ['@custom:ghost uint256 paid', '@custom:invariant total <= cap', '@custom:spec Helper.'],
      'C.constructor': ['@custom:ensures y && z'],
      // Two overloads of f, told apart by their position.
      'C.f': [
        'overload 1: @custom:assert i < a',
        'overload 1: @custom:ensures result && paid == 0',
        'overload 1: @custom:ghost paid = paid + a',
        'overload 1: @custom:invariant i <= a',
        'overload 2: @custom:requires a > 0',
      ],
      'C.g': ['@custom:ensures x'],
      'L.m': ['@custom:assume ok'],
    })
  })

  test('keeps repeated annotations, so deleting one of two shows', () => {
    const twice =
      'contract C {\n  function f() external {\n    /// @custom:assert x\n    /// @custom:assert x\n  }\n}'
    expect(specAnnotations(twice)).toEqual({ 'C.f': ['@custom:assert x', '@custom:assert x'] })
  })

  test("records a spec function's body, which changes with its code but not its comments", () => {
    const helper = (body: string) =>
      specAnnotations(
        `contract C {\n  /// @custom:spec Positive.\n  function _specOk(uint256 x) internal pure returns (bool) {\n${body}\n  }\n  function f() external {}\n}`,
      )['C._specOk']!
    const base = helper('    return x > 0;')
    expect(base).toEqual([
      '@custom:spec Positive.',
      expect.stringMatching(/^body sha256:[0-9a-f]{16}$/),
    ])
    expect(helper('    // keeps x positive\n    return   x > 0;')).toEqual(base)
    expect(helper('    return x >= 0;')).not.toEqual(base)
    // Only spec functions record a body.
    expect(
      specAnnotations(
        'contract C {\n  /// @custom:ensures x\n  function f() external { y = 1; }\n}',
      ),
    ).toEqual({
      'C.f': ['@custom:ensures x'],
    })
  })

  test('tells overloads apart, so moving an annotation between them shows', () => {
    const scan = (first: string, second: string) =>
      specAnnotations(
        `contract C {\n  ${first}\n  function f(uint256 a) external {}\n  ${second}\n  function f() external {}\n}`,
      )
    expect(scan('/// @custom:ensures x', '')).not.toEqual(scan('', '/// @custom:ensures x'))
  })

  test('reads block comments as the verifier does', () => {
    // Every leading asterisk is dropped, and a comment separates tokens.
    expect(
      specAnnotations(
        'contract C {\n  /**\n   ** @custom:assume ok\n   */\n  function/* c */deploy() external {}\n}',
      ),
    ).toEqual({ 'C.deploy': ['@custom:assume ok'] })
  })

  test('takes names Object.prototype also has', () => {
    expect(
      specAnnotations(
        'contract C {\n  /// @custom:ensures x\n  function toString() external {}\n}',
      ),
    ).toEqual({ 'C.toString': ['@custom:ensures x'] })
  })
})

describe('compareFingerprints', () => {
  const recorded = { obligations: contract.obligations, specs: contract.specs }

  test('passes when obligations and specs match', () => {
    expect(compareFingerprints(contract, recorded)).toEqual([])
  })

  test('names the function and each obligation or annotation removed or added', () => {
    const { 'C.hard': _, ...specs } = contract.specs
    expect(
      compareFingerprints(contract, {
        obligations: { ...contract.obligations, 'C.hard': [], 'C.b': ['assertion failed: w'] },
        specs,
      }),
    ).toEqual([
      'C.b: proof obligations differ from the baseline\n  + added: assertion failed: w',
      'C.hard: proof obligations differ from the baseline\n  - removed: postcondition not satisfied: x == 1',
      'C.hard: spec annotations differ from the baseline\n  - removed: @custom:ensures x == 1',
    ])
  })

  test('fails when a function appears or disappears, even without obligations', () => {
    const { 'C.b': _, ...rest } = contract.obligations
    expect(compareFingerprints(contract, { ...recorded, obligations: rest })).toEqual([
      'C.b: has obligations in the baseline, but the verifier no longer lists it',
    ])
    expect(
      compareFingerprints(contract, {
        ...recorded,
        obligations: { ...contract.obligations, 'C.new': [] },
      }),
    ).toEqual(['C.new: listed by the verifier, but has no obligations in the baseline'])
  })

  test('catches a contract invariant removed from every function', () => {
    expect(
      compareFingerprints(contract, {
        obligations: { ...contract.obligations, 'C.a': [] },
        specs: { ...contract.specs, C: [] },
      }),
    ).toEqual([
      'C.a: proof obligations differ from the baseline\n  - removed: postcondition not satisfied: y > 0',
      'C: spec annotations differ from the baseline\n  - removed: @custom:invariant y > 0',
    ])
  })

  test('compares only the selected functions', () => {
    expect(
      compareFingerprints(
        contract,
        { obligations: { 'C.a': contract.obligations['C.a']! }, specs: { C: contract.specs.C! } },
        ['C.a'],
      ),
    ).toEqual([])
  })

  test('compares annotations no listed function owns for a selected function', () => {
    // A modifier or the contract may hold annotations the selected proof uses.
    expect(
      compareFingerprints(
        contract,
        { ...recorded, specs: { ...contract.specs, 'C.nonReentrant': ['@custom:assume ok'] } },
        ['C.a'],
      ),
    ).toEqual([
      'C.nonReentrant: spec annotations differ from the baseline\n  + added: @custom:assume ok',
    ])
  })

  test('takes names Object.prototype also has', () => {
    expect(
      compareFingerprints(contract, {
        ...recorded,
        specs: { ...contract.specs, toString: ['@custom:ensures x'] },
      }),
    ).toEqual(['toString: spec annotations differ from the baseline\n  + added: @custom:ensures x'])
  })
})

describe('settledChanges', () => {
  const row = (fn: string, status: string, checks: number) => ({ checks, fn, msgs: [], status })

  test("fails a settled result that differs from the baseline's", () => {
    expect(
      settledChanges(contract, [
        row('C.a', 'unsupported', 0),
        row('C.b', 'verified', 0),
        row('C.hard', 'verified', 0),
        row('C.asm', 'unsupported', 0),
      ]),
    ).toEqual([
      'C.a: the dry run settles it as unsupported, but the baseline records verified',
      'C.hard: the dry run settles it as verified, but the baseline records unknown',
    ])
  })

  test('leaves what needs the solver, and functions outside the selection', () => {
    expect(
      settledChanges(contract, [row('C.a', 'unknown', 2), row('C.hard', 'unknown', 1)]),
    ).toEqual([])
    expect(settledChanges(contract, [row('C.a', 'unsupported', 0)], ['C.b'])).toEqual([])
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
    expect(select(['docs/audits.md', 'test/earn/core/EarnVault.t.sol'])).toEqual([])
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

  test("records each file's spec annotations as the source holds them", () => {
    for (const [name, { file, specs }] of Object.entries(baseline.contracts))
      expect(specs, name).toEqual(specAnnotations(readFileSync(`${root}/${file}`, 'utf8')))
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

  test('reports results without obligations, and obligations without results', () => {
    const entry: ContractBaseline = { ...contract, obligations: { 'C.a': [], 'C.extra': [] } }
    expect(
      staleness({ ...baseline, contracts: { C: entry } }, { C: 'src/C.sol' }, baseline.solar),
    ).toEqual([
      'C: no obligations recorded for C.b, C.hard, C.slow, C.asm',
      'C: obligations recorded for C.extra, which has no result',
    ])
  })
})

describe('verifierReport', () => {
  const file = 'src/C.sol'
  const row = {
    file,
    fn: 'C.f',
    sig: 'C.f()',
    decl: 'src/C.sol:2:3',
    status: 'verified',
    checks: 1,
    msgs: [],
  }
  const line = `JSON ${JSON.stringify([{ ...row, obligations: [] }])}\n`
  const summary = 'verification results:: 1 verified, 0 errors\n'
  const report = Buffer.from(line + summary)

  test('keeps split stdout JSON separate from diagnostics, even a second report', () => {
    const stdout = [report.subarray(0, 15), report.subarray(15)]
    expect(verifierReport(stdout, [Buffer.from('error: diagnostic\n'), report], 0, file)).toEqual([
      row,
    ])
  })

  test('refuses every proper prefix, invalid UTF-8, mixed, doubled or crashed reports', () => {
    for (let end = 0; end < report.length; ++end)
      expect(() => verifierReport([report.subarray(0, end)], [], 0, file)).toThrow()
    for (const text of [
      line + line + summary,
      line + summary + 'JSON [',
      line + summary.replace('1', '0'),
      line.slice(0, 20) + 'error: diagnostic\n' + line.slice(20) + summary,
      line.replace('verified', 'other') + summary,
    ])
      expect(() => verifierReport([Buffer.from(text)], [], 0, file)).toThrow()
    for (const code of [1, 2, 101, null])
      expect(() => verifierReport([report], [], code, file)).toThrow()
    expect(() => verifierReport([], [report], 0, file)).toThrow()
    expect(() => verifierReport([Buffer.from([255]), report], [], 0, file)).toThrow()
  })

  test('matches each overload to the dry run, not just the count', () => {
    const other = { ...row, decl: 'src/C.sol:3:3', sig: 'C.f(uint256)' }
    expect(() => verifierReport([report], [], 0, 'other.sol')).toThrow()
    expect(() => verifierReport([report], [], 0, file, [row, other])).toThrow()
    expect(() => verifierReport([report], [], 0, file, [other])).toThrow()
    expect(() => verifierReport([report], [], 0, file, [{ ...row, sig: other.sig }])).toThrow()
    const repeated = { ...row, obligations: [] }
    const duplicate = Buffer.from(
      `JSON ${JSON.stringify([repeated, repeated])}\n${summary.replace('1', '2')}`,
    )
    expect(() => verifierReport([duplicate], [], 0, file, [row, other])).toThrow()
  })
})

describe('functionResult', () => {
  const row = { checks: 1, fn: 'C.f', msgs: [], status: 'verified' }

  test("keeps a rejected report as that function's error", async () => {
    const error = new Error('verifier exited 101: panicked')
    expect(await functionResult('C.f', Promise.reject(error))).toEqual({
      checks: 0,
      messages: ['verifier exited 101: panicked'],
      status: 'error',
    })
  })

  test('never passes a report without the function', async () => {
    const report = Promise.resolve({ rows: [row], timedOut: false })
    expect((await functionResult('C.g', report)).status).toBe('error')
  })

  test('reads a verified row and a timeout', async () => {
    const run = (timedOut: boolean) => Promise.resolve({ rows: timedOut ? [] : [row], timedOut })
    expect((await functionResult('C.f', run(false))).status).toBe('verified')
    expect((await functionResult('C.f', run(true))).status).toBe('timeout')
  })
})
