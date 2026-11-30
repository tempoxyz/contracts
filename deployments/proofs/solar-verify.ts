import { spawn } from 'node:child_process'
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
 * `check` compares with it, and `plan` selects the contracts a change can affect. The development
 * guide documents the workflow (docs/development/README.md#formal-specifications).
 */

export const root = fileURLToPath(new URL('../../', import.meta.url))
/** The paradigmxyz/solar commit `solar-verify` is built from. */
export const lockPath = 'solar-verify.lock'
export const baselinePath = 'test/solar-verify-baseline.json'
/** Contracts whose proofs take too long for every pull request; the full check covers them. */
export const slowContracts: readonly string[] = [
  'EarnFees',
  'EarnMerkleRewardDistributor',
  'VedaEngine',
]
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
export type ContractBaseline = {
  accepted: Record<string, Accepted>
  file: string
  verified: string[]
}
export type Baseline = {
  contracts: Record<string, ContractBaseline>
  functionTimeoutSeconds: number
  solar: string
  solverTimeoutMs: number
}
/** Results so far, and every function the verifier lists, by contract. */
type Found = Map<string, Map<string, Result>>
type Listed = Map<string, Set<string>>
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
  const line = output.split('\n').find((text) => text.startsWith('JSON '))
  if (line === undefined) return undefined
  return array(JSON.parse(line.slice(5)), 'rows').map((value, index) => {
    const row = object(value, `rows[${index}]`)
    return {
      checks: nonnegativeInteger(row.checks, `rows[${index}].checks`),
      fn: nonemptyString(row.fn, `rows[${index}].fn`),
      msgs: array(row.msgs, `rows[${index}].msgs`).map((msg) =>
        nonemptyString(msg, `rows[${index}].msgs`),
      ),
      status: nonemptyString(row.status, `rows[${index}].status`),
    }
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

/** The committed baseline, checked for shape. */
export function readBaseline(text = read(baselinePath)): Baseline {
  const value = object(JSON.parse(text), 'baseline')
  exactKeys(value, 'baseline', ['contracts', 'functionTimeoutSeconds', 'solar', 'solverTimeoutMs'])
  const contracts: Record<string, ContractBaseline> = {}
  for (const [name, entry] of Object.entries(object(value.contracts, 'contracts'))) {
    const path = `contracts.${name}`
    const contract = object(entry, path)
    exactKeys(contract, path, ['accepted', 'file', 'verified'])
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
  }
  for (const name of Object.keys(baseline.contracts))
    if (!contracts[name]) problems.push(`${name} is in the baseline but has no specifications`)
  return problems
}

/** A baseline entry from one contract's results, sorted for stable diffs. */
export function contractBaseline(
  file: string,
  actual: ReadonlyMap<string, Result>,
): ContractBaseline {
  const sorted = [...actual].sort(([left], [right]) => (left < right ? -1 : 1))
  const accepted: Record<string, Accepted> = {}
  const verified: string[] = []
  for (const [fn, { messages, status }] of sorted)
    if (status === 'verified') verified.push(fn)
    else if (status === 'error')
      throw new Error(`${fn}: a verifier error is never a baseline result`)
    else accepted[fn] = { messages, status }
  return { accepted, file, verified }
}

/** Runs the verifier, killing its process group (with its z3 children) at the deadline. */
function run(args: readonly string[], timeoutMs: number) {
  return new Promise<{ output: string; timedOut: boolean }>((resolve, reject) => {
    const child = spawn(process.env.SOLAR_VERIFY ?? 'solar-verify', args, {
      cwd: root,
      detached: true,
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
    }, timeoutMs)
    child.on('error', (error) => {
      clearTimeout(timer)
      reject(error)
    })
    child.on('close', () => {
      clearTimeout(timer)
      resolve({ output: Buffer.concat(chunks).toString('utf8'), timedOut })
    })
  })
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
  const tasks: { contract: string; file: string; fn: string }[] = []
  for (const [contract, file] of Object.entries(contracts)) {
    // A dry run lists every function without solving. A function without obligations is verified,
    // and an unsupported construct is found before solving, so neither needs a solver run.
    const { output } = await run(['--dry-run', '--json', ...imports, file], 600_000)
    const rows = parseRows(output)
    if (!rows) throw new Error(`solar-verify listed no functions for ${file}:\n${output}`)
    const contractResults = new Map<string, Result>()
    found.set(contract, contractResults)
    const listedResults = results(rows)
    listed.set(contract, new Set(listedResults.keys()))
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
      else tasks.push({ contract, file, fn })
    }
  }
  progress?.(found, listed)
  let next = 0
  const worker = async () => {
    while (next < tasks.length) {
      const { contract, file, fn } = tasks[next++]!
      const started = Date.now()
      const args = ['--json', '--timeout', String(solverTimeoutMs), '--only', fn, ...imports, file]
      const { output, timedOut } = await run(args, functionTimeoutSeconds * 1000)
      const result: Result = timedOut
        ? { checks: 0, messages: [], status: 'timeout' }
        : (results(parseRows(output) ?? []).get(fn) ?? {
            checks: 0,
            messages: [output.trim().split('\n').slice(-5).join(' ') || 'no output'],
            status: 'error',
          })
      found.get(contract)!.set(fn, result)
      progress?.(found, listed)
      log(`${result.status.padEnd(11)} ${fn} (${Math.round((Date.now() - started) / 1000)}s)`)
    }
  }
  await Promise.all(Array.from({ length: jobs }, worker))
  return found
}

const usage = `usage: pnpm solar-verify <command> [options]

  plan    [--changed-from <rev>] [--include-slow]   print the contracts a change can affect (JSON)
  check   [--contract <name>]... [--function <Contract.fn>]... [--include-slow] [--jobs <n>]
  update  [--contract <name>]... [--function <Contract.fn>]... [--jobs <n>]

check and update run the binary SOLAR_VERIFY names (default: solar-verify on PATH), built from the
commit ${lockPath} pins, with z3 on PATH (or SOLAR_VERIFY_Z3).`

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
        : command === 'update' || includeSlow || !slowContracts.includes(name),
    ),
  )
  const jobs = values.jobs ? Number(values.jobs) : availableParallelism()
  if (!Number.isInteger(jobs) || jobs < 1) throw new Error('--jobs must be a positive integer')
  const log = (line: string) => console.log(line)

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
    // its results and a concurrent update of other contracts keeps its own.
    const save = (found: Found, listed: Listed) => {
      const current = existsSync(path) ? readBaseline() : undefined
      const next: Record<string, ContractBaseline> = { ...current?.contracts }
      for (const [name, actual] of found) {
        const kept = next[name]
        const merged = new Map<string, Result>()
        for (const fn of kept?.verified ?? [])
          merged.set(fn, { checks: 0, messages: [], status: 'verified' })
        for (const [fn, accepted] of Object.entries(kept?.accepted ?? {}))
          merged.set(fn, { ...accepted, checks: 0 })
        // A whole-contract update drops what the verifier no longer lists; --function keeps the rest.
        if (!functions)
          for (const fn of merged.keys()) if (!listed.get(name)!.has(fn)) merged.delete(fn)
        // A verifier error (a crash, no output) is reported below, never recorded.
        for (const [fn, result] of actual) if (result.status !== 'error') merged.set(fn, result)
        next[name] = contractBaseline(contracts[name]!, merged)
      }
      const ordered = Object.fromEntries(
        Object.entries(next)
          .filter(([name]) => contracts[name] !== undefined)
          .sort(([left], [right]) => (left < right ? -1 : 1)),
      )
      const baseline: Baseline = { solar: stamp, ...settings, contracts: ordered }
      writeFileSync(path, `${JSON.stringify(baseline, null, 2)}\n`)
    }
    const found = await verify({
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
    if (errors.length === 0 && bumped) {
      stamp = commit
      save(found, new Map([...found].map(([name, results]) => [name, new Set(results.keys())])))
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
  const found = await verify({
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
    const { failures, warnings } = compare(baseline.contracts[name], actual, functions)
    const verified = [...actual.values()].filter(({ status }) => status === 'verified').length
    summary.push(`| ${name} | ${verified} | ${actual.size - verified} | ${failures.length} |`)
    for (const warning of warnings) annotate('warning', name, warning)
    for (const failure of failures) annotate('error', name, failure)
    failed ||= failures.length > 0
  }
  if (process.env.GITHUB_STEP_SUMMARY)
    appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${summary.join('\n')}\n`)
  console.log(summary.join('\n'))
  if (failed) console.log(`\nRegressions against ${baselinePath}: fix the code or the spec.`)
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
