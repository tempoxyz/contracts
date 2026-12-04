import { execFileSync } from 'node:child_process'
import { chmodSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { describe, expect, test } from 'vitest'

const read = (path: string) => readFileSync(new URL(`../../${path}`, import.meta.url), 'utf8')
const workflow = read('.github/workflows/nightly.yml')

/** Runs a step's script with stub commands first on PATH, returning its output and GITHUB_OUTPUT. */
function step(name: string, env: Record<string, string>, stubs: Record<string, string> = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'nightly-'))
  for (const [command, body] of Object.entries(stubs)) {
    writeFileSync(join(dir, command), `#!/usr/bin/env bash\n${body}\n`)
    chmodSync(join(dir, command), 0o755)
  }
  const output = join(dir, 'output')
  const summary = join(dir, 'summary')
  writeFileSync(output, '')
  writeFileSync(summary, '')
  const stdout = execFileSync(
    'bash',
    ['-c', block(workflow, /^ {8}run: \|$/m, workflow.indexOf(`name: ${name}\n`))],
    {
      encoding: 'utf8',
      env: {
        ...process.env,
        ...env,
        GITHUB_OUTPUT: output,
        GITHUB_STEP_SUMMARY: summary,
        PATH: `${dir}:${process.env.PATH}`,
      },
      stdio: 'pipe',
    },
  )
  return { output: readFileSync(output, 'utf8'), stdout, summary: readFileSync(summary, 'utf8') }
}

describe('nightly workflow', () => {
  test('runs nightly and on demand, outside the required checks', () => {
    expect(workflow).toMatch(/^ {2}schedule:\n {4}- cron: /m)
    expect(workflow).toMatch(/^ {2}workflow_dispatch:$/m)
    expect(workflow).toMatch(/^permissions: \{\}$/m)
    expect(read('.github/workflows/pull-request.yml')).not.toContain('nightly')
  })

  test('starts every job on the secure runner and pins every outside action', () => {
    const jobs = workflow.split(/^ {2}(?=[a-z-]+:\n {4}name: )/m).slice(1)
    expect(jobs.length).toBe(6)
    for (const job of jobs)
      expect(job).toMatch(
        /steps:\n {6}- name: Secure runner\n {8}uses: tempoxyz\/gh-actions\/actions\/secure-runner@[0-9a-f]{40} /,
      )
    for (const [, action] of workflow.matchAll(/uses: (\S+)/g))
      if (!action!.startsWith('$/')) expect(action).toMatch(/@[0-9a-f]{40}$/)
  })

  describe('seed', () => {
    test('is the UTC date unless a run names one, and only a number', () => {
      const today = new Date().toISOString().slice(0, 10).replaceAll('-', '')
      const dated = step('Choose seed', { INPUT: '' }).output
      expect(dated === `seed=${today}\n` || /^seed=\d{8}\n$/.test(dated)).toBe(true)
      expect(step('Choose seed', { INPUT: '42' }).output).toBe('seed=42\n')
      expect(() => step('Choose seed', { INPUT: '1; true' })).toThrow()
      expect(() => step('Choose seed', { INPUT: '007' })).toThrow()
      expect(step('Choose seed', { INPUT: '9'.repeat(20) }).output).toBe(`seed=${'9'.repeat(20)}\n`)
    })
  })

  describe('deep fuzz', () => {
    const forge = 'echo "forge $*"'

    test('runs the audit profile with the seed and prints how to reproduce', () => {
      expect(workflow).toContain('scope: [default, spend]')
      expect(workflow).toContain('FOUNDRY_PROFILE: audit')
      const run = step('Test under the audit profile', { SCOPE: 'default', SEED: '7' }, { forge })
      expect(run.stdout).toContain('forge test --fuzz-seed 7\n')
      expect(run.summary).toContain('FOUNDRY_PROFILE=audit forge test --fuzz-seed 7')
    })

    test('runs the spend scope on Tempo hardfork', () => {
      const run = step('Test under the audit profile', { SCOPE: 'spend', SEED: '7' }, { forge })
      expect(run.stdout).toContain(
        'forge test --fuzz-seed 7 --hardfork tempo:T8 --match-path test/spend/** --no-match-path test/earn/**',
      )
    })
  })

  describe('mainnet fork', () => {
    const forge = 'echo "forge $*"'
    const curl = (body: string) => `echo '${body}'`
    const run = (schedule: string) =>
      step(
        'Test the engines on a mainnet fork',
        { FORK_URL: 'https://rpc.example' },
        { curl: curl(schedule), forge },
      )

    test('reads the public RPC with no secret and writes nothing', () => {
      const job = workflow.slice(
        workflow.indexOf('  fork:\n'),
        workflow.indexOf('  mutation-plan:\n'),
      )
      expect(job).toContain('FORK_URL: https://rpc.tempo.xyz')
      expect(job).not.toMatch(/secrets\.|environment:|PRIVATE_KEY|contents: write/)
    })

    test("runs the fork tests under mainnet's active hardfork", () => {
      const { stdout, summary } = run('{"result":{"active":"T13"}}')
      expect(stdout).toContain(
        'forge test --match-path test/earn/engines/*/*Fork.t.sol --hardfork tempo:T13\n',
      )
      expect(summary).toContain(
        "--match-path 'test/earn/engines/*/*Fork.t.sol' --hardfork tempo:T13",
      )
    })

    test('refuses a schedule without a well-formed active hardfork', () => {
      expect(() => run('{"result":{}}')).toThrow()
      expect(() => run('{"result":{"active":"T13; true"}}')).toThrow()
      expect(() => run('not json')).toThrow()
    })
  })

  describe('mutation', () => {
    const stubs = {
      gh: 'echo "${LAST_RUN:-}"',
      git: '[[ "$1 $2" == "cat-file -e" && "$3" == "${LAST_RUN:-none}^{commit}" ]]',
      pnpm: `echo "pnpm $*" >&2; [[ "$*" == *changed-from* ]] && echo '["Changed"]' || echo '["All"]'`,
    }
    const plan = (env: Record<string, string>) =>
      step('Select contracts', { INPUT: '', REPOSITORY: 'o/r', ...env }, stubs).output

    test('a manual run mutates the contracts it names, or every contract', () => {
      expect(plan({ EVENT: 'workflow_dispatch', INPUT: '[ "ZoneRouter" ]' })).toBe(
        'contracts=["ZoneRouter"]\n',
      )
      expect(plan({ EVENT: 'workflow_dispatch' })).toBe('contracts=["All"]\n')
      expect(() => plan({ EVENT: 'workflow_dispatch', INPUT: '"ZoneRouter"' })).toThrow()
    })

    test('a scheduled run mutates what changed since the last successful run, else everything', () => {
      expect(plan({ EVENT: 'schedule', LAST_RUN: 'a'.repeat(40) })).toBe('contracts=["Changed"]\n')
      expect(plan({ EVENT: 'schedule' })).toBe('contracts=["All"]\n')
    })

    test('checks each contract against the accepted survivors with the verifier', () => {
      expect(workflow).toContain('contract: ${{ fromJSON(needs.mutation-plan.outputs.contracts) }}')
      expect(workflow).toContain("if: ${{ needs.mutation-plan.outputs.contracts != '[]' }}")
      expect(workflow).toContain(
        "uses: $/.github/actions/solar-verify\n        with:\n          build: 'false'",
      )
      expect(workflow).toContain(
        'run: pnpm mutation check --contract "$CONTRACT" --max-mutants "$MAX_MUTANTS" --seed "$SEED"',
      )
      expect(workflow).toContain('fetch-depth: 0')
      // A changed contract runs every mutant, so nothing it has goes unchecked until its next change.
      expect(workflow).toContain("MAX_MUTANTS: ${{ inputs.max-mutants || '0' }}")
      expect(read('package.json')).toContain(
        '"mutation": "pnpm --filter @tempoxyz/contracts exec tsx mutation/mutation.ts"',
      )
    })
  })
})

/** The block scalar after the first line matching `header` at or after `from`, dedented. */
function block(text: string, header: RegExp, from: number) {
  if (from < 0) throw new Error(`No block after ${header}`)
  const lines = text.slice(from).split('\n')
  const start = lines.findIndex((line) => header.test(line))
  const indent = /^ */.exec(lines[start]!)![0].length
  const body: string[] = []
  for (const line of lines.slice(start + 1)) {
    if (line.trim() !== '' && /^ */.exec(line)![0].length <= indent) break
    body.push(line.slice(indent + 2))
  }
  return body.join('\n')
}
