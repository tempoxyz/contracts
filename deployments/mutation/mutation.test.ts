import { readFileSync } from 'node:fs'
import { describe, expect, test } from 'vitest'
import {
  apply,
  compare,
  declaredFunctions,
  functions,
  globalInputs,
  mask,
  type Mutant,
  mutants,
  type Outcome,
  plan,
  readAccepted,
  select,
  stripMetadata,
  suites,
  survivorsPath,
  targets,
  updated,
} from './mutation.js'

const source = [
  'pragma solidity ^0.8.0;',
  '// contract Hidden { function no() {} }',
  'library Lib {',
  '    function down(uint256 a) internal pure returns (uint256) { return a; }',
  '    function downUp(uint256 a) internal pure returns (uint256) { return a; }',
  '}',
  'contract C {',
  '    error E();',
  '    function f(uint256 a, uint256 b) external returns (uint256) {',
  '        if (a < b) revert E(); // if (x) revert Y();',
  '        if (a == 1) {',
  '            revert E();',
  '        }',
  '        if (a == 2) revert E();',
  '        else a = 3;',
  '        require(a != b, E());',
  '        string memory s = "a < b && c";',
  '        uint256 x = Math.mulDiv(a, b, 7);',
  '        uint256 y = Math.mulDiv(a, b, 7, Math.Rounding.Ceil);',
  '        assembly { if lt(a, b) { revert(0, 0) } }',
  '        return Lib.downUp(x << 1) + y >> 2;',
  '    }',
  '    function _specOnly(uint256 a) internal pure returns (bool) { return a > 1; }',
  '    function g(bool p, bool q) external pure returns (bool) { return p && q || p; }',
  '}',
].join('\n')
const all = mutants('src/zone/C.sol', source, new Set(['down', 'downUp']))
const labels = all.map(({ function: fn, mutation }) => `${fn}: ${mutation}`)

describe('mask', () => {
  test('blanks comments and string contents, keeping offsets', () => {
    const masked = mask(source)
    expect(masked).toHaveLength(source.length)
    expect(masked).not.toContain('Hidden')
    expect(masked).toContain('"          "')
  })
})

describe('functions', () => {
  test('finds bodies in contracts and libraries, skipping comments', () => {
    expect(functions(source).map(({ name }) => name)).toEqual([
      'Lib.down',
      'Lib.downUp',
      'C.f',
      'C._specOnly',
      'C.g',
    ])
  })
})

describe('mutants', () => {
  test('deletes revert guards and requires, never one with an else', () => {
    expect(labels.filter((label) => label.includes('GDL'))).toEqual([
      'C.f: GDL: if (a < b) revert E();',
      'C.f: GDL: if (a == 1) { revert E(); }',
      'C.f: GDL: require(a != b, E());',
    ])
  })

  test('flips rounding, including a rounding-up helper and its twin', () => {
    expect(labels.filter((label) => label.includes('ROUND'))).toEqual([
      'C.f: ROUND floor -> ceil: uint256 x = Math.mulDiv(a, b, 7);',
      'C.f: ROUND ceil -> floor: uint256 y = Math.mulDiv(a, b, 7, Math.Rounding.Ceil);',
      'C.f: ROUND downUp -> down: return Lib.downUp(x << 1) + y >> 2;',
    ])
    const flipped = all.filter(({ operator }) => operator === 'ROUND').map((m) => apply(source, m))
    expect(flipped[0]).toContain('Math.mulDiv(a, b, 7, Math.Rounding.Ceil);\n        uint256 y')
    expect(flipped[1]).toContain('uint256 y = Math.mulDiv(a, b, 7);')
    expect(flipped[2]).toContain('return Lib.down(x << 1)')
  })

  test('replaces relational and logical operators outside strings, shifts and assembly', () => {
    const operators = all.filter(({ operator }) => operator === 'ROR' || operator === 'LCR')
    expect(operators.map(({ mutation }) => mutation.split(':')[0])).toEqual([
      'ROR < -> <=',
      'ROR == -> !=',
      'ROR == -> !=',
      'ROR != -> ==',
      'LCR && -> ||',
      'LCR || -> &&',
    ])
    expect(labels.some((label) => label.startsWith('C._specOnly'))).toBe(false)
  })

  test('keeps line count and numbers repeated labels', () => {
    const guard = all.find(({ mutation }) => mutation === 'GDL: if (a == 1) { revert E(); }')!
    expect(apply(source, guard).split('\n')).toHaveLength(source.split('\n').length)
    const repeated = mutants(
      'src/zone/D.sol',
      'contract D { function h(uint a) external { if (a < 1 && a < 1) {} } }',
    )
    expect(repeated.map(({ mutation }) => mutation)).toEqual([
      'ROR < -> <=: contract D { function h(uint a) external { if (a < 1 && a < 1) {} } }',
      'LCR && -> ||: contract D { function h(uint a) external { if (a < 1 && a < 1) {} } }',
      'ROR < -> <=: contract D { function h(uint a) external { if (a < 1 && a < 1) {} } } (#2)',
    ])
  })
})

describe('select', () => {
  test('keeps every mutant without a budget, and fills a budget by operator priority', () => {
    expect(select(all, 0, 1)).toHaveLength(all.length)
    const picked = select(all, 5, 1)
    expect(picked.filter(({ operator }) => operator === 'GDL')).toHaveLength(3)
    expect(picked.filter(({ operator }) => operator === 'ROUND')).toHaveLength(2)
    expect(select(all, 5, 1)).toEqual(picked)
    const seeds = new Set(
      [1, 2, 3, 4, 5, 6].map((seed) =>
        select(all, 5, seed)
          .map((m) => m.mutation)
          .join(),
      ),
    )
    expect(seeds.size).toBeGreaterThan(1)
  })
})

describe('plan', () => {
  const contracts = { A: 'src/earn/A.sol', B: 'src/zone/B.sol', S: 'src/spend/S.sol' }
  const files: Record<string, string> = {
    'src/earn/A.sol': 'contract A {}',
    'src/earn/Lib.sol': 'library L {}',
    'src/spend/S.sol': 'import "../zone/B.sol"; contract S {}',
    'src/zone/B.sol': 'import "../earn/Lib.sol"; contract B {}',
  }
  const run = (changed?: string[]) =>
    plan({ changed, contracts, remapped: [], source: (path) => files[path] })

  test('selects through imports and through the tests of importing domains', () => {
    expect(run(['src/earn/Lib.sol'])).toEqual(['B', 'S'])
    expect(run(['test/spend/X.t.sol'])).toEqual(['A', 'B', 'S'])
    expect(run(['test/earn/X.t.sol'])).toEqual(['A'])
    expect(run(['docs/README.md'])).toEqual([])
  })

  test('selects every contract for a global input or without a change list', () => {
    expect(run()).toEqual(['A', 'B', 'S'])
    for (const input of globalInputs)
      expect(run([input.endsWith('/') ? `${input}x.ts` : input])).toHaveLength(3)
  })
})

describe('compare and updated', () => {
  const [first, second, third] = all as [Mutant, Mutant, Mutant]
  const entry = (mutant: Mutant, reason = 'unreachable') => ({
    contract: mutant.contract,
    function: mutant.function,
    mutation: mutant.mutation,
    reason,
  })
  const outcomes = new Map<Mutant, Outcome>([
    [first, { status: 'survived' }],
    [second, { by: 'test', status: 'killed' }],
    [third, { status: 'survived' }],
  ])
  const gone = { contract: 'C', function: 'C.f', mutation: 'GDL: gone', reason: 'old' }
  const other = { contract: 'Z', function: 'Z.f', mutation: 'GDL: kept', reason: 'other' }
  const accepted = { contracts: ['C', 'Z'], survivors: [entry(first), entry(second), gone, other] }
  const run = { accepted, contracts: ['C'], generated: all, outcomes }

  test('fails on an unlisted survivor and warns on stale entries', () => {
    const { failures, warnings } = compare(run)
    expect(failures).toEqual([`new survivor: C.f (line ${third.line}): ${third.mutation}`])
    expect(warnings).toEqual([
      `C.f: ${second.mutation}: now killed; drop it`,
      'C.f: GDL: gone: no longer generated; drop it',
    ])
  })

  test('fails on a contract that was never seeded', () => {
    const unseeded = { ...run, accepted: { contracts: ['Z'], survivors: [other] } }
    expect(compare(unseeded).failures[0]).toBe(
      'C: not seeded; run pnpm mutation update --contract C',
    )
  })

  test('drops stale entries, adds survivors without a reason, and keeps the rest', () => {
    const next = updated(run, [])
    expect(next.survivors).toEqual(expect.arrayContaining([entry(first), entry(third, ''), other]))
    expect(next.survivors).toHaveLength(3)
    const none = { contracts: [], survivors: [] }
    expect(updated({ ...run, accepted: none }, []).survivors).toEqual([])
    expect(updated({ ...run, accepted: none }, ['C']).contracts).toEqual(['C'])
  })
})

describe('readAccepted', () => {
  const file = (reason: string, contracts = ['C']) =>
    JSON.stringify({
      contracts,
      survivors: [{ contract: 'C', function: 'C.f', mutation: 'GDL: x', reason }],
    })

  test('requires a reason for every entry, unless reading for an update', () => {
    expect(readAccepted(file('defensive')).survivors).toHaveLength(1)
    expect(() => readAccepted(file(' '))).toThrow(/needs a reason/)
    expect(readAccepted(file(''), { reasons: false }).survivors).toHaveLength(1)
    expect(() => readAccepted(file('defensive', []))).toThrow(/not in contracts/)
    expect(() => readAccepted(JSON.stringify({ contracts: [], survivors: [], extra: 1 }))).toThrow()
  })

  test('the committed file names only targets and mutants that are still generated', () => {
    const contracts = targets()
    const accepted = readAccepted()
    for (const name of accepted.contracts) expect(contracts[name], name).toBeDefined()
    const generated = new Set(
      accepted.contracts.flatMap((name) =>
        mutants(
          contracts[name]!,
          readFileSync(new URL(`../../${contracts[name]}`, import.meta.url), 'utf8'),
          declaredFunctions(),
        ).map((mutant) => `${mutant.function}\0${mutant.mutation}`),
      ),
    )
    for (const { function: fn, mutation } of accepted.survivors)
      expect(generated.has(`${fn}\0${mutation}`), `${fn}: ${mutation}`).toBe(true)
    expect(survivorsPath).toBe('test/mutation-survivors.json')
  })
})

describe('stripMetadata', () => {
  test('drops the CBOR tail its last two bytes measure', () => {
    expect(stripMetadata('0x6001a1626869' + '0004')).toBe('6001')
    expect(stripMetadata('0x')).toBe('')
  })
})

describe('suites', () => {
  test('run each domain and the domains that import it', () => {
    expect(Object.keys(suites).sort()).toEqual(['earn', 'spend', 'zone'])
    expect(suites.zone!.map(({ path }) => path)).toEqual(['test/zone/**', 'test/spend/**'])
  })
})
