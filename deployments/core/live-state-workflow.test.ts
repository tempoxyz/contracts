import { readFileSync } from 'node:fs'
import { describe, expect, test } from 'vitest'

import { hostedEnvironments } from '../chain/tempo.js'

const workflow = readFileSync(
  new URL('../../.github/workflows/live-state.yml', import.meta.url),
  'utf8',
)

describe('live-state workflow', () => {
  test('runs nightly and by hand from main, on every hosted network', () => {
    expect(workflow).toMatch(/^on:\n {2}schedule:\n {4}- cron: '[^']+'\n {2}workflow_dispatch:\n/m)
    expect(workflow).toContain("if: github.ref == 'refs/heads/main'")
    const networks = /^ {8}network: \[([^\]]*)\]$/m.exec(workflow)?.[1]?.split(/,\s*/)
    expect(networks?.sort()).toEqual(Object.keys(hostedEnvironments).sort())
    expect(workflow).toContain('fail-fast: false')
  })

  test('reads only: no secret, environment, write permission, or signer', () => {
    expect(workflow).not.toMatch(/secrets\.|environment:|PRIVATE_KEY/)
    expect(workflow.match(/: write$/gm)).toEqual([': write'])
    expect(workflow).toContain('permissions:\n      id-token: write\n      contents: read\n')
    expect(workflow).toContain('persist-credentials: false')
  })

  test('fetches the record history and reports to the job summary', () => {
    expect(workflow).toContain('fetch-depth: 0')
    expect(workflow).toContain(
      'run: pnpm live-state --network "$NETWORK" --summary "$GITHUB_STEP_SUMMARY"',
    )
  })
})
