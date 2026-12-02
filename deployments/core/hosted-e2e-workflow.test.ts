import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, test } from 'vitest'

import { hostedEnvironments } from '../chain/tempo.js'

const workflow = readFileSync(
  new URL('../../.github/workflows/hosted-e2e.yml', import.meta.url),
  'utf8',
)
const setupAction = readFileSync(
  new URL('../../.github/actions/setup/action.yml', import.meta.url),
  'utf8',
)
const root = fileURLToPath(new URL('../../', import.meta.url))

describe('hosted E2E workflow', () => {
  test('runs only by hand from main, in the release environment and hosted-contracts queue', () => {
    expect(workflow).toMatch(/^on:\n {2}workflow_dispatch:/m)
    expect(workflow).not.toMatch(/^ {2}(?:pull_request|push|schedule|workflow_run)/m)
    expect(workflow.match(/^ {4}if: github\.ref == 'refs\/heads\/main'$/gm)).toHaveLength(2)
    expect(workflow).toContain('environment: factory-release-${{ needs.network.outputs.network }}')
    expect(workflow).toContain('group: hosted-contracts-${{ needs.network.outputs.network }}')
    // Read-only validation never receives either signing key.
    expect(workflow).toContain(
      "DEPLOYER_PRIVATE_KEY: ${{ !inputs.validate-only && secrets.DEPLOYER_PRIVATE_KEY || '' }}",
    )
    expect(workflow).toContain(
      "END_USER_PRIVATE_KEY: ${{ !inputs.validate-only && secrets.END_USER_PRIVATE_KEY || '' }}",
    )
    expect(workflow).toContain('pnpm e2e:profile "$' + '{arguments[@]}"')
  })

  test('runs the testnet Bridge card E2E beside e2e-moderato, never changing the Portal', () => {
    const job = workflow.slice(workflow.indexOf('\n  bridge-card:\n'))
    expect(job).toContain(
      "if: github.ref == 'refs/heads/main' && needs.network.outputs.profile == 'profiles/e2e-moderato/profile.json' && !inputs.validate-only && inputs.group == ''",
    )
    expect(job).toContain('environment: factory-release-moderato')
    expect(job).toContain('group: hosted-contracts-moderato')
    expect(job).toContain('pnpm --filter e2e bridge:moderato 2>&1')
    expect(job).not.toMatch(
      /--admit|ZONE_ADMIN_PRIVATE_KEY|DEPLOYER_PRIVATE_KEY|BRIDGE_SPENDER_GOVERNANCE_PRIVATE_KEY/,
    )
  })

  test('gives the keys only to the run step, after a setup that restores no cache', () => {
    const lines = workflow.split('\n')
    const readers = lines.flatMap((line, index) => {
      const secret = /^ *[A-Z_]+: .*\bsecrets\.([A-Z_]+)/.exec(line)?.[1]
      if (!secret) return []
      const step = lines
        .slice(0, index)
        .reverse()
        .find((previous) => /^ {6}- name: /.test(previous))
      return [{ secret, step: step?.trim(), indent: /^ */.exec(line)![0].length }]
    })
    expect(readers).toEqual([
      ...['DEPLOYER_PRIVATE_KEY', 'END_USER_PRIVATE_KEY', 'TEMPO_API_KEY'].map((secret) => ({
        secret,
        step: '- name: Run the cases',
        indent: 10,
      })),
      ...['END_USER_PRIVATE_KEY', 'TEMPO_API_KEY'].map((secret) => ({
        secret,
        step: '- name: Run the Bridge card E2E',
        indent: 10,
      })),
    ])
    // Every job: the network job's outputs choose the environment the keys come from.
    expect(
      workflow.match(/uses: \$\/\.github\/actions\/setup\n(?: {8,}.*\n)* {10}caches: 'false'\n/g),
    ).toHaveLength(3)
    expect(workflow.match(/uses: \$\/\.github\/actions\/setup$/gm)).toHaveLength(3)
    // With caches: 'false', setup-foundry neither restores nor saves ~/.foundry/cache.
    expect(setupAction).toMatch(
      /uses: tempoxyz\/gh-actions\/actions\/setup-foundry@.*\n {6}with:\n(?: {8}.*\n)* {8}cache: \$\{\{ inputs\.caches == 'true' \}\}\n/,
    )
  })

  test('installs Foundry for the readiness check in the e2e and benchmark jobs', () => {
    const e2e = workflow.slice(
      workflow.indexOf('\n  e2e:\n'),
      workflow.indexOf('\n  bridge-card:\n'),
    )
    expect(e2e).toMatch(
      /uses: \$\/\.github\/actions\/setup\n {8}with:\n {10}forge-cache: [a-z0-9-]+\n {10}caches: 'false'\n/,
    )
    const benchmarks = readFileSync(
      new URL('../../.github/workflows/e2e-benchmarks.yml', import.meta.url),
      'utf8',
    )
    expect(benchmarks).toMatch(
      /uses: \$\/\.github\/actions\/setup\n {8}with:\n {10}forge-cache: [a-z0-9-]+\n/,
    )
  })

  test('resolves every hosted network', () => {
    const listed = /for network in ([a-z ]+); do/.exec(workflow)?.[1]?.split(' ')
    expect(listed?.sort()).toEqual(Object.keys(hostedEnvironments).sort())
  })

  describe('resolving the profile network', () => {
    const resolveNetwork = (profile: string) => {
      const temp = mkdtempSync(join(tmpdir(), 'hosted-e2e-network-'))
      try {
        const output = join(temp, 'output')
        writeFileSync(output, '')
        execFileSync('bash', ['-c', step("Resolve the profile's network")], {
          cwd: root,
          encoding: 'utf8',
          stdio: 'pipe',
          env: { ...process.env, GITHUB_OUTPUT: output, PROFILE: profile, RUNNER_TEMP: temp },
        })
        return Object.fromEntries(
          readFileSync(output, 'utf8')
            .trim()
            .split('\n')
            .map((line) => line.split('=', 2)),
        )
      } finally {
        rmSync(temp, { recursive: true, force: true })
      }
    }

    test('maps each committed profile to its network', { timeout: 120_000 }, () => {
      expect(resolveNetwork('./profiles/e2e-moderato/profile.json')).toEqual({
        network: 'moderato',
        profile: 'profiles/e2e-moderato/profile.json',
      })
      expect(resolveNetwork('profiles/veda-moderato/profile.json')).toEqual({
        network: 'moderato',
        profile: 'profiles/veda-moderato/profile.json',
      })
    })

    test('refuses a path that is not a committed profile', { timeout: 120_000 }, () => {
      expect(() => resolveNetwork('profiles/missing/profile.json')).toThrow()
      expect(() => resolveNetwork('package.json')).toThrow()
    })
  })

  test('summarizes each case and its status', () => {
    const temp = mkdtempSync(join(tmpdir(), 'hosted-e2e-summary-'))
    try {
      mkdirSync(join(temp, 'e2e/.results'), { recursive: true })
      writeFileSync(
        join(temp, 'e2e/.results/2026-01-01T00-00-00.000Z-erc4626-e2e-moderato.json'),
        JSON.stringify({
          schemaVersion: 2,
          selectedCases: ['a', 'b', 'c', 'd'],
          completed: false,
          cases: [
            { id: 'a', status: 'PASS', durationMs: 1500 },
            { id: 'b', status: 'FAIL', durationMs: 2000, failure: 'reverted | twice\nagain' },
            { id: 'c', status: 'BLOCKED', durationMs: 10, blocker: 'needs a top-up' },
          ],
        }),
      )
      const summary = join(temp, 'summary.md')
      execFileSync('bash', ['-c', step('Summarize')], {
        cwd: temp,
        stdio: 'pipe',
        env: {
          ...process.env,
          GITHUB_SHA: 'abcdef0123456789',
          GITHUB_STEP_SUMMARY: summary,
          GROUP: '',
          NETWORK: 'moderato',
          OUTCOME: 'failure',
          PROFILE: 'profiles/e2e-moderato/profile.json',
          VALIDATE_ONLY: 'false',
        },
      })
      expect(readFileSync(summary, 'utf8')).toMatchInlineSnapshot(`
        "## Hosted E2E · moderato · \`profiles/e2e-moderato/profile.json\` · abcdef0

        | Case | Status | Duration | Failure or blocker |
        | --- | --- | ---: | --- |
        | \`a\` | PASS | 1s |  |
        | \`b\` | FAIL | 2s | reverted \\| twice again |
        | \`c\` | BLOCKED | 0s | needs a top-up |
        | \`d\` | NOT RUN | | |

        3 cases: 1 passed, 1 failed, 1 blocked

        The run was interrupted before every selected case ran.
        "
      `)
    } finally {
      rmSync(temp, { recursive: true, force: true })
    }
  })
})

describe('running the Bridge card E2E', { timeout: 30_000 }, () => {
  // Runs the step with a `pnpm` that prints `output` and exits with `code`.
  const runCard = (options: { cardholder: string; code: number; output: string }) => {
    const temp = mkdtempSync(join(tmpdir(), 'hosted-e2e-card-'))
    try {
      mkdirSync(join(temp, 'bin'))
      writeFileSync(
        join(temp, 'bin/pnpm'),
        `#!/usr/bin/env bash\nprintf '%s\\n' ${JSON.stringify(options.output)}\nexit ${options.code}\n`,
        { mode: 0o755 },
      )
      const summary = join(temp, 'summary.md')
      writeFileSync(summary, '')
      let status = 0
      let stdout = ''
      try {
        // As the runner's default shell runs it: bash -e.
        stdout = execFileSync('bash', ['-e', '-c', step('Run the Bridge card E2E')], {
          cwd: temp,
          encoding: 'utf8',
          stdio: 'pipe',
          env: {
            ...process.env,
            CARDHOLDER_PRIVATE_KEY: options.cardholder,
            GITHUB_STEP_SUMMARY: summary,
            PATH: `${join(temp, 'bin')}:${process.env.PATH}`,
            RUNNER_TEMP: temp,
            TEMPO_API_KEY: 'key',
          },
        })
      } catch (error) {
        const failed = error as { status: number; stdout: string }
        status = failed.status
        stdout = failed.stdout
      }
      return { status, stdout, summary: readFileSync(summary, 'utf8') }
    } finally {
      rmSync(temp, { recursive: true, force: true })
    }
  }

  test('passes when the run passes', () => {
    expect(runCard({ cardholder: '0x01', code: 0, output: 'all checks passed' })).toMatchObject({
      status: 0,
      summary: '',
    })
  })

  test('fails as blocked, listing the missing roles, when the run exits 3', () => {
    const result = runCard({
      cardholder: '0x01',
      code: 3,
      output: 'BLOCKED private steps 5-16: router 0x01 is not a callback gateway',
    })
    expect(result.status).toBe(3)
    expect(result.stdout).toContain('::error title=Bridge card E2E blocked::')
    expect(result.summary).toMatchInlineSnapshot(`
      "## Bridge card E2E · moderato · BLOCKED

      - BLOCKED private steps 5-16: router 0x01 is not a callback gateway
      "
    `)
  })

  test('warns when the run skips the Earn steps', () => {
    const result = runCard({
      cardholder: '0x01',
      code: 0,
      output: '[4] Earn steps skipped: see above',
    })
    expect(result.status).toBe(0)
    expect(result.stdout).toContain('::warning title=Earn steps skipped::')
    expect(
      runCard({ cardholder: '0x01', code: 0, output: 'all checks passed' }).stdout,
    ).not.toContain('::warning')
  })

  test('fails on any other failure', () => {
    expect(runCard({ cardholder: '0x01', code: 1, output: 'reverted' })).toMatchObject({
      status: 1,
      summary: '',
    })
  })

  test('reports blocked, without running, when there is no cardholder', () => {
    const result = runCard({ cardholder: '', code: 1, output: 'ran' })
    expect(result.status).toBe(0)
    expect(result.stdout).toContain('::warning title=Bridge card E2E blocked::')
    expect(result.stdout).not.toContain('ran')
    expect(result.summary).toMatchInlineSnapshot(`
      "## Bridge card E2E · moderato · BLOCKED

      No END_USER_PRIVATE_KEY for the cardholder.
      "
    `)
  })
})

/** The shell script of the workflow step with this name, dedented. */
function step(name: string) {
  const lines = workflow.split('\n')
  const start = lines.findIndex((line) => line.trim() === `- name: ${name}`)
  const run = lines.findIndex((line, index) => index > start && /^ +run: \|$/.test(line))
  const indent = /^ */.exec(lines[run]!)![0].length
  const body: string[] = []
  for (const line of lines.slice(run + 1)) {
    if (line.trim() !== '' && /^ */.exec(line)![0].length <= indent) break
    body.push(line.slice(indent + 2))
  }
  return body.join('\n')
}
