import { execFileSync, spawnSync } from 'node:child_process'
import {
  chmodSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, test } from 'vitest'

import { hostedEnvironment, hostedEnvironments } from '../chain/tempo.js'

const workflow = readFileSync(
  new URL('../../.github/workflows/deploy.yml', import.meta.url),
  'utf8',
)
const setupAction = readFileSync(
  new URL('../../.github/actions/setup/action.yml', import.meta.url),
  'utf8',
)

const profiles = (...flags: string[]) =>
  execFileSync(
    'pnpm',
    ['exec', 'tsx', fileURLToPath(new URL('./profiles.ts', import.meta.url)), ...flags],
    { encoding: 'utf8', stdio: 'pipe', env: { ...process.env, GITHUB_OUTPUT: '' } },
  )

describe('deploy workflow', () => {
  test('offers every hosted network and both, Moderato first', () => {
    const options = /^ {6}networks:[\s\S]*?^ {8}options: \[([^\]]*)\]$/m
      .exec(workflow)?.[1]
      ?.split(/,\s*/)
    expect(options?.sort()).toEqual(['both', ...Object.keys(hostedEnvironments)].sort())
    expect(workflow).toContain('["moderato","mainnet"]')
    const recorded = /for network in ([a-z ]+); do/.exec(workflow)?.[1]?.split(' ')
    expect(recorded?.sort()).toEqual(Object.keys(hostedEnvironments).sort())
    // Records are named by network, so the record job finds them nested or flat.
    expect(workflow).toContain('changes-$NETWORK.patch')
    expect(workflow).toContain('-name "changes-$network.patch"')
    expect(workflow).toContain('if [[ -z "${TEMPO_RPC_URL:-}" ]]; then')
    // Resubmission reaches the releases and every profile deploy, and only with broadcast.
    expect(workflow).toContain('RESUBMIT: ${{ inputs.broadcast && inputs.resubmit-verification }}')
    expect(workflow.match(/arguments\+=\(--resubmit-verification\)/g)).toHaveLength(1)
    expect(workflow).toContain('deploy+=(--resubmit-verification)')
    expect(workflow).toContain('ZONE_ADMIN_PRIVATE_KEY: ${{ secrets.ZONE_ADMIN_PRIVATE_KEY }}')
  })

  test('only simulates unless broadcast is chosen', () => {
    expect(/^ {6}broadcast:\n(?: {8}.*\n)*? {8}default: (\w+)$/m.exec(workflow)?.[1]).toBe('false')
  })

  test('gives the keys and RPC credentials only to the steps that send', () => {
    const deploySteps = ['Deploy the releases', 'Deploy the profiles']
    const readers = secretReaders(workflow)
    expect(readers.every(({ indent }) => indent === 10)).toBe(true)
    const stepsReading = (secret: string) =>
      readers.filter((reader) => reader.secret === secret).map(({ step }) => step)
    for (const secret of [
      'DEPLOYER_PRIVATE_KEY',
      'TEMPO_RPC_URL',
      'TEMPO_RPC_USERNAME',
      'TEMPO_RPC_PASSWORD',
    ])
      expect(stepsReading(secret), secret).toEqual(deploySteps)
    expect(stepsReading('ZONE_ADMIN_PRIVATE_KEY')).toEqual(['Deploy the profiles'])
    expect(new Set(readers.map(({ secret }) => secret)).size).toBe(5)
  })

  test('restores no dependency or build cache before the keys are used', () => {
    expect(workflow).toMatch(
      /uses: \$\/\.github\/actions\/setup\n(?: {8,}.*\n)* {10}caches: 'false'\n/,
    )
    expect(workflow).not.toMatch(/uses: [.$]\/\.github\/actions\/(?:solar|forge)-cache/)
    // Every cache the setup action restores or saves is off with caches: 'false'.
    const cacheSteps = setupAction
      .split('\n  steps:\n')[1]!
      .split(/\n(?= {4}- )/)
      .filter((step) =>
        /^ {6}uses: .*(?:actions\/cache|solar-cache|forge-cache)|^ {8}cache: /m.test(step),
      )
    expect(cacheSteps).toHaveLength(6)
    for (const step of cacheSteps) expect(step).toContain("inputs.caches == 'true'")
    // setup-foundry restores and saves ~/.foundry/cache unless its cache input is false.
    expect(cacheSteps.find((step) => step.includes('/setup-foundry@'))).toContain(
      "cache: ${{ inputs.caches == 'true' }}",
    )
  })

  test('runs only from main, in the release environment and hosted-contracts queue', () => {
    expect(workflow).not.toMatch(/^ {2}(?:pull_request|push|schedule|workflow_run)/m)
    expect(workflow.match(/^ {4}if: .*github\.ref == 'refs\/heads\/main'/gm)).toHaveLength(2)
    expect(workflow).toContain('environment: factory-release-${{ matrix.network }}')
    expect(workflow).toContain('group: hosted-contracts-${{ matrix.network }}')
  })

  test('runs the release, records its registry entry, then reconciles every profile', () => {
    const steps = [
      'pnpm release "${arguments[@]}"',
      'pnpm release registry "$RUNNER_TEMP/release.json"',
      'pnpm profiles --network "$NETWORK"',
      'pnpm earn "${deploy[@]}"',
    ].map((step) => workflow.indexOf(step))
    expect(steps.every((index) => index > 0)).toBe(true)
    expect([...steps].sort((a, b) => a - b)).toEqual(steps)
    expect(workflow).toContain('arguments=("$NETWORK" --output "$RUNNER_TEMP/release.json")')
    // A failed release still records the verified releases before it, then fails the step.
    expect(workflow).toContain('pnpm release "${arguments[@]}" || status=$?')
    expect(workflow).toContain('exit "$status"')
    // The release result reaches the summary and the artifact.
    expect(workflow).toContain('if [[ -f "$RUNNER_TEMP/release.json" ]]; then')
    expect(workflow).toContain('${{ runner.temp }}/release.json')
    expect(workflow).not.toMatch(/factory-release\b(?!-\$)|zone-router-release|card-release/)
  })

  test('broadcasts only the commit its reviewed dry run built, checked before any secret or dependency', () => {
    const step = /^ {6}- name: Pin the reviewed commit\n[\s\S]*?(?=^ {6}- )/m.exec(workflow)?.[0]
    expect(step).toBeDefined()
    expect(step).not.toContain('secrets.')
    expect(workflow.indexOf('name: Pin the reviewed commit')).toBeLessThan(
      workflow.indexOf('uses: $/.github/actions/setup'),
    )
    expect(step).toContain('COMMIT: ${{ inputs.commit }}')
    const script = step!.split('run: |\n')[1]!.replace(/^ {10}/gm, '')
    const sha = 'a'.repeat(40)
    const run = (variables: Record<string, string>) =>
      spawnSync('bash', ['-c', script], {
        encoding: 'utf8',
        env: { PATH: process.env.PATH, GITHUB_SHA: sha, ...variables },
      })
    expect(run({ BROADCAST: 'true', COMMIT: sha }).status).toBe(0)
    expect(run({ BROADCAST: 'false', COMMIT: '' }).status).toBe(0)
    const moved = run({ BROADCAST: 'true', COMMIT: 'b'.repeat(40) })
    expect(moved.status).toBe(1)
    expect(moved.stdout).toContain(`main is ${sha}, not the reviewed ${'b'.repeat(40)}`)
    const missing = run({ BROADCAST: 'true', COMMIT: '' })
    expect(missing.status).toBe(1)
    expect(missing.stdout).toContain('A broadcast needs commit')
    // The refusal never offers main's SHA, which would pass without a dry run of it.
    expect(missing.stdout).not.toContain(sha)
    expect(workflow).toContain(`"$BROADCAST" != 'true' && "$JOB_STATUS" == 'success'`)
    // A dry run also refuses a commit main has moved past, so the plan matches what is reviewed.
    expect(run({ BROADCAST: 'false', COMMIT: 'b'.repeat(40) }).status).toBe(1)
  })

  test('replaces the retired release workflows', () => {
    const workflows = readdirSync(new URL('../../.github/workflows/', import.meta.url))
    expect(workflows).not.toContain('bridge-release.yml')
    expect(workflows).not.toContain('zone-router-release.yml')
  })
})

describe('deploy record', () => {
  // The collect and apply commands, as the workflow runs them.
  const line = (pattern: RegExp) => {
    const match = pattern.exec(workflow)?.[0]
    if (!match) throw new Error(`No line matching ${pattern}`)
    return match.trim()
  }
  const intentToAdd = line(/^ +git ls-files -z --others .*$/m)
  const diff = line(/^ +git diff --binary .*$/m).replace(/ > .*$/, ' > "$PATCH"')
  const stage = line(/^ +git add --all -- deployments.*$/m)
  const check = line(/^ +if git diff --cached --quiet .*; then$/m).replace(/^if (.*); then$/, '$1')

  // Fixture repositories ignore the caller's Git config and repository.
  const environment = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith('GIT_')),
  )
  const run = (cwd: string, script: string, variables: Record<string, string> = {}) =>
    execFileSync('bash', ['-euo', 'pipefail', '-c', script], {
      cwd,
      encoding: 'utf8',
      env: {
        ...environment,
        ...variables,
        GIT_AUTHOR_EMAIL: 'test@example.com',
        GIT_AUTHOR_NAME: 'test',
        GIT_COMMITTER_EMAIL: 'test@example.com',
        GIT_COMMITTER_NAME: 'test',
        GIT_CONFIG_GLOBAL: '/dev/null',
        GIT_CONFIG_NOSYSTEM: '1',
      },
    })
  const status = (cwd: string, script: string) => {
    try {
      run(cwd, script)
      return 0
    } catch (error) {
      return (error as { status: number }).status
    }
  }

  const withRepos = (body: (repo: (name: string) => string, root: string) => void) => {
    const root = mkdtempSync(join(tmpdir(), 'deploy record '))
    try {
      body((name) => {
        const dir = join(root, name)
        run(root, 'git init -q "$NAME"', { NAME: name })
        run(dir, 'mkdir -p deployments/core profiles/old profiles/new')
        writeFileSync(join(dir, '.gitignore'), '**/deployment.pending.json\n')
        writeFileSync(join(dir, 'deployments/core/releases.ts'), 'export {}\n')
        writeFileSync(join(dir, 'profiles/old/profile.json'), '{}\n')
        writeFileSync(join(dir, 'profiles/old/deployment.json'), '{"v":1}\n')
        writeFileSync(join(dir, 'profiles/new/profile.json'), '{}\n')
        run(dir, 'git add -A && git commit -qm init')
        return dir
      }, root)
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  }

  const collect = (network: string, patch: string) =>
    run(network, `${intentToAdd}\n${diff}`, { PATCH: patch })
  const apply = (record: string, patch: string) =>
    run(record, `git apply "$PATCH"\n${stage}`, { PATCH: patch })

  test("carries a new profile's first record to the record job", () => {
    withRepos((repo, root) => {
      const network = repo('network')
      writeFileSync(join(network, 'profiles/new/deployment.json'), '{"v":1}\n')
      writeFileSync(join(network, 'profiles/new/deployment.pending.json'), '{}\n')
      const patch = join(root, 'changes.patch')
      collect(network, patch)
      const record = repo('record')
      apply(record, patch)
      expect(status(record, check)).toBe(1)
      expect(run(record, 'git diff --cached --name-only').trim()).toBe(
        'profiles/new/deployment.json',
      )
    })
  })

  test("applies both networks' registry changes, even at the edges of their entries", () => {
    withRepos((repo, root) => {
      const registry = readFileSync(new URL('./releases.ts', import.meta.url), 'utf8')
      const networks = ['moderato', 'mainnet'].map((name) => {
        const dir = repo(name)
        writeFileSync(join(dir, 'deployments/core/releases.ts'), registry)
        run(dir, 'git add -A && git commit -qm registry')
        return dir
      })
      const record = repo('record')
      writeFileSync(join(record, 'deployments/core/releases.ts'), registry)
      run(record, 'git add -A && git commit -qm registry')
      // The last key of mainnet's entry and the first of moderato's, two lines apart.
      const edit = (dir: string, from: RegExp, to: string) =>
        writeFileSync(
          join(dir, 'deployments/core/releases.ts'),
          readFileSync(join(dir, 'deployments/core/releases.ts'), 'utf8').replace(from, to),
        )
      edit(
        networks[0]!,
        /(moderato: \{\n {4}earn: getAddress\(')[^']+/,
        `$1${'0x'.padEnd(42, 'a')}`,
      )
      edit(
        networks[1]!,
        /(mainnet: \{[\s\S]*? {4}zoneCardEndpoint: )null/,
        `$1getAddress('${'0x'.padEnd(42, 'b')}')`,
      )
      for (const [index, dir] of networks.entries())
        collect(dir, join(root, `changes-${index}.patch`))
      for (const index of [0, 1]) apply(record, join(root, `changes-${index}.patch`))
      const recorded = readFileSync(join(record, 'deployments/core/releases.ts'), 'utf8')
      expect(recorded).toContain(`earn: getAddress('${'0x'.padEnd(42, 'a')}')`)
      expect(recorded).toContain(`zoneCardEndpoint: getAddress('${'0x'.padEnd(42, 'b')}')`)
    })
  })

  test('carries a release change when no record changed, and reports nothing on an unchanged tree', () => {
    withRepos((repo, root) => {
      const network = repo('network')
      run(network, 'git rm -q profiles/old/deployment.json && git commit -qm "no records"')
      writeFileSync(join(network, 'deployments/core/releases.ts'), 'export const changed = 1\n')
      const patch = join(root, 'changes.patch')
      collect(network, patch)
      const record = repo('record')
      apply(record, patch)
      expect(status(record, check)).toBe(1)
      expect(run(record, 'git diff --cached --name-only').trim()).toBe(
        'deployments/core/releases.ts',
      )
      const unchanged = repo('unchanged')
      expect(status(unchanged, `${stage}\n${check}`)).toBe(0)
    })
  })
})

describe('profiles --network', () => {
  test.each(Object.keys(hostedEnvironments))(
    'lists exactly the %s profiles',
    { timeout: 30_000 },
    (network) => {
      // A network may have no committed profile; its listing is then empty, not an error.
      const committed = readdirSync(new URL('../../profiles/', import.meta.url), {
        withFileTypes: true,
      })
        .filter((entry) => entry.isDirectory())
        .map((entry) => `profiles/${entry.name}/profile.json`)
        .filter((path) => {
          const { chainId } = JSON.parse(
            readFileSync(new URL(`../../${path}`, import.meta.url), 'utf8'),
          ) as { chainId: number }
          return hostedEnvironment(chainId)?.id === network
        })
      const listed = JSON.parse(profiles('--network', network)) as { path: string }[]
      expect(listed.map(({ path }) => path).sort()).toEqual(committed.sort())
    },
  )

  test('lists a profile whose record a release outdated', { timeout: 30_000 }, () => {
    const root = mkdtempSync(join(tmpdir(), 'profiles-network-'))
    try {
      const folder = join(root, 'profiles', 'e2e-moderato')
      cpSync(fileURLToPath(new URL('../../profiles/e2e-moderato/', import.meta.url)), folder, {
        recursive: true,
      })
      const recordPath = join(folder, 'deployment.json')
      const record = JSON.parse(readFileSync(recordPath, 'utf8')) as Record<string, unknown>
      writeFileSync(
        recordPath,
        JSON.stringify({ ...record, deploymentIntentHash: `0x${'00'.repeat(32)}` }),
      )
      expect(() => profiles('--profiles', join(root, 'profiles'))).toThrow()
      expect(
        JSON.parse(profiles('--profiles', join(root, 'profiles'), '--network', 'moderato')),
      ).toEqual([
        {
          id: 'e2e-moderato',
          path: 'profiles/e2e-moderato/profile.json',
          rpcUrl: hostedEnvironments.moderato.rpcUrl,
        },
      ])
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })

  test('refuses an unknown network and --matrix with --network', { timeout: 30_000 }, () => {
    expect(() => profiles('--network', 'devnet')).toThrow('--network must be one of')
    expect(() => profiles('--matrix', '--network', 'moderato')).toThrow('separate modes')
  })
})

describe('deploy resume', () => {
  const script = (name: string) => {
    const step = new RegExp(
      `^ {6}- name: ${name}\\n[\\s\\S]*?(?=^ {6}- |^ {2}\\S|(?![\\s\\S]))`,
      'm',
    ).exec(workflow)?.[0]
    if (!step) throw new Error(`No step named ${name}`)
    return step.split('run: |\n')[1]!.replace(/^ {10}/gm, '')
  }
  const bash = (cwd: string, body: string, variables: Record<string, string>) =>
    spawnSync('bash', ['-c', body], {
      cwd,
      encoding: 'utf8',
      env: { PATH: process.env.PATH, ...variables },
    })
  const withDir = (body: (root: string) => void) => {
    const root = mkdtempSync(join(tmpdir(), 'deploy resume '))
    try {
      body(root)
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  }
  const write = (path: string, content: string) => {
    mkdirSync(dirname(path), { recursive: true })
    writeFileSync(path, content)
  }

  test('keeps resume state in run artifacts, never the Actions cache', () => {
    expect(workflow).not.toContain('actions/cache')
    expect(workflow).not.toContain('restore-keys')
    expect(workflow).toContain('name: resume-state-${{ matrix.network }}-${{ github.run_attempt }}')
    expect(workflow).toContain('name: ${{ steps.resume.outputs.artifact }}')
    expect(workflow).toContain('run-id: ${{ steps.resume.outputs.run }}')
    // The record job's download takes only the deploy artifacts, not the resume state.
    expect('resume-state-moderato-1'.startsWith('deploy-')).toBe(false)
    expect(workflow).toContain('pattern: deploy-*')
  })

  test('resumes from its own attempt, the named run, or the latest that saved state', () => {
    withDir((root) => {
      const find = script('Find the resume run')
      const repository = 'tempoxyz/contracts'
      const deploy = `.github/workflows/deploy.yml main workflow_dispatch ${repository} abc123`
      // A stand-in gh: SAVED_<id> lists a run's saved attempts, EARLIER and EARLIER_<page> the
      // dispatch runs on each page (OLD_<id> dates one past retention), ORIGIN a run lookup, COMPARE
      // where its commit stands against main, and FAIL_<kind> makes that lookup fail.
      write(
        join(root, 'bin/gh'),
        [
          '#!/usr/bin/env bash',
          'case "$2" in',
          '  */artifacts*) [[ -z "$FAIL_ARTIFACTS" ]] || exit 1; id=${2#*runs/}; id=${id%%/*}; v="SAVED_$id"',
          '    for attempt in ${!v}; do echo "resume-state-moderato-$attempt"; done ;;',
          '  */workflows/deploy.yml/runs*) [[ -z "$FAIL_LIST" ]] || exit 1; page=${2##*page=}',
          '    v=EARLIER; [[ "$page" == 1 ]] || v="EARLIER_$page"',
          '    for id in ${!v}; do o="OLD_$id"; d=2999-01-01T00:00:00Z; [[ -z "${!o}" ]] || d=2000-01-01T00:00:00Z; echo "$id $d"; done ;;',
          '  */compare/abc123...refs/heads/main) [[ -z "$FAIL_COMPARE" ]] || exit 1; echo "${COMPARE:-ahead}" ;;',
          '  *) [[ -z "$FAIL_ORIGIN" ]] || exit 1; echo "$ORIGIN" ;;',
          'esac',
          '',
        ].join('\n'),
      )
      chmodSync(join(root, 'bin/gh'), 0o755)
      const run = (variables: Record<string, string>) => {
        const output = join(root, 'output')
        writeFileSync(output, '')
        const result = spawnSync('bash', ['-c', find], {
          cwd: root,
          encoding: 'utf8',
          env: {
            PATH: `${join(root, 'bin')}:${process.env.PATH}`,
            GITHUB_REPOSITORY: repository,
            GITHUB_RUN_ID: '200',
            GITHUB_RUN_ATTEMPT: '1',
            GITHUB_OUTPUT: output,
            NETWORK: 'moderato',
            RESUME_RUN: '',
            EARLIER: '',
            ORIGIN: deploy,
            ...variables,
          },
        })
        return {
          status: result.status,
          stdout: result.stdout,
          output: readFileSync(output, 'utf8'),
        }
      }
      const resumes = (id: number, attempt: number) => ({
        status: 0,
        output: `run=${id}\nartifact=resume-state-moderato-${attempt}\n`,
      })

      // A new dispatch takes the latest attempt of the latest earlier run that saved state,
      // skipping those that did not and runs not earlier than itself.
      expect(run({ EARLIER: '210 190 180 170', SAVED_210: '1', SAVED_180: '2 10' })).toMatchObject(
        resumes(180, 10),
      )
      // It reads every page of earlier runs, not just the first.
      expect(run({ EARLIER: '190 180', EARLIER_2: '170 160', SAVED_160: '1' })).toMatchObject(
        resumes(160, 1),
      )
      // Runs past artifact retention are not searched.
      expect(run({ EARLIER: '190 180', OLD_180: '1', SAVED_180: '1' })).toMatchObject({
        status: 0,
        output: '',
      })
      expect(
        run({ EARLIER: '190', EARLIER_2: '170 160', OLD_170: '1', SAVED_160: '1' }),
      ).toMatchObject({ status: 0, output: '' })
      const fresh = run({ EARLIER: '190 180' })
      expect(fresh).toMatchObject({ status: 0, output: '' })
      expect(fresh.stdout).toContain('No earlier Deploy run saved resume state for moderato')
      // none starts fresh; a named run wins over the latest, and must have saved state.
      expect(run({ RESUME_RUN: 'none', EARLIER: '180', SAVED_180: '1' })).toMatchObject({
        status: 0,
        output: '',
      })
      expect(
        run({ RESUME_RUN: '100', SAVED_100: '3', EARLIER: '180', SAVED_180: '1' }),
      ).toMatchObject(resumes(100, 3))
      const empty = run({ RESUME_RUN: '100', EARLIER: '180', SAVED_180: '1' })
      expect(empty).toMatchObject({ status: 1, output: '' })
      expect(empty.stdout).toContain('Run 100 saved no resume state for moderato')
      // A rerun takes its own earlier attempt first, even when dispatched with resume-run.
      expect(
        run({ GITHUB_RUN_ATTEMPT: '2', SAVED_200: '1', SAVED_100: '1', RESUME_RUN: '100' }),
      ).toMatchObject(resumes(200, 1))
      // A rerun whose earlier attempts saved nothing falls back like a new dispatch.
      expect(run({ GITHUB_RUN_ATTEMPT: '2', RESUME_RUN: '100', SAVED_100: '1' })).toMatchObject(
        resumes(100, 1),
      )
      expect(run({ GITHUB_RUN_ATTEMPT: '2', EARLIER: '180', SAVED_180: '1' })).toMatchObject(
        resumes(180, 1),
      )

      // A failed lookup stops the job rather than starting without state or picking the wrong run.
      for (const [variables, message] of [
        [
          { EARLIER: '180', SAVED_180: '1', FAIL_LIST: '1' },
          'Could not list the earlier Deploy runs',
        ],
        [
          { EARLIER: '190 180', SAVED_180: '1', FAIL_ARTIFACTS: '1' },
          'Could not list the artifacts of run 190',
        ],
        [
          { GITHUB_RUN_ATTEMPT: '2', SAVED_200: '1', FAIL_ARTIFACTS: '1' },
          'Could not list the artifacts of run 200',
        ],
        [
          { RESUME_RUN: '100', SAVED_100: '1', FAIL_ARTIFACTS: '1' },
          'Could not list the artifacts of run 100',
        ],
        [{ RESUME_RUN: '100', SAVED_100: '1', FAIL_ORIGIN: '1' }, 'Could not look up run 100'],
        [
          { RESUME_RUN: '100', SAVED_100: '1', FAIL_COMPARE: '1' },
          'Could not check that run 100 built a commit on main',
        ],
      ] as [Record<string, string>, string][]) {
        const failed = run(variables)
        expect(failed, message).toMatchObject({ status: 1, output: '' })
        expect(failed.stdout).toContain(message)
      }

      for (const origin of [
        `.github/workflows/pull-request.yml main pull_request ${repository} abc123`,
        `.github/workflows/deploy.yml feature workflow_dispatch ${repository} abc123`,
        '.github/workflows/deploy.yml main workflow_dispatch someone/contracts abc123',
      ]) {
        for (const variables of [
          { RESUME_RUN: '100', SAVED_100: '1' },
          { EARLIER: '180', SAVED_180: '1' },
        ] as Record<string, string>[]) {
          const refused = run({ ...variables, ORIGIN: origin })
          expect(refused, origin).toMatchObject({ status: 1, output: '' })
          expect(refused.stdout).toContain('is not a Deploy run dispatched from main')
        }
      }
      // A run on a tag named main whose commit is not on the main branch is refused.
      for (const status of ['diverged', 'behind']) {
        for (const variables of [
          { RESUME_RUN: '100', SAVED_100: '1' },
          { EARLIER: '180', SAVED_180: '1' },
        ] as Record<string, string>[]) {
          const refused = run({ ...variables, COMPARE: status })
          expect(refused, status).toMatchObject({ status: 1, output: '' })
          expect(refused.stdout).toContain('which is not on main')
        }
      }
      expect(run({ RESUME_RUN: '100', SAVED_100: '1', COMPARE: 'identical' })).toMatchObject(
        resumes(100, 1),
      )
      const malformed = run({ RESUME_RUN: '100 --method DELETE' })
      expect(malformed).toMatchObject({ status: 1, output: '' })
      expect(malformed.stdout).toContain('resume-run must be a run ID or none')
    })
  })

  test('checks the resume run before broadcasting anything', () => {
    const find = workflow.indexOf('- name: Find the resume run')
    expect(find).toBeGreaterThan(-1)
    expect(find).toBeLessThan(workflow.indexOf('- name: Deploy the releases'))
    expect(find).toBeLessThan(workflow.indexOf('- name: Download the resume state'))
  })

  test('saves no state from an attempt that stopped before restoring its resume run', () => {
    expect(workflow).toContain(
      "if: ${{ always() && inputs.broadcast && (!steps.resume.outputs.run || steps.restore.outcome == 'success') }}",
    )
    expect(workflow).toContain("if: ${{ always() && steps.collect.outcome == 'success' }}")
  })

  test('saves the resume state and restores only JSON objects at its paths', () => {
    const collect = script('Collect profile resume state')
    const restore = script('Restore profile resume state')
    const pending = '{"profileId":"veda-moderato"}\n'
    const receipt = '{"transactions":[]}\n'
    const stage = (root: string) => {
      const source = join(root, 'source')
      write(join(source, 'profiles/veda-moderato/deployment.pending.json'), pending)
      write(join(source, 'profiles/veda-moderato/deployment.json'), '{}\n')
      write(join(source, '.earn/external/x-1/deployment.pending.json'), pending)
      write(join(source, 'broadcast/x-1/Deploy.s.sol/42431/run-latest.json'), receipt)
      write(join(source, 'src/Earn.sol'), 'contract Earn {}\n')
      const temp = join(root, 'temp')
      expect(bash(source, collect, { RUNNER_TEMP: temp }).status).toBe(0)
      // The download takes the one artifact by name, which extracts straight into its path.
      const artifact = join(temp, 'resume')
      cpSync(join(temp, 'resume-state'), artifact, { recursive: true })
      return { temp, artifact }
    }
    const restoreInto = (root: string, temp: string) => {
      const workspace = join(root, 'workspace')
      mkdirSync(workspace, { recursive: true })
      const result = bash(workspace, restore, {
        RUNNER_TEMP: temp,
        GITHUB_WORKSPACE: workspace,
        RESUME_RUN: '180',
        ARTIFACT: 'resume-state-moderato-10',
      })
      return { workspace, ...result }
    }

    withDir((root) => {
      const { temp } = stage(root)
      const { workspace, status, stdout } = restoreInto(root, temp)
      expect(status, stdout).toBe(0)
      expect(stdout).toContain('Restored 3 files from resume-state-moderato-10 of run 180.')
      expect(
        readFileSync(join(workspace, 'profiles/veda-moderato/deployment.pending.json'), 'utf8'),
      ).toBe(pending)
      expect(
        readFileSync(join(workspace, '.earn/external/x-1/deployment.pending.json'), 'utf8'),
      ).toBe(pending)
      expect(
        readFileSync(join(workspace, 'broadcast/x-1/Deploy.s.sol/42431/run-latest.json'), 'utf8'),
      ).toBe(receipt)
      expect(existsSync(join(workspace, 'profiles/veda-moderato/deployment.json'))).toBe(false)
      expect(existsSync(join(workspace, 'src'))).toBe(false)
    })

    const refuses = (change: (artifact: string) => void, message: string) =>
      withDir((root) => {
        const { temp, artifact } = stage(root)
        change(artifact)
        const { workspace, status, stdout } = restoreInto(root, temp)
        expect(status, message).toBe(1)
        expect(stdout).toContain(message)
        expect(readdirSync(workspace)).toEqual([])
      })
    refuses(
      (artifact) => write(join(artifact, 'profiles/veda-moderato/deployment.json'), '{}\n'),
      'Unexpected file in the resume state: profiles/veda-moderato/deployment.json',
    )
    refuses(
      (artifact) => write(join(artifact, 'broadcast/x-1/run.sh'), 'echo\n'),
      'Unexpected file in the resume state: broadcast/x-1/run.sh',
    )
    refuses(
      (artifact) => write(join(artifact, '.earn/external/x-1/deployment.pending.json'), 'not json'),
      'Not a JSON object in the resume state: .earn/external/x-1/deployment.pending.json',
    )
    refuses(
      (artifact) => write(join(artifact, 'broadcast/x-1/run-latest.json'), '[]'),
      'Not a JSON object in the resume state: broadcast/x-1/run-latest.json',
    )
    refuses(
      (artifact) => write(join(artifact, 'broadcast/x-1/run-latest.json'), '[] {}'),
      'Not a JSON object in the resume state: broadcast/x-1/run-latest.json',
    )
    refuses(
      (artifact) => write(join(artifact, 'broadcast/x-1/run-latest.json'), '{} {}'),
      'Not a JSON object in the resume state: broadcast/x-1/run-latest.json',
    )
    refuses(
      (artifact) => symlinkSync('/etc/passwd', join(artifact, 'broadcast/x-1/link.json')),
      'holds something other than files and directories',
    )

    withDir((root) => {
      const { workspace, status, stdout } = restoreInto(root, join(root, 'temp'))
      expect(status).toBe(1)
      expect(stdout).toContain('The resume state of run 180 did not download')
      expect(readdirSync(workspace)).toEqual([])
    })
  })
})

/** Every secret the workflow reads, with its line's indent and the step whose env holds it. */
function secretReaders(text: string) {
  const lines = text.split('\n')
  return lines.flatMap((line, index) => {
    const match = /^( *)[A-Z_]+: .*\bsecrets\.([A-Z_]+)/.exec(line)
    if (!match) return []
    const step = lines
      .slice(0, index)
      .reverse()
      .find((previous) => /^ {6}- name: /.test(previous))
    return [
      { indent: match[1]!.length, secret: match[2]!, step: step?.trim().slice('- name: '.length) },
    ]
  })
}
