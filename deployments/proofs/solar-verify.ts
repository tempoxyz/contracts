import { spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { appendFileSync, existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { availableParallelism } from 'node:os'
import { posix } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'
import {
  array,
  exactKeys,
  nonemptyString,
  nonnegativeInteger,
  object,
  positiveInteger,
} from '../core/parse.js'

/**
 * The `solar-verify` regression guard: runs Solar's deductive verifier over every contract with
 * formal specifications, one function per process, and compares each function's result with the
 * committed baseline, so a proof that passes today keeps passing. `update` rewrites the baseline,
 * `check` compares with it, and `plan` selects the contracts a change can affect
 * (`pnpm solar-verify --help`).
 */

export const root = fileURLToPath(new URL('../../', import.meta.url))
/** The paradigmxyz/solar commit `solar-verify` is built from. */
export const lockPath = 'solar-verify.lock'
export const baselinePath = 'test/solar-verify-baseline.json'
/** Contracts whose proofs take too long for every pull request; the full check covers them. */
export const slowContracts: readonly string[] = ['EarnFees']
/** The solver timeout (per query) and the wall-clock limit (per function) a new baseline records. */
export const defaultSolverTimeoutMs = 120_000
export const defaultFunctionTimeoutSeconds = 300
/** `check` allows this multiple of the baseline's limit per function, so a slower machine stays green. */
export const checkHeadroom = 2
/** The commit a baseline names while an update after a pin bump is unfinished; never current. */
export const unfinished = '0'.repeat(40)
/**
 * Changes to these paths (exact, or as a prefix ending in `/`) can change any result, so `plan`
 * selects every contract for them.
 */
export const globalInputs: readonly string[] = [
  '.github/actions/solar-verify/',
  '.github/actions/z3/',
  '.github/workflows/solar-verify.yml',
  'deployments/proofs/',
  'foundry.lock',
  'foundry.toml',
  'scripts/solidity-deps.sh',
  baselinePath,
  lockPath,
]

export type Status = 'verified' | 'failed' | 'unknown' | 'unsupported' | 'timeout' | 'error'
/** What became of one function: its status and its failing obligations, without line numbers. */
export type Result = { checks: number; messages: string[]; status: Status }
/** An accepted non-verified result: the baseline tolerates it, and nothing new. */
export type Accepted = { messages: string[]; status: Exclude<Status, 'verified' | 'error'> }
/**
 * One contract's entry. `obligations` and `specs` fingerprint what each function is proved against,
 * so a spec that disappears changes the baseline even when the function still verifies.
 */
export type ContractBaseline = {
  accepted: Record<string, Accepted>
  file: string
  /** Each listed function's distinct proof obligations, as a dry run lists them, sorted. */
  obligations: Record<string, string[]>
  /** The file's spec annotations by function, and the contract's own under its name, sorted. */
  specs: Record<string, string[]>
  verified: string[]
}
export type Baseline = {
  contracts: Record<string, ContractBaseline>
  functionTimeoutSeconds: number
  solar: string
  solverTimeoutMs: number
}
/** What a contract's functions are proved against: obligations and spec annotations by name. */
export type Fingerprint = {
  obligations: Record<string, readonly string[]>
  specs: Record<string, readonly string[]>
}
/** Results so far, and every function the verifier lists with its obligations, by contract. */
type Found = Map<string, Map<string, Result>>
type Listed = Map<string, Map<string, string[]>>
/** One row of `solar-verify --json`. */
export type Row = { checks: number; fn: string; msgs: string[]; status: string }

/** Statuses from best to worst. */
const statuses: readonly Status[] = [
  'verified',
  'unknown',
  'timeout',
  'failed',
  'unsupported',
  'error',
]

const read = (path: string) => readFileSync(posix.join(root, path), 'utf8')

/** The pinned paradigmxyz/solar commit. */
export function lockedCommit(text = read(lockPath)): string {
  const commit = text.trim()
  if (!/^[0-9a-f]{40}$/.test(commit)) throw new Error(`${lockPath} must hold one 40-hex commit`)
  return commit
}

/** The default profile's remappings, which the verifier resolves imports with, as Forge does. */
export function remappings(foundryToml = read('foundry.toml')): string[] {
  const block = foundryToml.match(/^remappings\s*=\s*\[([^\]]*)\]/m)?.[1]
  if (block === undefined) throw new Error('foundry.toml declares no remappings')
  return [...block.matchAll(/"([^"]+)"/g)].map(([, remapping]) => remapping!)
}

/** Every Solidity file under `src/` carrying verifier specifications, by contract (file) name. */
export function specContracts(): Record<string, string> {
  const contracts: Record<string, string> = {}
  const files = readdirSync(posix.join(root, 'src'), { encoding: 'utf8', recursive: true })
    .filter((file) => file.endsWith('.sol'))
    .sort()
  for (const relative of files) {
    const file = `src/${relative}`
    // `@custom:storage-location` is ERC-7201 NatSpec, not a specification.
    if (!/@custom:(?!storage-location)[a-z]/.test(read(file))) continue
    const name = posix.basename(file, '.sol')
    if (contracts[name]) throw new Error(`${contracts[name]} and ${file} share a name`)
    contracts[name] = file
  }
  return contracts
}

/** The paths a Solidity source imports, as written. */
export function importPaths(source: string): string[] {
  // Splits the source into statements at semicolons outside comments and strings; comments become
  // spaces and strings stay whole, so neither hides nor fakes an import.
  const statements: string[] = []
  let code = ''
  let index = 0
  while (index < source.length) {
    const opening = source.slice(index, index + 2)
    const quote = source[index]!
    if (opening === '//' || opening === '/*') {
      const close = opening === '//' ? source.indexOf('\n', index) : source.indexOf('*/', index + 2)
      const end = close < 0 ? source.length : opening === '//' ? close : close + 2
      code += ' '
      index = end
    } else if (quote === '"' || quote === "'") {
      let end = index + 1
      while (end < source.length && source[end] !== quote && source[end] !== '\n')
        end += source[end] === '\\' ? 2 : 1
      code += source.slice(index, end + 1)
      index = end + 1
    } else if (quote === ';') {
      statements.push(code.trim())
      code = ''
      index++
    } else code += source[index++]
  }
  return statements.flatMap((statement) => {
    const path = /^import\b[^'"]*["']([^"']+)["']/.exec(statement)?.[1]
    return path === undefined ? [] : [path]
  })
}

/** An import as a repository path: relative to its file, else by the longest matching remapping. */
export function resolveImport(from: string, path: string, remapped: readonly string[]): string {
  if (path.startsWith('./') || path.startsWith('../'))
    return posix.normalize(posix.join(posix.dirname(from), path))
  const match = remapped
    .map((remapping) => remapping.split('='))
    .filter(([prefix]) => path.startsWith(prefix!))
    .sort(([left], [right]) => right!.length - left!.length)[0]
  return match ? posix.normalize(match[1]! + path.slice(match[0]!.length)) : path
}

/** A file and every file it imports, transitively; a missing file (uninstalled `lib/`) ends a branch. */
export function importClosure(
  file: string,
  remapped: readonly string[],
  source: (path: string) => string | undefined = (path) =>
    existsSync(posix.join(root, path)) ? read(path) : undefined,
): Set<string> {
  const seen = new Set<string>()
  const visit = (path: string) => {
    if (seen.has(path)) return
    seen.add(path)
    const text = source(path)
    if (text === undefined) return
    for (const imported of importPaths(text)) visit(resolveImport(path, imported, remapped))
  }
  visit(file)
  return seen
}

/**
 * The contracts a change can affect: every contract for a change to a global input, otherwise those
 * whose import closure holds a changed file. Without `changed`, every contract.
 */
export function plan(options: {
  changed?: readonly string[] | undefined
  contracts: Record<string, string>
  includeSlow: boolean
  remapped: readonly string[]
  source?: (path: string) => string | undefined
}): string[] {
  const { changed, contracts, includeSlow, remapped, source } = options
  const names = Object.keys(contracts)
    .filter((name) => includeSlow || !slowContracts.includes(name))
    .sort()
  const global = (path: string) =>
    globalInputs.some((input) => (input.endsWith('/') ? path.startsWith(input) : path === input))
  if (changed === undefined || changed.some(global)) return names
  return names.filter((name) => {
    const closure = importClosure(contracts[name]!, remapped, source)
    return changed.some((path) => closure.has(path))
  })
}

/** A failing obligation without its line number or solver note, so unrelated edits keep it stable. */
export function normalizeMessage(message: string): string {
  return message
    .replace(/^\d+:/, '')
    .replace(/ \(solver returned .*\)$/, '')
    .trim()
}

/** The rows of the `JSON [...]` line `solar-verify --json` prints, if it printed one. */
export function parseRows(output: string): Row[] | undefined {
  return readRows(output, false)
}

type ReportRow = Row & { decl: string; file: string; sig: string }

function readRows(output: string, strict: true): ReportRow[] | undefined
function readRows(output: string, strict: false): Row[] | undefined
function readRows(output: string, strict: boolean): Row[] | undefined {
  const lines = output.split('\n').filter((text) => text.startsWith('JSON '))
  if (lines.length > 1) throw new Error('multiple verifier JSON reports')
  const line = lines[0]
  if (line === undefined) return undefined
  return array(JSON.parse(line.slice(5)), 'rows').map((value, index) => {
    const row = object(value, `rows[${index}]`)
    const parsed = {
      checks: nonnegativeInteger(row.checks, `rows[${index}].checks`),
      fn: nonemptyString(row.fn, `rows[${index}].fn`),
      msgs: array(row.msgs, `rows[${index}].msgs`).map((msg) =>
        nonemptyString(msg, `rows[${index}].msgs`),
      ),
      status: nonemptyString(row.status, `rows[${index}].status`),
    }
    if (!strict) return parsed
    const decl = nonemptyString(row.decl, `rows[${index}].decl`)
    const file = nonemptyString(row.file, `rows[${index}].file`)
    const sig = nonemptyString(row.sig, `rows[${index}].sig`)
    if (
      !sig.startsWith(parsed.fn + '(') ||
      !['verified', 'failed', 'unknown', 'unsupported'].includes(parsed.status) ||
      (parsed.status === 'verified') !== (parsed.msgs.length === 0) ||
      array(row.obligations, `rows[${index}].obligations`).length !== parsed.msgs.length
    )
      throw new Error(`inconsistent verifier row ${index}`)
    return { ...parsed, decl, file, sig }
  })
}

/**
 * Each function's result; overloads share a name, so a name keeps the worst of its rows. A solver
 * that does not answer in time is reported as an unsupported encoding; that is a timeout here.
 */
export function results(rows: readonly Row[]): Map<string, Result> {
  const merged = new Map<string, Result>()
  for (const row of rows) {
    const silent =
      row.msgs.length > 0 && row.msgs.every((msg) => msg.endsWith(': the solver did not answer'))
    const status = silent
      ? 'timeout'
      : (statuses as readonly string[]).includes(row.status)
        ? (row.status as Status)
        : 'error'
    const previous = merged.get(row.fn)
    const worst =
      previous && statuses.indexOf(previous.status) > statuses.indexOf(status)
        ? previous.status
        : status
    const messages = new Set([
      ...(previous?.messages ?? []),
      ...(silent ? [] : row.msgs.map(normalizeMessage)),
    ])
    const checks = (previous?.checks ?? 0) + row.checks
    merged.set(row.fn, { checks, messages: [...messages].sort(), status: worst })
  }
  return merged
}

/**
 * Compares one contract's results with its baseline. A function the baseline lists as verified that
 * no longer verifies, or a non-verified result the baseline does not accept, is a failure; a result
 * better than the baseline is a warning, so the baseline can be tightened.
 */
export function compare(
  baseline: ContractBaseline | undefined,
  actual: ReadonlyMap<string, Result>,
  functions?: readonly string[],
): { failures: string[]; warnings: string[] } {
  const failures: string[] = []
  const warnings: string[] = []
  const describe = ({ messages, status }: Omit<Result, 'checks'>) =>
    [status, ...messages.map((message) => `  - ${message}`)].join('\n')
  const inScope = (fn: string) => functions === undefined || functions.includes(fn)
  for (const fn of baseline?.verified ?? []) {
    if (!inScope(fn)) continue
    const result = actual.get(fn)
    if (!result)
      failures.push(`${fn}: verified in the baseline, but the verifier no longer lists it`)
    else if (result.status !== 'verified')
      failures.push(`${fn}: verified in the baseline, now ${describe(result)}`)
  }
  for (const [fn, accepted] of Object.entries(baseline?.accepted ?? {})) {
    if (!inScope(fn)) continue
    const result = actual.get(fn)
    if (!result) warnings.push(`${fn}: no longer listed by the verifier; drop it from the baseline`)
    else if (result.status === 'verified')
      warnings.push(`${fn}: now verifies (baseline: ${accepted.status}); tighten the baseline`)
    else if (result.status === 'error')
      failures.push(
        `${fn}: the verifier gave no result (baseline: ${accepted.status}), ${describe(result)}`,
      )
    // A timeout says nothing about which obligations fail, so a timeout now is accepted, and after a
    // timeout in the baseline only a solver's unknown is; a counterexample or refusal is new.
    else if (result.status === 'timeout') continue
    else if (accepted.status === 'timeout') {
      if (result.status !== 'unknown')
        failures.push(`${fn}: new non-verified result (baseline: timeout), now ${describe(result)}`)
    } else {
      const fresh = result.messages.filter((message) => !accepted.messages.includes(message))
      if (fresh.length > 0 || (result.status === 'failed' && accepted.status !== 'failed'))
        failures.push(
          `${fn}: new non-verified result (baseline: ${accepted.status}), now ${describe({
            messages: fresh.length > 0 ? fresh : result.messages,
            status: result.status,
          })}`,
        )
      else if (result.messages.length < accepted.messages.length)
        warnings.push(`${fn}: fewer failing obligations than the baseline; tighten the baseline`)
    }
  }
  const listed = new Set([...(baseline?.verified ?? []), ...Object.keys(baseline?.accepted ?? {})])
  for (const [fn, result] of actual) {
    if (listed.has(fn) || !inScope(fn)) continue
    if (result.status === 'verified') warnings.push(`${fn}: verifies but is not in the baseline`)
    else failures.push(`${fn}: not in the baseline, and ${describe(result)}`)
  }
  return { failures, warnings }
}

/**
 * Each function's distinct obligations from a dry run, without line numbers. Overloads share a name,
 * so an overloaded name records how many it has and each obligation's overload, in source order.
 */
export function obligations(rows: readonly Row[]): Map<string, string[]> {
  const byName = new Map<string, Row[]>()
  for (const row of rows) byName.set(row.fn, [...(byName.get(row.fn) ?? []), row])
  return new Map(
    [...byName].map(([fn, overloads]) => {
      const lines = new Set<string>()
      overloads.forEach((row, index) => {
        for (const message of row.msgs)
          lines.add(
            overloads.length > 1
              ? `overload ${index + 1}: ${normalizeMessage(message)}`
              : normalizeMessage(message),
          )
      })
      if (overloads.length > 1) lines.add(`overloads: ${overloads.length}`)
      return [fn, [...lines].sort()]
    }),
  )
}

/**
 * A source's spec annotations (`@custom:` tags other than ERC-7201's), keyed by the function that
 * holds or documents them (`Contract.fn`), else by the contract. A tag runs on over the doc lines
 * after it until the next tag, as the verifier reads NatSpec, and its text is whitespace-collapsed.
 * This covers what produces no obligation of its own: ghost updates, assumptions, lemma uses. A
 * `@custom:spec` function's body defines what the specs calling it mean, so its code's hash is
 * recorded beside its tags. An overloaded name's entries carry the overload's position.
 */
export function specAnnotations(source: string): Record<string, string[]> {
  type Scope = { code: string; kind: 'block' | 'contract' | 'function'; name: string }
  type Tag = { overload: number; text: string }
  const found = new Map<string, Tag[]>()
  const overloads = new Map<string, number>()
  const scopes: Scope[] = []
  let pending: Tag[] = []
  let statement = ''
  // The tag a following doc line continues, until code, another comment, or another tag.
  let tag: Tag | undefined
  const innermost = (kind: Scope['kind']) => {
    for (let index = scopes.length - 1; index >= 0; index--)
      if (scopes[index]!.kind === kind) return scopes[index]!
    return undefined
  }
  const add = (name: string, tags: readonly Tag[]) => {
    const list = found.get(name)
    if (list) list.push(...tags)
    else if (tags.length > 0) found.set(name, [...tags])
  }
  // Files the annotations before a declaration under it; a function's carry its position among
  // its name's declarations, from 1.
  const flush = (name: string, isFunction: boolean) => {
    const overload = isFunction ? (overloads.get(name) ?? 0) + 1 : 0
    if (isFunction) overloads.set(name, overload)
    for (const pendingTag of pending) pendingTag.overload = overload
    add(name, pending)
    pending = []
  }
  const comment = (line: string) => {
    // The verifier drops leading asterisks from every line of a tag (`trim_start_matches('*')`).
    const text = line.trim().replace(/^\*+/, '').trim()
    if (/^@custom:(?!storage-location\b)/.test(text)) {
      const fn = innermost('function')
      tag = { overload: fn ? overloads.get(fn.name)! : 0, text }
      if (fn) add(fn.name, [tag])
      else pending.push(tag)
    } else if (text.startsWith('@')) tag = undefined
    else if (tag && text !== '') tag.text += ` ${text}`
  }
  const declaration = (code: string) => {
    const contract = /^(?:abstract\s+)?(?:contract|library|interface)\s+(\w+)/.exec(code.trim())
    if (contract) return { kind: 'contract' as const, name: contract[1]! }
    const fn = /^(?:function\s+(\w+)|modifier\s+(\w+)|(constructor|fallback|receive)\b)/.exec(
      code.trim(),
    )
    if (!fn) return undefined
    const name = fn[1] ?? fn[2] ?? fn[3]!
    const owner = innermost('contract')?.name
    return { kind: 'function' as const, name: owner === undefined ? name : `${owner}.${name}` }
  }
  // Code inside a function body, for the hash of a `@custom:spec` function's.
  const code = (text: string) => {
    const fn = innermost('function')
    if (fn) fn.code += text
  }
  let index = 0
  while (index < source.length) {
    const opening = source.slice(index, index + 2)
    const char = source[index]!
    if (opening === '//') {
      const close = source.indexOf('\n', index)
      const end = close < 0 ? source.length : close
      const body = source.slice(index + 2, end)
      if (body.startsWith('/') && !body.startsWith('//')) comment(body.slice(1))
      else tag = undefined
      // A comment separates tokens, as a space does.
      statement += ' '
      code(' ')
      index = end
    } else if (opening === '/*') {
      const close = source.indexOf('*/', index + 2)
      const body = source.slice(index + 2, close < 0 ? source.length : close)
      tag = undefined
      if (body.startsWith('*') && !body.startsWith('**'))
        for (const line of body.slice(1).split('\n')) comment(line)
      tag = undefined
      statement += ' '
      code(' ')
      index = close < 0 ? source.length : close + 2
    } else if (char === '"' || char === "'") {
      let end = index + 1
      while (end < source.length && source[end] !== char && source[end] !== '\n')
        end += source[end] === '\\' ? 2 : 1
      statement += source.slice(index, end + 1)
      code(source.slice(index, end + 1))
      tag = undefined
      index = end + 1
    } else if (char === '{' || char === ';' || char === '}') {
      code(char)
      // Annotations outside a function body document the declaration they precede: a function's go
      // to it, any other's (state, ghosts, types) to its contract.
      if (innermost('function') === undefined) {
        const declared = char === '}' ? undefined : declaration(statement)
        if (char === '{' && declared) {
          scopes.push({ ...declared, code: '' })
          flush(declared.name, declared.kind === 'function')
        } else {
          const closing = char === '}' ? scopes.pop() : undefined
          if (declared?.kind === 'function') flush(declared.name, true)
          else if (closing?.kind === 'contract') flush(closing.name, false)
          else {
            const owner = innermost('contract')?.name
            if (owner !== undefined) flush(owner, false)
          }
          if (char === '{') scopes.push({ code: '', kind: 'block', name: '' })
        }
      } else if (char === '{') scopes.push({ code: '', kind: 'block', name: '' })
      else if (char === '}') {
        const closing = scopes.pop()!
        const overload = overloads.get(closing.name)
        const tags = found.get(closing.name) ?? []
        const isSpec = (tag: Tag) => tag.overload === overload && /^@custom:spec\b/.test(tag.text)
        if (closing.kind === 'function' && tags.some(isSpec)) {
          const body = closing.code.replace(/\s+/g, ' ').trim()
          const hash = createHash('sha256').update(body).digest('hex').slice(0, 16)
          add(closing.name, [{ overload: overload!, text: `body sha256:${hash}` }])
        }
      }
      statement = ''
      tag = undefined
      index++
    } else {
      if (!/\s/.test(char)) tag = undefined
      statement += char
      code(char)
      index++
    }
  }
  flush('', false)
  return Object.fromEntries(
    [...found]
      .sort(([left], [right]) => (left < right ? -1 : 1))
      .map(([name, tags]) => {
        const overloaded = (overloads.get(name) ?? 0) > 1
        const line = ({ overload, text }: Tag) => {
          const collapsed = text.replace(/\s+/g, ' ')
          return overloaded ? `overload ${overload}: ${collapsed}` : collapsed
        }
        return [name, tags.map(line).sort()]
      }),
  )
}

/**
 * Compares one contract's obligations and spec annotations with its baseline. Any difference fails,
 * naming the function and each line removed or added, so a spec cannot weaken without a reviewed
 * baseline update. With `functions`, annotations the verifier lists no function for (the contract's,
 * modifiers', inlined helpers') are compared too, since the selected proofs may use them.
 */
export function compareFingerprints(
  baseline: Fingerprint | undefined,
  actual: Fingerprint,
  functions?: readonly string[],
): string[] {
  const failures: string[] = []
  const inScope = (name: string) => functions === undefined || functions.includes(name)
  const recorded = baseline?.obligations ?? {}
  for (const fn of Object.keys(recorded).sort())
    if (inScope(fn) && !Object.hasOwn(actual.obligations, fn))
      failures.push(`${fn}: has obligations in the baseline, but the verifier no longer lists it`)
  for (const fn of Object.keys(actual.obligations).sort())
    if (inScope(fn) && !Object.hasOwn(recorded, fn))
      failures.push(`${fn}: listed by the verifier, but has no obligations in the baseline`)
  const listed = (name: string) =>
    Object.hasOwn(recorded, name) || Object.hasOwn(actual.obligations, name)
  const diff = (
    what: string,
    before: Record<string, readonly string[]>,
    after: Record<string, readonly string[]>,
    scope: (name: string) => boolean,
  ) => {
    const get = (record: Record<string, readonly string[]>, name: string) =>
      Object.hasOwn(record, name) ? record[name]! : []
    for (const name of [...new Set([...Object.keys(before), ...Object.keys(after)])].sort()) {
      if (!scope(name)) continue
      const removed = subtract(get(before, name), get(after, name))
      const added = subtract(get(after, name), get(before, name))
      if (removed.length + added.length > 0)
        failures.push(
          [
            `${name}: ${what} differ from the baseline`,
            ...removed.map((line) => `  - removed: ${line}`),
            ...added.map((line) => `  + added: ${line}`),
          ].join('\n'),
        )
    }
  }
  diff('proof obligations', recorded, actual.obligations, inScope)
  diff(
    'spec annotations',
    baseline?.specs ?? {},
    actual.specs,
    (name) => inScope(name) || !listed(name),
  )
  return failures
}

/**
 * The results a dry run settles that differ from the baseline's: a function whose every overload is
 * unsupported, or has nothing to prove, needs no solver to know its status.
 */
export function settledChanges(
  baseline: ContractBaseline | undefined,
  rows: readonly Row[],
  functions?: readonly string[],
): string[] {
  const changes: string[] = []
  for (const [fn, { status }] of results(rows)) {
    if (functions !== undefined && !functions.includes(fn)) continue
    const settled = rows
      .filter((row) => row.fn === fn)
      .every(
        (row) => row.status === 'unsupported' || (row.status === 'verified' && row.checks === 0),
      )
    const recorded = baseline?.verified.includes(fn)
      ? 'verified'
      : Object.hasOwn(baseline?.accepted ?? {}, fn)
        ? baseline!.accepted[fn]!.status
        : undefined
    if (settled && recorded !== undefined && recorded !== status)
      changes.push(
        `${fn}: the dry run settles it as ${status}, but the baseline records ${recorded}`,
      )
  }
  return changes
}

/** The lines of `left` that `right` does not hold, counting repeats. */
function subtract(left: readonly string[], right: readonly string[]): string[] {
  const counts = new Map<string, number>()
  for (const line of right) counts.set(line, (counts.get(line) ?? 0) + 1)
  return left.filter((line) => {
    const count = counts.get(line) ?? 0
    counts.set(line, count - 1)
    return count <= 0
  })
}

/** The committed baseline, checked for shape. */
export function readBaseline(text = read(baselinePath)): Baseline {
  const value = object(JSON.parse(text), 'baseline')
  exactKeys(value, 'baseline', ['contracts', 'functionTimeoutSeconds', 'solar', 'solverTimeoutMs'])
  const contracts: Record<string, ContractBaseline> = {}
  for (const [name, entry] of Object.entries(object(value.contracts, 'contracts'))) {
    const path = `contracts.${name}`
    const contract = object(entry, path)
    exactKeys(contract, path, ['accepted', 'file', 'obligations', 'specs', 'verified'])
    const accepted: Record<string, Accepted> = {}
    for (const [fn, raw] of Object.entries(object(contract.accepted, `${path}.accepted`))) {
      const where = `${path}.accepted.${fn}`
      const result = object(raw, where)
      exactKeys(result, where, ['messages', 'status'])
      if (
        ['verified', 'error'].includes(String(result.status)) ||
        !statuses.includes(result.status as Status)
      )
        throw new Error(`${where}.status must be an accepted non-verified status`)
      accepted[fn] = {
        messages: array(result.messages, `${where}.messages`).map((message) =>
          nonemptyString(message, `${where}.messages`),
        ),
        status: result.status as Accepted['status'],
      }
    }
    contracts[name] = {
      accepted,
      file: nonemptyString(contract.file, `${path}.file`),
      obligations: lines(contract.obligations, `${path}.obligations`),
      specs: lines(contract.specs, `${path}.specs`),
      verified: array(contract.verified, `${path}.verified`).map((fn) =>
        nonemptyString(fn, `${path}.verified`),
      ),
    }
  }
  return {
    contracts,
    functionTimeoutSeconds: positiveInteger(value.functionTimeoutSeconds, 'functionTimeoutSeconds'),
    solar: lockedCommit(nonemptyString(value.solar, 'solar')),
    solverTimeoutMs: positiveInteger(value.solverTimeoutMs, 'solverTimeoutMs'),
  }
}

/** A record of string lists, such as an entry's obligations or specs. */
function lines(value: unknown, path: string): Record<string, string[]> {
  return Object.fromEntries(
    Object.entries(object(value, path)).map(([key, list]) => [
      key,
      array(list, `${path}.${key}`).map((line) => nonemptyString(line, `${path}.${key}`)),
    ]),
  )
}

/** What makes the baseline stale, found without running the verifier. */
export function staleness(
  baseline: Baseline,
  contracts: Record<string, string>,
  commit: string,
): string[] {
  const problems: string[] = []
  if (baseline.solar === unfinished)
    problems.push('an update after a solar-verify.lock bump did not finish; rerun it')
  else if (baseline.solar !== commit)
    problems.push(`the baseline was generated at solar ${baseline.solar}, not ${commit}`)
  for (const [name, file] of Object.entries(contracts)) {
    const entry = baseline.contracts[name]
    if (!entry) problems.push(`${name} (${file}) has specifications but no baseline`)
    else if (entry.file !== file) problems.push(`${name} moved from ${entry.file} to ${file}`)
    if (!entry) continue
    const functions = new Set([...entry.verified, ...Object.keys(entry.accepted)])
    const missing = [...functions].filter((fn) => !Object.hasOwn(entry.obligations, fn))
    const extra = Object.keys(entry.obligations).filter((fn) => !functions.has(fn))
    if (missing.length > 0)
      problems.push(`${name}: no obligations recorded for ${missing.join(', ')}`)
    if (extra.length > 0)
      problems.push(`${name}: obligations recorded for ${extra.join(', ')}, which has no result`)
  }
  for (const name of Object.keys(baseline.contracts))
    if (!contracts[name]) problems.push(`${name} is in the baseline but has no specifications`)
  return problems
}

/**
 * A baseline entry from one contract's results, with the obligations of the functions that have one
 * and the file's spec annotations, sorted for stable diffs.
 */
export function contractBaseline(
  file: string,
  actual: ReadonlyMap<string, Result>,
  listed: ReadonlyMap<string, readonly string[]> = new Map(),
  specs: Record<string, readonly string[]> = {},
): ContractBaseline {
  const sorted = [...actual].sort(([left], [right]) => (left < right ? -1 : 1))
  const accepted: Record<string, Accepted> = {}
  const obligations: Record<string, string[]> = {}
  const verified: string[] = []
  for (const [fn, { messages, status }] of sorted) {
    if (status === 'verified') verified.push(fn)
    else if (status === 'error')
      throw new Error(`${fn}: a verifier error is never a baseline result`)
    else accepted[fn] = { messages, status }
    const lines = listed.get(fn)
    if (lines) obligations[fn] = [...lines].sort()
  }
  const sortedSpecs = Object.fromEntries(
    Object.entries(specs)
      .sort(([left], [right]) => (left < right ? -1 : 1))
      .map(([name, lines]) => [name, [...lines].sort()]),
  )
  return { accepted, file, obligations, specs: sortedSpecs, verified }
}

/** Never splice diagnostics into a JSON line, even when it spans several pipe reads. */
export function verifierReport(
  stdout: Buffer[],
  stderr: Buffer[],
  code: number | null,
  file: string,
  expected?: readonly ReportRow[],
): ReportRow[] {
  if (code !== 0 && code !== 1)
    throw new Error(
      `verifier exited ${code}: ${Buffer.concat(stderr).toString('utf8').slice(-1000)}`,
    )
  const text = new TextDecoder('utf-8', { fatal: true }).decode(Buffer.concat(stdout))
  const rows = readRows(text, true)
  if (!rows?.length) throw new Error('missing verifier rows')
  const declarations = new Set(rows.map((row) => row.decl))
  if (rows.some((row) => row.file !== file) || declarations.size !== rows.length)
    throw new Error('wrong file or duplicate verifier declaration')
  if (expected) {
    const byDecl = new Map(expected.map((row) => [row.decl, row]))
    if (
      rows.length !== expected.length ||
      rows.some(({ decl, fn, sig }) => {
        const want = byDecl.get(decl)
        return !want || want.fn !== fn || want.sig !== sig
      })
    )
      throw new Error('wrong verifier declarations')
  }
  const ok = rows.filter((row) => row.status === 'verified').length
  const failed = rows.length - ok
  const summary = `verification results:: ${ok} verified, ${failed} errors`
  const lines = text.split(/\r?\n/)
  if (
    code !== (failed ? 1 : 0) ||
    lines.at(-1) !== '' ||
    lines.at(-2) !== summary ||
    !lines.at(-3)?.startsWith('JSON ') ||
    lines.filter((line) => line.startsWith('verification results::')).length !== 1
  )
    throw new Error('incomplete or inconsistent verifier report')
  return rows
}

/** Runs the verifier, killing its process group (with its z3 children) at the deadline. */
function run(args: readonly string[], timeoutMs: number, expected?: readonly ReportRow[]) {
  return new Promise<{ rows: ReportRow[]; timedOut: boolean }>((resolve, reject) => {
    const child = spawn(process.env.SOLAR_VERIFY ?? 'solar-verify', args, {
      cwd: root,
      detached: true,
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    const stdout: Buffer[] = []
    const stderr: Buffer[] = []
    let timedOut = false
    child.stdout.on('data', (chunk: Buffer) => stdout.push(chunk))
    child.stderr.on('data', (chunk: Buffer) => stderr.push(chunk))
    const timer = setTimeout(() => {
      timedOut = true
      try {
        process.kill(-child.pid!, 'SIGKILL')
      } catch {
        // The group already exited.
      }
    }, timeoutMs)
    child.on('error', (error) => {
      clearTimeout(timer)
      reject(error)
    })
    child.stdout.on('error', reject)
    child.stderr.on('error', reject)
    child.on('close', (code) => {
      clearTimeout(timer)
      try {
        const rows = timedOut ? [] : verifierReport(stdout, stderr, code, args.at(-1)!, expected)
        resolve({ rows, timedOut })
      } catch (error) {
        reject(error)
      }
    })
  })
}

/** The result of one function's run. A rejected report is that function's error, so the others still finish. */
export async function functionResult(
  fn: string,
  report: Promise<{ rows: Row[]; timedOut: boolean }>,
): Promise<Result> {
  try {
    const { rows, timedOut } = await report
    if (timedOut) return { checks: 0, messages: [], status: 'timeout' }
    const result = results(rows).get(fn)
    if (!result) throw new Error('the report has no row for the function')
    return result
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error)
    return { checks: 0, messages: [message], status: 'error' }
  }
}

/**
 * Lists every function of a file with its obligations, without solving. A function without
 * obligations is verified, and an unsupported construct is found before solving.
 */
async function dryRun(file: string, imports: readonly string[]): Promise<ReportRow[]> {
  const { rows, timedOut } = await run(['--dry-run', '--json', ...imports, file], 600_000)
  if (timedOut) throw new Error(`solar-verify timed out listing ${file}`)
  return rows
}

/** Runs every function of the selected contracts, `jobs` verifier processes at a time. */
async function verify(options: {
  contracts: Record<string, string>
  functions?: readonly string[] | undefined
  functionTimeoutSeconds: number
  jobs: number
  log: (line: string) => void
  /** Called once every contract is listed, then after each function's result. */
  progress?: (found: Found, listed: Listed) => void
  solverTimeoutMs: number
}) {
  const { contracts, functions, functionTimeoutSeconds, jobs, log, progress, solverTimeoutMs } =
    options
  const imports = remappings()
  const found: Found = new Map()
  const listed: Listed = new Map()
  const tasks: { contract: string; file: string; fn: string; expected: ReportRow[] }[] = []
  for (const [contract, file] of Object.entries(contracts)) {
    // Settled functions (no obligations, or an unsupported construct) need no solver run.
    const rows = await dryRun(file, imports)
    const contractResults = new Map<string, Result>()
    found.set(contract, contractResults)
    const listedResults = results(rows)
    listed.set(contract, obligations(rows))
    for (const fn of functions ?? [])
      if (fn.split('.')[0] === contract && !listedResults.has(fn))
        throw new Error(`solar-verify lists no ${fn} in ${file}`)
    for (const [fn, result] of listedResults) {
      if (functions && !functions.includes(fn)) continue
      // Every overload of the name must be settled, or the solver runs them all.
      const settled = rows
        .filter((row) => row.fn === fn)
        .every(
          (row) => row.status === 'unsupported' || (row.status === 'verified' && row.checks === 0),
        )
      if (settled) contractResults.set(fn, result)
      else tasks.push({ contract, file, fn, expected: rows.filter((row) => row.fn === fn) })
    }
  }
  progress?.(found, listed)
  let next = 0
  const worker = async () => {
    while (next < tasks.length) {
      const { contract, file, fn, expected } = tasks[next++]!
      const started = Date.now()
      const args = ['--json', '--timeout', String(solverTimeoutMs), '--only', fn, ...imports, file]
      const result = await functionResult(fn, run(args, functionTimeoutSeconds * 1000, expected))
      found.get(contract)!.set(fn, result)
      progress?.(found, listed)
      log(`${result.status.padEnd(11)} ${fn} (${Math.round((Date.now() - started) / 1000)}s)`)
    }
  }
  await Promise.all(Array.from({ length: jobs }, worker))
  return { found, listed }
}

const usage = `usage: pnpm solar-verify <command> [options]

  plan    [--changed-from <rev>] [--include-slow]   print the contracts a change can affect (JSON)
  check   [--contract <name>]... [--function <Contract.fn>]... [--include-slow] [--jobs <n>]
  update  [--contract <name>]... [--function <Contract.fn>]... [--jobs <n>]
  check --obligations-only  [--contract <name>]... [--function <Contract.fn>]...
  update --obligations-only [--contract <name>]... [--function <Contract.fn>]...

check and update run the binary SOLAR_VERIFY names (default: solar-verify on PATH), built from the
commit ${lockPath} pins, with z3 on PATH (or SOLAR_VERIFY_Z3). With --obligations-only they compare or
rewrite only the proof obligations and spec annotations, from a dry run without z3, over every
contract by default.`

async function main(argv: string[]) {
  const { positionals, values } = parseArgs({
    args: argv,
    allowPositionals: true,
    options: {
      'changed-from': { type: 'string' },
      contract: { multiple: true, type: 'string' },
      function: { multiple: true, type: 'string' },
      help: { type: 'boolean' },
      'include-slow': { type: 'boolean' },
      jobs: { type: 'string' },
      'obligations-only': { type: 'boolean' },
    },
  })
  const command = positionals[0]
  if (values.help || !['check', 'plan', 'update'].includes(command ?? '') || positionals[1]) {
    console.log(usage)
    return values.help ? 0 : 2
  }
  const contracts = specContracts()
  const commit = lockedCommit()
  const includeSlow = values['include-slow'] ?? false
  const obligationsOnly = values['obligations-only'] ?? false

  if (command === 'plan') {
    const from = values['changed-from']
    const changed =
      from === undefined
        ? undefined
        : (await gitDiff(from)).split('\0').filter((path) => path.length > 0)
    const problems = staleness(readBaseline(), contracts, commit)
    if (problems.length > 0) throw new Error(`stale ${baselinePath}:\n${problems.join('\n')}`)
    console.log(JSON.stringify(plan({ changed, contracts, includeSlow, remapped: remappings() })))
    return 0
  }

  const functions = values.function
  const named = [...(values.contract ?? []), ...(functions ?? []).map((fn) => fn.split('.')[0]!)]
  for (const name of named) if (!contracts[name]) throw new Error(`${name} has no specifications`)
  const selected = Object.fromEntries(
    Object.entries(contracts).filter(([name]) =>
      named.length > 0
        ? named.includes(name)
        : command === 'update' || obligationsOnly || includeSlow || !slowContracts.includes(name),
    ),
  )
  const jobs = values.jobs ? Number(values.jobs) : availableParallelism()
  if (!Number.isInteger(jobs) || jobs < 1) throw new Error('--jobs must be a positive integer')
  const log = (line: string) => console.log(line)

  if (obligationsOnly) return fingerprints({ command, commit, contracts, functions, log, selected })

  if (command === 'update') {
    const path = posix.join(root, baselinePath)
    const previous = existsSync(path) ? readBaseline() : undefined
    const settings = {
      functionTimeoutSeconds: previous?.functionTimeoutSeconds ?? defaultFunctionTimeoutSeconds,
      solverTimeoutMs: previous?.solverTimeoutMs ?? defaultSolverTimeoutMs,
    }
    // After a pin bump every contract reruns, and the baseline names no commit until all have.
    const bumped = previous !== undefined && previous.solar !== commit
    if (bumped && named.length > 0)
      throw new Error(
        `${baselinePath} was generated at solar ${previous.solar}; after bumping ${lockPath}, update every contract`,
      )
    let stamp = bumped ? unfinished : commit
    // Saved after every function into the baseline as it is on disk, so an interrupted run keeps
    // its results and a concurrent update of other contracts keeps its own. Spec annotations are
    // rescanned only by the last save of a run without errors, so no result sits beside
    // annotations it was not proved with.
    const save = (found: Found, listed: Listed, final = false) => {
      const current = existsSync(path) ? readBaseline() : undefined
      const next: Record<string, ContractBaseline> = { ...current?.contracts }
      for (const [name, actual] of found) {
        const kept = next[name]
        const merged = new Map<string, Result>()
        for (const fn of kept?.verified ?? [])
          merged.set(fn, { checks: 0, messages: [], status: 'verified' })
        for (const [fn, accepted] of Object.entries(kept?.accepted ?? {}))
          merged.set(fn, { ...accepted, checks: 0 })
        const lines = new Map(Object.entries(kept?.obligations ?? {}))
        // A whole-contract update drops what the verifier no longer lists; --function keeps the rest.
        if (!functions)
          for (const fn of merged.keys()) if (!listed.get(name)!.has(fn)) merged.delete(fn)
        // A verifier error (a crash, no output) is reported below, never recorded, and a function's
        // obligations are recorded with its result.
        for (const [fn, result] of actual)
          if (result.status !== 'error') {
            merged.set(fn, result)
            lines.set(fn, listed.get(name)!.get(fn)!)
          }
        const specs = final
          ? rescan(contracts[name]!, kept?.specs ?? {}, functions, listed.get(name)!)
          : (kept?.specs ?? {})
        next[name] = contractBaseline(contracts[name]!, merged, lines, specs)
      }
      const ordered = Object.fromEntries(
        Object.entries(next)
          .filter(([name]) => contracts[name] !== undefined)
          .sort(([left], [right]) => (left < right ? -1 : 1)),
      )
      const baseline: Baseline = { solar: stamp, ...settings, contracts: ordered }
      writeFileSync(path, `${JSON.stringify(baseline, null, 2)}\n`)
    }
    const { found, listed } = await verify({
      contracts: selected,
      functions,
      jobs,
      log,
      progress: save,
      ...settings,
    })
    const errors = [...found.values()].flatMap((results) =>
      [...results].filter(([, { status }]) => status === 'error'),
    )
    for (const [fn, { messages }] of errors)
      annotate('error', fn.split('.')[0]!, `${fn}: ${messages[0]}`)
    if (errors.length === 0) {
      if (bumped) stamp = commit
      save(found, listed, true)
    }
    const written = readBaseline()
    for (const name of found.keys()) {
      const { accepted, verified } = written.contracts[name]!
      log(`${name}: ${verified.length} verified, ${Object.keys(accepted).length} accepted`)
    }
    return errors.length > 0 ? 1 : 0
  }

  const baseline = readBaseline()
  const problems = staleness(baseline, contracts, commit)
  if (problems.length > 0) throw new Error(`stale ${baselinePath}:\n${problems.join('\n')}`)
  const { found, listed } = await verify({
    contracts: selected,
    functions,
    functionTimeoutSeconds: baseline.functionTimeoutSeconds * checkHeadroom,
    jobs,
    log,
    // The solver timeout also bounds the verifier's per-process probes, so only the wall clock grows.
    solverTimeoutMs: baseline.solverTimeoutMs,
  })
  let failed = false
  const summary = ['| Contract | Verified | Accepted | Regressions |', '| --- | --- | --- | --- |']
  for (const [name, actual] of found) {
    const compared = compare(baseline.contracts[name], actual, functions)
    const { warnings } = compared
    const failures = [
      ...compared.failures,
      ...compareFingerprints(
        baseline.contracts[name],
        fingerprint(contracts[name]!, listed.get(name)!),
        functions,
      ),
    ]
    const verified = [...actual.values()].filter(({ status }) => status === 'verified').length
    summary.push(`| ${name} | ${verified} | ${actual.size - verified} | ${failures.length} |`)
    for (const warning of warnings) annotate('warning', name, warning)
    for (const failure of failures) annotate('error', name, failure)
    failed ||= failures.length > 0
  }
  if (process.env.GITHUB_STEP_SUMMARY)
    appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${summary.join('\n')}\n`)
  console.log(summary.join('\n'))
  if (failed)
    console.log(
      `\nRegressions against ${baselinePath}: fix the code or the spec, or update the baseline for a deliberate change.`,
    )
  return failed ? 1 : 0
}

/** A contract's obligations from a dry run, with its file's spec annotations. */
function fingerprint(file: string, listed: ReadonlyMap<string, readonly string[]>) {
  return { obligations: Object.fromEntries(listed), specs: specAnnotations(read(file)) }
}

/**
 * The file's spec annotations, or with `functions` only theirs and those of names the verifier lists
 * no function for (as `compareFingerprints` compares them), over the recorded ones.
 */
function rescan(
  file: string,
  recorded: Record<string, readonly string[]>,
  functions: readonly string[] | undefined,
  listed: ReadonlyMap<string, unknown>,
): Record<string, readonly string[]> {
  const scanned = specAnnotations(read(file))
  if (!functions) return scanned
  const refreshed = (name: string) => functions.includes(name) || !listed.has(name)
  const specs = Object.fromEntries(Object.entries(recorded).filter(([name]) => !refreshed(name)))
  for (const [name, lines] of Object.entries(scanned)) if (refreshed(name)) specs[name] = lines
  return specs
}

/**
 * `check` or `update` with `--obligations-only`: dry runs alone, so fast enough for every contract on
 * every pull request. `check` also compares the results a dry run settles. `update` rewrites only
 * obligations and spec annotations, and refuses what needs a solver run: functions listed without a
 * result or the reverse, a settled result that changed, or a new obligation.
 */
async function fingerprints(options: {
  command: string
  commit: string
  contracts: Record<string, string>
  functions: readonly string[] | undefined
  log: (line: string) => void
  selected: Record<string, string>
}) {
  const { command, commit, contracts, functions, log, selected } = options
  const baseline = readBaseline()
  if (command === 'check') {
    const problems = staleness(baseline, contracts, commit)
    if (problems.length > 0) throw new Error(`stale ${baselinePath}:\n${problems.join('\n')}`)
  } else if (baseline.solar !== commit)
    throw new Error(
      `${baselinePath} was generated at solar ${baseline.solar}; after bumping ${lockPath}, run update without --obligations-only`,
    )
  const inScope = (fn: string) => functions === undefined || functions.includes(fn)
  const imports = remappings()
  const summary = [
    '| Contract | Functions | Obligations | Differences |',
    '| --- | --- | --- | --- |',
  ]
  let failed = false
  const written: Record<string, Pick<ContractBaseline, 'obligations' | 'specs'>> = {}
  for (const [name, file] of Object.entries(selected)) {
    const rows = await dryRun(file, imports)
    const listed = obligations(rows)
    for (const fn of functions ?? [])
      if (fn.split('.')[0] === name && !listed.has(fn))
        throw new Error(`solar-verify lists no ${fn} in ${file}`)
    const entry = baseline.contracts[name]
    const settled = settledChanges(entry, rows, functions)
    if (command === 'check') {
      const failures = [
        ...settled,
        ...compareFingerprints(entry, fingerprint(file, listed), functions),
      ]
      const count = [...listed.values()].reduce((sum, lines) => sum + lines.length, 0)
      summary.push(`| ${name} | ${listed.size} | ${count} | ${failures.length} |`)
      for (const failure of failures) annotate('error', name, failure)
      failed ||= failures.length > 0
      continue
    }
    if (!entry) throw new Error(`${name} has no baseline; run update without --obligations-only`)
    const results = new Set([...entry.verified, ...Object.keys(entry.accepted)])
    const unmatched = [...new Set([...results, ...listed.keys()])].filter(
      (fn) => inScope(fn) && results.has(fn) !== listed.has(fn),
    )
    if (unmatched.length > 0)
      throw new Error(
        `${name}: the verifier lists different functions than the baseline has results for (${unmatched.join(', ')}); run update without --obligations-only`,
      )
    const recorded = (fn: string) =>
      Object.hasOwn(entry.obligations, fn) ? entry.obligations[fn]! : []
    const gained = [...listed]
      .filter(([fn, list]) => inScope(fn) && subtract(list, recorded(fn)).length > 0)
      .map(([fn]) => `${fn}: has a new obligation`)
    if (settled.length + gained.length > 0)
      throw new Error(
        `${name}: these need a solver run (pnpm solar-verify update --function <Contract.fn>):\n${[...settled, ...gained].join('\n')}`,
      )
    const lines = new Map(Object.entries(entry.obligations))
    if (!functions) lines.clear()
    for (const [fn, list] of listed) if (inScope(fn)) lines.set(fn, list)
    const sorted = (record: Record<string, readonly string[]>) =>
      Object.fromEntries(
        Object.entries(record)
          .sort(([left], [right]) => (left < right ? -1 : 1))
          .map(([key, list]) => [key, [...list].sort()]),
      )
    written[name] = {
      obligations: sorted(Object.fromEntries(lines)),
      specs: sorted(rescan(file, entry.specs, functions, listed)),
    }
    log(`${name}: obligations of ${lines.size} functions recorded`)
  }
  if (command === 'update') {
    // Into the baseline as it is now on disk, so a concurrent update keeps what it saved meanwhile.
    const current = readBaseline()
    for (const [name, fingerprint] of Object.entries(written)) {
      if (!current.contracts[name])
        throw new Error(`${name} left ${baselinePath} during the update; rerun it`)
      current.contracts[name] = { ...current.contracts[name], ...fingerprint }
    }
    const { contracts: entries, functionTimeoutSeconds, solar, solverTimeoutMs } = current
    const next: Baseline = { solar, functionTimeoutSeconds, solverTimeoutMs, contracts: entries }
    writeFileSync(posix.join(root, baselinePath), `${JSON.stringify(next, null, 2)}\n`)
    return 0
  }
  if (process.env.GITHUB_STEP_SUMMARY)
    appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${summary.join('\n')}\n`)
  console.log(summary.join('\n'))
  if (failed)
    console.log(
      `\nProof obligations or spec annotations differ from ${baselinePath}: restore them, or run pnpm solar-verify update for a deliberate change and commit the reviewed diff.`,
    )
  return failed ? 1 : 0
}

function annotate(level: 'error' | 'warning', contract: string, message: string) {
  if (process.env.GITHUB_ACTIONS === 'true')
    console.log(`::${level} title=solar-verify ${contract}::${message.replaceAll('\n', '%0A')}`)
  else console.log(`${level}: ${contract}: ${message}`)
}

function gitDiff(from: string) {
  return new Promise<string>((resolve, reject) => {
    const args = ['diff', '--name-only', '-z', '--no-renames', from, 'HEAD']
    const child = spawn('git', args, { cwd: root })
    const chunks: Buffer[] = []
    child.stdout.on('data', (chunk: Buffer) => chunks.push(chunk))
    child.on('error', reject)
    child.on('close', (code) =>
      code === 0
        ? resolve(Buffer.concat(chunks).toString('utf8'))
        : reject(new Error(`git diff ${from} HEAD failed`)),
    )
  })
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1])
  main(process.argv.slice(2)).then(
    (code) => (process.exitCode = code),
    (error: unknown) => {
      console.error(error instanceof Error ? error.message : error)
      process.exitCode = 1
    },
  )
