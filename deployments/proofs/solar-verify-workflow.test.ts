import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { describe, expect, test } from 'vitest'

const read = (path: string) => readFileSync(new URL(`../../${path}`, import.meta.url), 'utf8')
const workflow = read('.github/workflows/solar-verify.yml')
const full = read('.github/workflows/solar-verify-full.yml')
const pullRequest = read('.github/workflows/pull-request.yml')
const setup = read('.github/actions/solar-verify/action.yml')

describe('solar-verify workflows', () => {
  test('Required / Core requires the pull request check, which always reports', () => {
    expect(pullRequest).toContain(
      '  solar-verify:\n    name: Solar verify\n    permissions:\n      id-token: write\n      contents: read\n    uses: $/.github/workflows/solar-verify.yml\n    with:\n      scope: changed\n',
    )
    expect(pullRequest).toContain('needs: [verify, actions-scan, dependency-scan, solar-verify]')
    expect(pullRequest).toContain('SOLAR_VERIFY_RESULT: ${{ needs.solar-verify.result }}')
    expect(pullRequest).toContain('test "$SOLAR_VERIFY_RESULT" = success')
    expect(workflow).not.toMatch(/^ {4}paths:/m)
  })

  test('a pull request checks the contracts it can affect; other runs check every contract', () => {
    const select = block(
      workflow,
      /^ {8}run: \|$/m,
      workflow.indexOf('name: Select contracts\n        id: plan'),
    )
    expect(select).toContain('if [[ "$SCOPE" == changed && "$EVENT" == pull_request ]]; then')
    expect(select).toContain('solar-verify plan --changed-from HEAD^1')
    expect(select).toContain('solar-verify plan --include-slow')
    expect(workflow).toContain('fetch-depth: 2')
    expect(workflow).toContain("if: ${{ needs.plan.outputs.contracts != '[]' }}")
    expect(workflow).toContain('contract: ${{ fromJSON(needs.plan.outputs.contracts) }}')
    expect(workflow).toContain('fail-fast: false')
    expect(workflow).toContain('run: pnpm solar-verify check --contract "$CONTRACT"')
  })

  test("every run checks every contract's obligations without the solver", () => {
    const build = workflow.slice(
      workflow.indexOf('  build:\n'),
      workflow.indexOf('  obligations:\n'),
    )
    expect(build).not.toContain('if:')
    const obligations = workflow.slice(
      workflow.indexOf('  obligations:\n'),
      workflow.indexOf('  check:\n'),
    )
    expect(obligations).toContain('needs: build\n')
    expect(obligations).not.toContain('if:')
    expect(obligations).toContain('run: pnpm solar-verify check --obligations-only\n')
    expect(obligations).not.toContain('SOLAR_VERIFY_Z3')
    expect(workflow).toContain('needs: [plan, build, obligations, check]')
  })

  test('the full run covers main and a nightly schedule, and is not required', () => {
    expect(full).toMatch(/^ {2}push:\n {4}branches: \[main\]$/m)
    expect(full).toMatch(/^ {2}schedule:\n {4}- cron: /m)
    expect(full).toContain(
      'uses: $/.github/workflows/solar-verify.yml\n    with:\n      scope: all\n',
    )
    expect(pullRequest).not.toContain('solar-verify-full')
  })

  test('builds the pinned commit once per run and caches it by that commit', () => {
    expect(setup).toContain("rev=$(tr -d '[:space:]' < solar-verify.lock)")
    expect(setup).toContain(
      'key: solar-verify-${{ runner.os }}-${{ runner.arch }}-${{ steps.pin.outputs.rev }}',
    )
    expect(setup).toContain('cargo +stable build --release --locked -p solar-verify')
    expect(setup).toContain("fail-on-cache-miss: ${{ inputs.build == 'false' }}")
    expect(workflow).toContain(
      "uses: $/.github/actions/solar-verify\n        with:\n          build: 'false'",
    )
    expect(workflow).toContain('SOLAR_VERIFY: ${{ steps.verifier.outputs.solar-verify }}')
    expect(workflow).toContain('SOLAR_VERIFY_Z3: ${{ steps.verifier.outputs.z3 }}')
    // The Actions scan rejects composite actions that write variable values to GITHUB_ENV or GITHUB_PATH.
    for (const action of [setup, read('.github/actions/z3/action.yml')])
      expect(action).not.toMatch(/GITHUB_(ENV|PATH)/)
    expect(read('solar-verify.lock')).toMatch(/^[0-9a-f]{40}\n$/)
  })

  describe('Result', () => {
    const result = (env: Record<string, string>) =>
      execFileSync(
        'bash',
        ['-c', block(workflow, /^ {8}run: \|$/m, workflow.indexOf('name: Result'))],
        {
          encoding: 'utf8',
          env: { ...process.env, ...env },
          stdio: 'pipe',
        },
      )

    const passed = { OBLIGATIONS_RESULT: 'success', PLAN_RESULT: 'success' }

    test('passes when the change affects no contract and the obligations match', () => {
      expect(result({ ...passed, CONTRACTS: '[]', RESULTS: 'success skipped' })).toContain(
        'affects no contract',
      )
    })

    test('fails when the obligations check does not pass, whatever is selected', () => {
      for (const obligations of ['failure', 'skipped', 'cancelled'])
        for (const [contracts, results] of [
          ['[]', 'success skipped'],
          ['["EarnVault"]', 'success success'],
        ])
          expect(() =>
            result({
              CONTRACTS: contracts!,
              OBLIGATIONS_RESULT: obligations,
              PLAN_RESULT: 'success',
              RESULTS: results!,
            }),
          ).toThrow()
    })

    test('passes with contracts selected only when the build and every check pass', () => {
      const contracts = '["EarnVault","ZoneRouter"]'
      expect(() =>
        result({ ...passed, CONTRACTS: contracts, RESULTS: 'success success' }),
      ).not.toThrow()
      for (const results of ['success failure', 'failure skipped', 'success cancelled'])
        expect(() => result({ ...passed, CONTRACTS: contracts, RESULTS: results })).toThrow()
    })

    test('fails when the contracts could not be selected', () => {
      expect(() =>
        result({
          CONTRACTS: '',
          OBLIGATIONS_RESULT: 'success',
          PLAN_RESULT: 'failure',
          RESULTS: 'skipped skipped',
        }),
      ).toThrow()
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
