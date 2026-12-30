import { spawn } from 'node:child_process'
import {
  appendFileSync,
  cpSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import { availableParallelism, tmpdir } from 'node:os'
import { posix } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'
import { array, decimalString, exactKeys, nonemptyString, object } from '../core/parse.js'
import {
  importClosure,
  parseRows,
  readBaseline,
  remappings,
  results as verifierResults,
} from '../proofs/solar-verify.js'

/**
 * Mutation testing of the contracts: each mutant (a deleted revert guard, a flipped rounding
 * direction, a replaced relational or logical operator) is compiled in a scratch copy of the
 * repository and killed when a Forge test of its domain fails or solar-verify finds a
 * counterexample in a function the proof baseline verifies. A surviving mutant must be listed, with
 * a reason, in the committed accepted-survivors file. `check` compares, `update` rewrites the
 * file, `plan` selects the contracts a change can affect, and `list` prints the mutants
 * (`pnpm mutation --help`).
 */

export const root = fileURLToPath(new URL('../../', import.meta.url))
export const survivorsPath = 'test/mutation-survivors.json'

/** Guard deletion, rounding flip, relational and logical operator replacement, in priority order. */
export const operators = ['GDL', 'ROUND', 'ROR', 'LCR'] as const
export type Operator = (typeof operators)[number]

/** A Forge test run: a profile and the test files it selects. */
export type Suite = { path: string; profile: 'default' | 'spend' }
/**
 * The tests that can kill a mutant of each domain: its own, then those of the domains that import
 * it (spend imports Zone and Earn, Zone and the endpoints import Earn, spend's rails import the endpoints).
 */
export const suites: Record<string, readonly Suite[]> = {
  earn: [
    { path: 'test/earn/**', profile: 'default' },
    { path: 'test/zone/**', profile: 'default' },
    { path: 'test/endpoints/**', profile: 'spend' },
    { path: 'test/spend/**', profile: 'spend' },
  ],
  endpoints: [
    { path: 'test/endpoints/**', profile: 'spend' },
    { path: 'test/spend/**', profile: 'spend' },
  ],
  spend: [{ path: 'test/spend/**', profile: 'spend' }],
  zone: [
    { path: 'test/zone/**', profile: 'default' },
    { path: 'test/spend/**', profile: 'spend' },
  ],
}
/**
 * Fuzz settings for mutant runs: a fixed seed keeps results comparable from run to run, and short
 * campaigns keep each mutant to seconds; the nightly deep fuzz job runs the long campaigns.
 */
export const fuzzEnvironment = {
  FOUNDRY_FUZZ_RUNS: '64',
  FOUNDRY_FUZZ_SEED: '1',
  FOUNDRY_INVARIANT_DEPTH: '32',
  FOUNDRY_INVARIANT_RUNS: '16',
}
/** Changes to these paths (exact, or a prefix ending in `/`) can change any result. */
export const globalInputs: readonly string[] = [
  '.github/actions/solar-verify/',
  '.github/actions/z3/',
  '.github/workflows/nightly.yml',
  'deployments/core/parse.ts',
  'deployments/mutation/',
  'deployments/proofs/',
  'foundry.lock',
  'foundry.toml',
  'scripts/solidity-deps.sh',
  'solar-releases.json',
  'solar-solc',
  'solar-verify.lock',
  'solar.lock',
  'test/solar-verify-baseline.json',
  survivorsPath,
]

/** One mutant: a replacement of `source.slice(start, end)` inside one function body. */
export type Mutant = {
  contract: string
  end: number
  /** `Contract.name`, as solar-verify names it. */
  function: string
  line: number
  /** The mutant's identity within its function: operator, edit and source line, never a number. */
  mutation: string
  operator: Operator
  replacement: string
  start: number
}
export type Outcome =
  /** The mutant does not compile. */
  | { status: 'invalid' }
  /** It compiles to the original bytecode. */
  | { status: 'equivalent' }
  | { by: string; status: 'killed' }
  | { status: 'survived' }
export type Survivor = { contract: string; function: string; mutation: string; reason: string }
/** The accepted-survivors file: the contracts every mutant has run for, and their survivors. */
export type Accepted = { contracts: string[]; survivors: Survivor[] }

const read = (path: string) => readFileSync(posix.join(root, path), 'utf8')
const collapse = (text: string) => text.replace(/\s+/g, ' ').trim()

/** The Solidity domain (`src/<domain>/`) of a source file, if it has suites. */
export function domain(file: string): string | undefined {
  const name = /^src\/([^/]+)\//.exec(file)?.[1]
  return name !== undefined && suites[name] ? name : undefined
}

/** Every contract source with a function body in the domains, apart from interfaces. */
export function targets(): Record<string, string> {
  const contracts: Record<string, string> = {}
  for (const name of Object.keys(suites).sort()) {
    const files = readdirSync(posix.join(root, 'src', name), { encoding: 'utf8', recursive: true })
      .filter((file) => file.endsWith('.sol'))
      .sort()
    for (const relative of files) {
      const file = `src/${name}/${relative}`
      if (functions(read(file)).length === 0) continue
      const contract = posix.basename(file, '.sol')
      if (contracts[contract]) throw new Error(`${contracts[contract]} and ${file} share a name`)
      contracts[contract] = file
    }
  }
  return contracts
}

/** The source with comments and string contents blanked, keeping every offset and newline. */
export function mask(source: string): string {
  const blank = (text: string) => text.replace(/[^\n]/g, ' ')
  let out = ''
  let index = 0
  while (index < source.length) {
    const opening = source.slice(index, index + 2)
    const quote = source[index]!
    if (opening === '//' || opening === '/*') {
      const close = opening === '//' ? source.indexOf('\n', index) : source.indexOf('*/', index + 2)
      const end = close < 0 ? source.length : opening === '//' ? close : close + 2
      out += blank(source.slice(index, end))
      index = end
    } else if (quote === '"' || quote === "'") {
      let end = index + 1
      while (end < source.length && source[end] !== quote && source[end] !== '\n')
        end += source[end] === '\\' ? 2 : 1
      out += quote + blank(source.slice(index + 1, end)) + (source[end] ?? '')
      index = end + 1
    } else out += source[index++]
  }
  return out
}

/** The offset of the bracket that closes the one at `open`, in masked source. */
export function matching(code: string, open: number): number {
  const closing = ({ '(': ')', '[': ']', '{': '}' } as Record<string, string>)[code[open]!]
  if (closing === undefined) throw new Error(`no bracket at offset ${open}`)
  let depth = 0
  for (let index = open; index < code.length; index++) {
    if (code[index] === code[open]) depth++
    else if (code[index] === closing && --depth === 0) return index
  }
  throw new Error(`unbalanced ${code[open]} at offset ${open}`)
}

/** A function, constructor, modifier, receive or fallback body: `[after {, at }]`. */
export type Func = { body: [number, number]; name: string }

/** Every function body in a source file's contracts and libraries, named `Contract.name`. */
export function functions(source: string): Func[] {
  const code = mask(source)
  const found: Func[] = []
  const container = /\b(?:abstract\s+contract|contract|library)\s+(\w+)[^{;]*\{/g
  for (const contract of code.matchAll(container)) {
    const open = contract.index + contract[0].length - 1
    const close = matching(code, open)
    const header = /\b(?:function\s+(\w+)|modifier\s+(\w+)|(constructor|receive|fallback))\s*\(/g
    header.lastIndex = open
    for (let match = header.exec(code); match && match.index < close; match = header.exec(code)) {
      let index = matching(code, match.index + match[0].length - 1) + 1
      // The header ends at its body, or at `;` for a declaration without one.
      while (index < close && code[index] !== '{' && code[index] !== ';')
        index = code[index] === '(' ? matching(code, index) + 1 : index + 1
      if (code[index] !== '{') continue
      const end = matching(code, index)
      const name = match[1] ?? match[2] ?? match[3]
      found.push({ body: [index + 1, end], name: `${contract[1]}.${name}` })
      header.lastIndex = end
    }
  }
  return found
}

const relational: Record<string, string> = {
  '!=': '==',
  '<': '<=',
  '<=': '<',
  '==': '!=',
  '>': '>=',
  '>=': '>',
}
const logical: Record<string, string> = { '&&': '||', '||': '&&' }
/** Operator tokens, longest first, so `<<=` is never read as `<`. */
const tokens = ['<<=', '>>=', '<<', '>>', '<=', '>=', '==', '!=', '=>', '&&', '||', '<', '>']

/** The argument spans `[start, end)` of the call whose `(` is at `open`. */
function callArguments(code: string, open: number): [number, number][] {
  const close = matching(code, open)
  const spans: [number, number][] = []
  let start = open + 1
  for (let index = open + 1; index < close; index++) {
    const char = code[index]!
    if (char === '(' || char === '[' || char === '{') index = matching(code, index)
    else if (char === ',') {
      spans.push([start, index])
      start = index + 1
    }
  }
  if (code.slice(start, close).trim() !== '') spans.push([start, close])
  return spans
}

/**
 * Every mutant of a source file. `declared` names the functions declared in `src/`, so a call
 * to a rounding-up helper (`xUp`) flips to its twin (`x`) and back. Assembly and spec-only
 * helpers (`_spec*`) are never mutated.
 */
export function mutants(
  file: string,
  source: string,
  declared: ReadonlySet<string> = new Set(),
): Mutant[] {
  const code = mask(source)
  const contract = posix.basename(file, '.sol')
  const lineAt = (offset: number) => source.slice(0, offset).split('\n').length
  const lineText = (offset: number) => {
    const start = code.lastIndexOf('\n', offset - 1) + 1
    const end = code.indexOf('\n', offset)
    return collapse(code.slice(start, end < 0 ? code.length : end))
  }
  const found: { label: string; mutant: Omit<Mutant, 'mutation'> }[] = []
  for (const { body, name } of functions(source)) {
    if (/\._spec/.test(name)) continue
    const [from, to] = body
    const region = code.slice(from, to)
    const assembly: [number, number][] = []
    for (const match of region.matchAll(/\bassembly\b[^{]*\{/g)) {
      const start = from + match.index
      assembly.push([start, matching(code, start + match[0].length - 1)])
    }
    const add = (
      operator: Operator,
      start: number,
      end: number,
      replacement: string,
      label: string,
    ) => {
      if (assembly.some(([lo, hi]) => start >= lo && start <= hi)) return
      const mutant = {
        contract,
        end,
        function: name,
        line: lineAt(start),
        operator,
        replacement,
        start,
      }
      found.push({ label, mutant })
    }

    // GDL: an `if` whose body only reverts, or a `require`, becomes an empty block.
    for (const match of region.matchAll(/\b(if|require)\s*\(/g)) {
      const start = from + match.index
      const close = matching(code, start + match[0].length - 1)
      let end: number
      if (match[1] === 'require') {
        end = code.indexOf(';', close)
        if (code.slice(close + 1, end).trim() !== '') continue
      } else {
        let next = close + 1
        while (/\s/.test(code[next]!)) next++
        if (/^revert\b/.test(code.slice(next, next + 7))) end = code.indexOf(';', next)
        else if (code[next] === '{') {
          end = matching(code, next)
          if (!/^revert\b[^;]*;$/.test(code.slice(next + 1, end).trim())) continue
        } else continue
        let after = end + 1
        while (/\s/.test(code[after] ?? '')) after++
        if (/^else\b/.test(code.slice(after, after + 5))) continue
      }
      const newlines = source.slice(start, end + 1).replace(/[^\n]/g, '')
      add('GDL', start, end + 1, `{}${newlines}`, `GDL: ${collapse(code.slice(start, end + 1))}`)
    }

    // ROUND: Math.mulDiv rounds the other way, and a rounding-up helper swaps with its twin.
    for (const match of region.matchAll(/\bMath\.mulDiv\s*\(/g)) {
      const start = from + match.index
      const args = callArguments(code, start + match[0].length - 1)
      const context = lineText(start)
      if (args.length === 4) {
        const last = collapse(code.slice(...args[3]!))
        if (last === 'Math.Rounding.Ceil')
          add('ROUND', args[2]![1], args[3]![1], '', `ROUND ceil -> floor: ${context}`)
        else if (last === 'Math.Rounding.Floor')
          add('ROUND', ...args[3]!, ' Math.Rounding.Ceil', `ROUND floor -> ceil: ${context}`)
      } else if (args.length === 3)
        add(
          'ROUND',
          args[2]![1],
          args[2]![1],
          ', Math.Rounding.Ceil',
          `ROUND floor -> ceil: ${context}`,
        )
    }
    for (const match of region.matchAll(/\b(\w+)\s*\(/g)) {
      const callee = match[1]!
      const start = from + match.index
      const twin = callee.endsWith('Up') ? callee.slice(0, -2) : `${callee}Up`
      if (!declared.has(callee) || !declared.has(twin)) continue
      if (/\bfunction\s+$/.test(code.slice(Math.max(0, start - 16), start))) continue
      add(
        'ROUND',
        start,
        start + callee.length,
        twin,
        `ROUND ${callee} -> ${twin}: ${lineText(start)}`,
      )
    }

    // ROR and LCR: relational and logical operators.
    for (let index = from; index < to; index++) {
      const token = tokens.find((candidate) => code.startsWith(candidate, index))
      if (token === undefined) continue
      const operator = relational[token] ? 'ROR' : logical[token] ? 'LCR' : undefined
      if (operator) {
        const replacement = relational[token] ?? logical[token]!
        const label = `${operator} ${token} -> ${replacement}: ${lineText(index)}`
        add(operator, index, index + token.length, replacement, label)
      }
      index += token.length - 1
    }
  }
  // Identical labels in one function are numbered in source order, so each identity is unique.
  found.sort((left, right) => left.mutant.start - right.mutant.start)
  const seen = new Map<string, number>()
  return found.map(({ label, mutant }) => {
    const id = `${mutant.function}\0${label}`
    const count = (seen.get(id) ?? 0) + 1
    seen.set(id, count)
    return { ...mutant, mutation: count === 1 ? label : `${label} (#${count})` }
  })
}

/** The source with one mutant applied. */
export function apply(source: string, mutant: Mutant): string {
  return source.slice(0, mutant.start) + mutant.replacement + source.slice(mutant.end)
}

/** Every function name declared in `src/`, for rounding-helper twins. */
export function declaredFunctions(): Set<string> {
  const names = new Set<string>()
  const files = readdirSync(posix.join(root, 'src'), { encoding: 'utf8', recursive: true })
  for (const file of files.filter((path) => path.endsWith('.sol')))
    for (const match of mask(read(`src/${file}`)).matchAll(/\bfunction\s+(\w+)/g))
      names.add(match[1]!)
  return names
}

/**
 * Up to `max` mutants (all when `max` is 0), in operator priority order; the operator that
 * overflows the budget is sampled with `seed`.
 */
export function select(all: readonly Mutant[], max: number, seed: bigint): Mutant[] {
  if (max === 0 || all.length <= max) return [...all]
  const mask64 = (1n << 64n) - 1n
  let state = seed & mask64
  const random = () => {
    state = (state * 6364136223846793005n + 1442695040888963407n) & mask64
    return Number(state >> 33n)
  }
  const picked: Mutant[] = []
  for (const operator of operators) {
    const group = all.filter((mutant) => mutant.operator === operator)
    const room = max - picked.length
    if (group.length <= room) {
      picked.push(...group)
      continue
    }
    for (let index = group.length - 1; index > 0; index--) {
      const other = random() % (index + 1)
      ;[group[index], group[other]] = [group[other]!, group[index]!]
    }
    picked.push(...group.slice(0, room))
    break
  }
  return picked.sort((left, right) => left.start - right.start)
}

/** Every Solidity file under a directory of the repository. */
function solidityFiles(dir: string): string[] {
  if (!existsSync(posix.join(root, dir))) return []
  return readdirSync(posix.join(root, dir), { encoding: 'utf8', recursive: true })
    .filter((file) => file.endsWith('.sol'))
    .map((file) => posix.join(dir, file))
}

/**
 * The contracts a change can affect: every contract for a change to a global input, otherwise those
 * whose import closure, suites, or the files outside `src/` their suites import (shared helpers and
 * mocks) hold a changed file. Without `changed`, every contract.
 */
export function plan(options: {
  changed?: readonly string[] | undefined
  contracts: Record<string, string>
  remapped: readonly string[]
  source?: (path: string) => string | undefined
  tests?: (dir: string) => string[]
}): string[] {
  const { changed, contracts, remapped, source, tests = solidityFiles } = options
  const names = Object.keys(contracts).sort()
  const global = (path: string) =>
    globalInputs.some((input) => (input.endsWith('/') ? path.startsWith(input) : path === input))
  if (changed === undefined || changed.some(global)) return names
  // A suite's own `src/` imports are left out: they would select every contract for any change.
  const helpers = new Map<string, Set<string>>()
  const suiteInputs = (dir: string) => {
    let found = helpers.get(dir)
    if (found === undefined) {
      found = new Set<string>()
      for (const file of tests(dir))
        for (const path of importClosure(file, remapped, source))
          if (!path.startsWith('src/')) found.add(path)
      helpers.set(dir, found)
    }
    return found
  }
  return names.filter((name) => {
    const file = contracts[name]!
    const dirs = (suites[domain(file) ?? ''] ?? []).map(({ path }) => path.replace(/\*\*$/, ''))
    const closure = importClosure(file, remapped, source)
    return changed.some(
      (path) =>
        closure.has(path) || dirs.some((dir) => path.startsWith(dir) || suiteInputs(dir).has(path)),
    )
  })
}

/** The committed accepted survivors; `update` leaves an empty reason for the author to fill in. */
export function readAccepted(text = read(survivorsPath), options = { reasons: true }): Accepted {
  const value = object(JSON.parse(text), 'survivors file')
  exactKeys(value, 'survivors file', ['contracts', 'survivors'])
  const contracts = array(value.contracts, 'contracts').map((name) =>
    nonemptyString(name, 'contracts'),
  )
  const survivors = array(value.survivors, 'survivors').map((raw, index) => {
    const where = `survivors[${index}]`
    const entry = object(raw, where)
    exactKeys(entry, where, ['contract', 'function', 'mutation', 'reason'])
    if (typeof entry.reason !== 'string') throw new Error(`${where}.reason must be a string`)
    if (options.reasons && entry.reason.trim() === '')
      throw new Error(
        `${where} (${String(entry.function)}: ${String(entry.mutation)}) needs a reason`,
      )
    const contract = nonemptyString(entry.contract, `${where}.contract`)
    if (!contracts.includes(contract)) throw new Error(`${where}: ${contract} is not in contracts`)
    return {
      contract,
      function: nonemptyString(entry.function, `${where}.function`),
      mutation: nonemptyString(entry.mutation, `${where}.mutation`),
      reason: entry.reason,
    }
  })
  return { contracts, survivors }
}

const identity = ({ contract, function: fn, mutation }: Omit<Survivor, 'reason'>) =>
  `${contract}\0${fn}\0${mutation}`

type Run = {
  accepted: Accepted
  /** The contracts this run mutated. */
  contracts: readonly string[]
  /** Every mutant of those contracts, sampled or not. */
  generated: readonly Mutant[]
  outcomes: ReadonlyMap<Mutant, Outcome>
}

/**
 * Compares one run with the accepted survivors. A survivor the file does not list is a failure; an
 * entry whose mutant ran and was killed, or that is no longer generated, is a warning, so the file
 * can be tightened. Entries for mutants this run did not sample stand.
 */
export function compare(run: Run): { failures: string[]; warnings: string[] } {
  const listed = new Set(run.accepted.survivors.map(identity))
  const exists = new Set(run.generated.map(identity))
  const ran = new Map([...run.outcomes].map(([mutant, outcome]) => [identity(mutant), outcome]))
  const failures = run.contracts
    .filter((name) => !run.accepted.contracts.includes(name))
    .map((name) => `${name}: not seeded; run pnpm mutation update --contract ${name}`)
  const warnings: string[] = []
  for (const [mutant, outcome] of run.outcomes)
    if (outcome.status === 'survived' && !listed.has(identity(mutant)))
      failures.push(`new survivor: ${mutant.function} (line ${mutant.line}): ${mutant.mutation}`)
  for (const entry of run.accepted.survivors) {
    if (!run.contracts.includes(entry.contract)) continue
    const label = `${entry.function}: ${entry.mutation}`
    const outcome = ran.get(identity(entry))
    if (!exists.has(identity(entry))) warnings.push(`${label}: no longer generated; drop it`)
    else if (outcome && outcome.status !== 'survived')
      warnings.push(`${label}: now ${outcome.status}; drop it`)
  }
  return { failures, warnings }
}

/**
 * The accepted survivors after a run: entries that are no longer generated or did not survive are
 * dropped, new survivors are added with an empty reason, and the rest stand. `complete` names the
 * contracts this run mutated every mutant of, which become seeded.
 */
export function updated(run: Run, complete: readonly string[]): Accepted {
  const exists = new Set(run.generated.map(identity))
  const ran = new Map([...run.outcomes].map(([mutant, outcome]) => [identity(mutant), outcome]))
  const contracts = [...new Set([...run.accepted.contracts, ...complete])].sort()
  const next = new Map<string, Survivor>()
  for (const entry of run.accepted.survivors) {
    const outcome = ran.get(identity(entry))
    const mutated = run.contracts.includes(entry.contract)
    if (mutated && (!exists.has(identity(entry)) || (outcome && outcome.status !== 'survived')))
      continue
    next.set(identity(entry), entry)
  }
  // A sampled run of a contract that is not seeded records nothing for it.
  for (const [mutant, outcome] of run.outcomes)
    if (outcome.status === 'survived' && contracts.includes(mutant.contract)) {
      const { contract, function: fn, mutation } = mutant
      if (!next.has(identity(mutant)))
        next.set(identity(mutant), { contract, function: fn, mutation, reason: '' })
    }
  const survivors = [...next.values()].sort((left, right) =>
    identity(left) < identity(right) ? -1 : 1,
  )
  return { contracts, survivors }
}

/**
 * Bytecode without its trailing CBOR metadata, which changes with any source edit, and with the
 * IPFS digest of every embedded one (a factory holds its child's creation code) zeroed.
 */
export function stripMetadata(bytecode: string): string {
  const hex = bytecode.replace(/^0x/, '').toLowerCase()
  const length = hex.length < 4 ? 0 : Number.parseInt(hex.slice(-4), 16) * 2 + 4
  const code = length > 0 && length <= hex.length ? hex.slice(0, -length) : hex
  return code.replace(/(a2646970667358221220)[0-9a-f]{64}/g, `$1${'0'.repeat(64)}`)
}

/** The bytecode compiled from `src/` in a Forge output directory, by artifact. */
function fingerprint(out: string): Map<string, string> {
  const codes = new Map<string, string>()
  for (const dir of readdirSync(out, { withFileTypes: true })) {
    if (!dir.isDirectory() || !dir.name.endsWith('.sol')) continue
    for (const file of readdirSync(posix.join(out, dir.name))) {
      const artifact = JSON.parse(readFileSync(posix.join(out, dir.name, file), 'utf8'))
      const sources = Object.keys(artifact.metadata?.settings?.compilationTarget ?? {})
      if (!sources.some((source) => source.startsWith('src/'))) continue
      const creation = stripMetadata(artifact.bytecode?.object ?? '')
      const runtime = stripMetadata(artifact.deployedBytecode?.object ?? '')
      codes.set(`${dir.name}/${file}`, `${creation}:${runtime}`)
    }
  }
  return codes
}

const same = (left: Map<string, string>, right: Map<string, string>) =>
  left.size === right.size && [...left].every(([name, code]) => right.get(name) === code)

/** Runs a command, killing its process group at the deadline. */
function run(
  command: string,
  args: readonly string[],
  options: { cwd: string; env?: Record<string, string>; timeoutMs: number },
) {
  return new Promise<{ code: number | null; output: string; timedOut: boolean }>(
    (resolve, reject) => {
      const child = spawn(command, args, {
        cwd: options.cwd,
        detached: true,
        env: { ...process.env, ...options.env },
        stdio: ['ignore', 'pipe', 'pipe'],
      })
      // Decoded once at the end, so a character split across chunks stays whole.
      const chunks: Buffer[] = []
      let timedOut = false
      child.stdout.on('data', (chunk: Buffer) => chunks.push(chunk))
      child.stderr.on('data', (chunk: Buffer) => chunks.push(chunk))
      const timer = setTimeout(() => {
        timedOut = true
        try {
          process.kill(-child.pid!, 'SIGKILL')
        } catch {
          // The group already exited.
        }
      }, options.timeoutMs)
      child.on('error', (error) => {
        clearTimeout(timer)
        reject(error)
      })
      child.on('close', (code) => {
        clearTimeout(timer)
        resolve({ code, output: Buffer.concat(chunks).toString('utf8'), timedOut })
      })
    },
  )
}

/** A scratch copy of the repository without Git data, packages, build output or local tools. */
function scratch(dir: string | undefined): string {
  const work = dir ?? mkdtempSync(posix.join(tmpdir(), 'contracts-mutation-'))
  const top = new Set(['out', 'cache', '.solar-verify'])
  cpSync(root, work, {
    filter: (path) => {
      const parts = posix.relative(root, path).split('/')
      return !parts.includes('.git') && !parts.includes('node_modules') && !top.has(parts[0]!)
    },
    recursive: true,
  })
  return work
}

type Verifier = {
  /** For each function, the functions the baseline verifies that can reach it. */
  affected: Map<string, string[]>
  binary: string
  functionTimeoutMs: number
  solverTimeoutMs: number
}

/** The proofs that cover each function of a contract, from solar-verify's own mutant listing. */
async function verifier(
  file: string,
  contract: string,
  binary: string,
  seconds: number,
): Promise<Verifier | undefined> {
  const baseline = readBaseline()
  const verified = new Set(baseline.contracts[contract]?.verified ?? [])
  if (verified.size === 0) return undefined
  const args = ['mutate', '--list', '--json', '--per-fn', '1000000', ...remappings(), file]
  const { output } = await run(binary, args, { cwd: root, timeoutMs: 600_000 })
  const line = output.split('\n').find((text) => text.startsWith('JSON '))
  if (line === undefined)
    throw new Error(`solar-verify mutate listed nothing for ${file}:\n${output}`)
  const affected = new Map<string, string[]>()
  for (const row of array(JSON.parse(line.slice(5)), 'mutants')) {
    const { affected: names, fn } = object(row, 'mutant')
    const covering = array(names, 'affected').map((name) => nonemptyString(name, 'affected'))
    affected.set(
      nonemptyString(fn, 'fn'),
      covering.filter((name) => verified.has(name)),
    )
  }
  return {
    affected,
    binary,
    functionTimeoutMs: seconds * 1000,
    solverTimeoutMs: Math.min(baseline.solverTimeoutMs, seconds * 1000),
  }
}

/** Builds and tests one mutant in the scratch copy, restoring the source afterwards. */
async function attempt(options: {
  file: string
  jobs: number
  mutant: Mutant
  original: Map<string, string>
  source: string
  verify: Verifier | undefined
  work: string
}): Promise<Outcome> {
  const { file, jobs, mutant, original, source, verify, work } = options
  const path = posix.join(work, file)
  writeFileSync(path, apply(source, mutant))
  try {
    const build = await run('forge', ['build', 'src', 'test'], { cwd: work, timeoutMs: 900_000 })
    if (build.code !== 0) return { status: 'invalid' }
    if (same(original, fingerprint(posix.join(work, 'out')))) return { status: 'equivalent' }
    for (const { path: tests, profile } of suites[domain(file)!]!) {
      const args = ['test', '--fail-fast', '--match-path', tests, '--no-match-path', 'test/*/gas/*']
      const env = { ...fuzzEnvironment, FOUNDRY_PROFILE: profile }
      const result = await run('forge', args, { cwd: work, env, timeoutMs: 1_200_000 })
      // A mutant that hangs its tests is detected too.
      if (result.timedOut) return { by: `${tests} (timeout)`, status: 'killed' }
      if (result.code !== 0) {
        const failed = /^\[FAIL[^\]]*\] (\w+)/m.exec(result.output)?.[1]
        return { by: failed ? `${tests}: ${failed}` : tests, status: 'killed' }
      }
    }
    // Only a counterexample in a function the baseline verifies kills a mutant; a timeout does not.
    const names = verify?.affected.get(mutant.function) ?? []
    let next = 0
    let by: string | undefined
    const worker = async () => {
      while (by === undefined && next < names.length) {
        const fn = names[next++]!
        const args = ['--json', '--timeout', String(verify!.solverTimeoutMs), '--only', fn]
        const { output, timedOut } = await run(verify!.binary, [...args, ...remappings(), file], {
          cwd: work,
          timeoutMs: verify!.functionTimeoutMs,
        })
        if (!timedOut && verifierResults(parseRows(output) ?? []).get(fn)?.status === 'failed')
          by ??= `solar-verify ${fn}`
      }
    }
    await Promise.all(Array.from({ length: Math.min(jobs, names.length) }, worker))
    return by === undefined ? { status: 'survived' } : { by, status: 'killed' }
  } finally {
    writeFileSync(path, source)
  }
}

const usage = `usage: pnpm mutation <command> [options]

  plan    [--changed-from <rev>]              print the contracts a change can affect (JSON)
  list    --contract <name>... [--ops <list>] [--max-mutants <n>] [--seed <n>]
  check   [--contract <name>]... [options]    compare survivors with ${survivorsPath}
  update  [--contract <name>]... [options]    rewrite ${survivorsPath} from this run

options:
  --ops <list>           operators, from GDL,ROUND,ROR,LCR (default: all)
  --max-mutants <n>      mutants per contract, sampled by --seed (default 0: all)
  --seed <n>             sampling seed (default 0)
  --no-verify            skip solar-verify on the mutants Forge tests miss
  --verify-seconds <n>   wall-clock limit per verified function (default 180)
  --jobs <n>             solar-verify processes at a time (default: all cores)
  --workdir <dir>        build in this copy and keep it (default: a temporary copy)

check and update run the binary SOLAR_VERIFY names (default: solar-verify on PATH), with z3 on
PATH (or SOLAR_VERIFY_Z3).`

async function main(argv: string[]) {
  const { positionals, values } = parseArgs({
    args: argv,
    allowPositionals: true,
    options: {
      'changed-from': { type: 'string' },
      contract: { multiple: true, type: 'string' },
      help: { type: 'boolean' },
      jobs: { type: 'string' },
      'max-mutants': { type: 'string' },
      'no-verify': { type: 'boolean' },
      ops: { type: 'string' },
      seed: { type: 'string' },
      'verify-seconds': { type: 'string' },
      workdir: { type: 'string' },
    },
  })
  const command = positionals[0]
  if (
    values.help ||
    !['check', 'list', 'plan', 'update'].includes(command ?? '') ||
    positionals[1]
  ) {
    console.log(usage)
    return values.help ? 0 : 2
  }
  const contracts = targets()
  const log = (line: string) => console.log(line)

  if (command === 'plan') {
    const from = values['changed-from']
    const diff = async (rev: string) => {
      const args = ['diff', '--name-only', '--no-renames', rev, 'HEAD']
      const { code, output } = await run('git', args, { cwd: root, timeoutMs: 60_000 })
      if (code !== 0) throw new Error(`git diff ${rev} HEAD failed:\n${output}`)
      return output.split('\n').filter((path) => path.length > 0)
    }
    const changed = from === undefined ? undefined : await diff(from)
    // Only seeded contracts: an unseeded one would fail on the survivors it already has.
    const seeded = existsSync(posix.join(root, survivorsPath))
      ? readAccepted(undefined, { reasons: false }).contracts
      : []
    const selected = plan({ changed, contracts, remapped: remappings() })
    const unseeded = selected.filter((name) => !seeded.includes(name))
    if (unseeded.length > 0)
      annotate('warning', `not seeded, so not selected: ${unseeded.join(', ')}`)
    log(JSON.stringify(selected.filter((name) => seeded.includes(name))))
    return 0
  }

  const named = values.contract ?? []
  for (const name of named)
    if (!contracts[name]) throw new Error(`${name} is not a mutation target`)
  if (command === 'list' && named.length === 0) throw new Error('list needs --contract')
  const selected = named.length > 0 ? [...new Set(named)] : Object.keys(contracts).sort()
  const ops = (values.ops ?? operators.join(',')).split(',')
  for (const op of ops)
    if (!(operators as readonly string[]).includes(op)) throw new Error(`unknown operator ${op}`)
  const decimal = (value: string | undefined, fallback: string, flag: string) =>
    BigInt(decimalString(value ?? fallback, flag))
  const count = (value: string | undefined, fallback: number, flag: string) => {
    const parsed = decimal(value, String(fallback), flag)
    if (parsed > BigInt(Number.MAX_SAFE_INTEGER)) throw new Error(`${flag} is too large`)
    return Number(parsed)
  }
  const max = count(values['max-mutants'], 0, '--max-mutants')
  const seed = decimal(values.seed, '0', '--seed')
  const jobs = Math.max(1, count(values.jobs, availableParallelism(), '--jobs'))
  const seconds = count(values['verify-seconds'], 180, '--verify-seconds')
  const declared = declaredFunctions()
  // Every operator's mutants are generated, so a run with fewer --ops leaves other entries alone.
  const generated = new Map(
    selected.map((name) => [name, mutants(contracts[name]!, read(contracts[name]!), declared)]),
  )
  const chosen = (name: string) =>
    select(
      generated.get(name)!.filter((mutant) => ops.includes(mutant.operator)),
      max,
      seed,
    )

  if (command === 'list') {
    for (const name of selected) {
      const picked = chosen(name)
      for (const mutant of picked) log(`${mutant.function} line ${mutant.line}: ${mutant.mutation}`)
      log(`${name}: ${picked.length} of ${generated.get(name)!.length} mutants`)
    }
    return 0
  }

  const empty: Accepted = { contracts: [], survivors: [] }
  const accepted = existsSync(posix.join(root, survivorsPath))
    ? readAccepted(undefined, { reasons: command === 'check' })
    : empty
  const unseeded = selected.filter((name) => !accepted.contracts.includes(name))
  if (command === 'check' && unseeded.length > 0)
    throw new Error(
      `not seeded: ${unseeded.join(', ')}; run pnpm mutation update --contract <name>`,
    )
  const work = scratch(values.workdir)
  const outcomes = new Map<Mutant, Outcome>()
  const summary = [
    '| Contract | Mutants | Killed | Survived | Equivalent | Invalid |',
    '| --- | --- | --- | --- | --- | --- |',
  ]
  try {
    // A forced build, so no copied or stale artifact stands in for a mutant's own build.
    log(`Building ${work}`)
    const build = await run('forge', ['build', '--force', 'src', 'test'], {
      cwd: work,
      timeoutMs: 1_800_000,
    })
    if (build.code !== 0)
      throw new Error(`the unmodified build failed:\n${build.output.slice(-4000)}`)
    const original = fingerprint(posix.join(work, 'out'))
    for (const name of selected) {
      const file = contracts[name]!
      const source = read(file)
      // Every suite must pass unmodified, or each mutant would look killed.
      for (const { path, profile } of suites[domain(file)!]!) {
        const args = ['test', '--match-path', path, '--no-match-path', 'test/*/gas/*']
        const env = { ...fuzzEnvironment, FOUNDRY_PROFILE: profile }
        const result = await run('forge', args, { cwd: work, env, timeoutMs: 1_800_000 })
        if (result.code !== 0)
          throw new Error(`${path} fails unmodified:\n${result.output.slice(-4000)}`)
      }
      const verify = values['no-verify']
        ? undefined
        : await verifier(file, name, process.env.SOLAR_VERIFY ?? 'solar-verify', seconds)
      const picked = chosen(name)
      log(
        `${name}: ${picked.length} of ${generated.get(name)!.length} mutants${verify ? ', with solar-verify' : ''}`,
      )
      const counts = { equivalent: 0, invalid: 0, killed: 0, survived: 0 }
      for (const mutant of picked) {
        const started = Date.now()
        const outcome = await attempt({ file, jobs, mutant, original, source, verify, work })
        outcomes.set(mutant, outcome)
        counts[outcome.status]++
        const by = outcome.status === 'killed' ? ` by ${outcome.by}` : ''
        const seconds = Math.round((Date.now() - started) / 1000)
        log(
          `${outcome.status.padEnd(10)} ${mutant.function} line ${mutant.line}: ${mutant.mutation}${by} (${seconds}s)`,
        )
      }
      const { equivalent, invalid, killed, survived } = counts
      summary.push(
        `| ${name} | ${picked.length} | ${killed} | ${survived} | ${equivalent} | ${invalid} |`,
      )
    }
  } finally {
    if (values.workdir === undefined) rmSync(work, { force: true, recursive: true })
  }

  const result = {
    accepted,
    contracts: selected,
    generated: [...generated.values()].flat(),
    outcomes,
  }
  log(summary.join('\n'))
  if (command === 'update') {
    // Merged into the file as it is now, so a concurrent update of other contracts keeps its own.
    const current = existsSync(posix.join(root, survivorsPath))
      ? readAccepted(undefined, { reasons: false })
      : empty
    const complete = selected.filter((name) => chosen(name).length === generated.get(name)!.length)
    const next = updated({ ...result, accepted: current }, complete)
    writeFileSync(posix.join(root, survivorsPath), `${JSON.stringify(next, null, 2)}\n`)
    const unexplained = next.survivors.filter(({ reason }) => reason.trim() === '').length
    log(
      `${survivorsPath}: ${next.survivors.length} survivors${unexplained ? `, ${unexplained} without a reason: write one for each` : ''}`,
    )
    return 0
  }
  const { failures, warnings } = compare(result)
  for (const warning of warnings) annotate('warning', warning)
  for (const failure of failures) annotate('error', failure)
  if (process.env.GITHUB_STEP_SUMMARY)
    appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${summary.join('\n')}\n`)
  if (failures.length > 0)
    log(
      `\nNew survivors: add a test that kills each, or accept it in ${survivorsPath} with a reason.`,
    )
  return failures.length > 0 ? 1 : 0
}

function annotate(level: 'error' | 'warning', message: string) {
  if (process.env.GITHUB_ACTIONS === 'true')
    console.log(`::${level} title=mutation::${message.replaceAll('\n', '%0A')}`)
  else console.log(`${level}: ${message}`)
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1])
  main(process.argv.slice(2)).then(
    (code) => (process.exitCode = code),
    (error: unknown) => {
      console.error(error instanceof Error ? error.message : error)
      process.exitCode = 1
    },
  )
