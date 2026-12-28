import { cpSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, test, vi } from 'vitest'

import { main } from './cli.js'
import { parseArguments } from './cli-arguments.js'
import { loadEarnProfile, loadEarnProfileBundle, loadEarnProfileForEnvironment } from './bundle.js'
import {
  componentDeploymentIntentHashes,
  deploymentIntentHash,
  profileFactoryDeploymentId,
} from './profile.js'
import { loadPendingDeployment, savePendingDeployment } from './pending.js'

describe('earn CLI', () => {
  test('help shows only the requested command and distinguishes a deposit quote from a broadcast', async () => {
    async function help(command: string) {
      const output = { log: vi.fn(), warn: vi.fn() }
      await main([command, '--help'], output)
      return String(output.log.mock.calls[0]![0]).trim().split('\n')
    }
    const plan = await help('plan')
    expect(plan).toHaveLength(1)
    expect(plan[0]).toContain('pnpm earn plan <profile.json>')
    expect(plan[0]).not.toContain('--watch')
    expect((await help('deploy'))[0]).toContain('--watch')
    expect((await help('status'))[0]).not.toContain('--rpc-url')
    const deposit = await help('deposit')
    expect(deposit).toHaveLength(2)
    expect(deposit[0]).not.toMatch(/--broadcast|--skip-/)
    expect(deposit[1]).toContain('--broadcast')
    expect(deposit[1]).toContain('--skip-zone')

    // Parse both forms without opening a profile or invoking any deployment action.
    for (const command of ['plan', 'status', 'deploy', 'verify', 'deposit'] as const) {
      for (const line of await help(command)) {
        for (const form of [line, line.replace(/\[[^\]]*\]/g, '')]) {
          const args = form
            .split('pnpm earn ')[1]!
            .replaceAll('[', '')
            .replaceAll(']', '')
            .replace(/<bps>|<amount>/g, '1')
            .replace(/<[^>]+>/g, 'missing-profile.json')
            .trim()
            .split(/\s+/)
          expect(args.slice(0, 2)).toEqual([command, 'missing-profile.json'])
          expect(() => parseArguments(command, args.slice(2))).not.toThrow()
        }
      }
    }
  })

  // An unset shell variable must fail instead of silently defaulting the receiver to the depositor.
  test('rejects an empty option value', async () => {
    await expect(
      main(['deposit', 'profile.json', '--assets', '1', '--receiver', ''], console, '/'),
    ).rejects.toThrow('--receiver requires a value')
    await expect(
      main(['access', '--', '--earn-file=', 'status', `0x${'1'.repeat(40)}`], console, '/'),
    ).rejects.toThrow('--earn-file requires a value')
  })

  test.each(['deploy', 'verify'])('accepts explicit verifier repair on %s', async (command) => {
    await expect(
      main([command, 'missing-profile.json', '--resubmit-verification']),
    ).rejects.toThrow('ENOENT')
  })

  test.each(['plan', 'status', 'deposit'])('refuses verifier repair on %s', async (command) => {
    await expect(
      main([command, 'missing-profile.json', '--resubmit-verification']),
    ).rejects.toThrow('--resubmit-verification is supported only by deploy or verify')
  })

  test('accepts --skip-zone only on verify', async () => {
    await expect(main(['deploy', 'profile.json', '--skip-zone'], console, '/')).rejects.toThrow(
      '--skip-zone is supported only by verify or deposit --broadcast',
    )
  })
})

test.each([
  ['plan', 'without a signer', ''],
  ['status', 'without a signer', ''],
  ['plan', 'under another key', `0x${'2'.repeat(64)}`],
  ['status', 'under another key', `0x${'2'.repeat(64)}`],
])('%s reads a pending deployment %s', async (command, _signer, key) => {
  const root = mkdtempSync(join(tmpdir(), 'signer-free-cli-'))
  try {
    const folder = join(root, 'profiles', 'pending-cli')
    mkdirSync(folder, { recursive: true })
    const path = join(folder, 'profile.json')
    writeFileSync(
      path,
      JSON.stringify({
        version: 1,
        id: 'pending-cli',
        chainId: 4217,
        owner: `0x${'2'.repeat(40)}`,
        engine: { kind: 'veda', address: `0x${'3'.repeat(40)}` },
      }),
    )
    const profile = loadEarnProfileForEnvironment(path, {
      DEPLOYER_PRIVATE_KEY: `0x${'1'.repeat(64)}`,
    })
    savePendingDeployment(path, profile, loadPendingDeployment(path, profile))
    vi.stubEnv('DEPLOYER_PRIVATE_KEY', key)
    vi.stubEnv('TEMPO_RPC_URL', '')
    const output = { log: vi.fn(), warn: vi.fn() }
    await main([command, path, '--json'], output, '/')
    const result = JSON.parse(output.log.mock.calls[0]![0])
    expect(result.deploymentId).toBe('pending-cli')
    if (command === 'plan') expect(result.resolved.deployer).toBe(profile.deployer)
  } finally {
    vi.unstubAllEnvs()
    rmSync(root, { recursive: true, force: true })
  }
})

test('rejects 10000 slippage bps at the CLI boundary, while 9999 proceeds to profile loading', async () => {
  await expect(
    main(['deposit', 'missing-profile.json', '--assets', '1', '--slippage-bps', '10000']),
  ).rejects.toThrow('0 through 9999')
  await expect(
    main(['deposit', 'missing-profile.json', '--assets', '1', '--slippage-bps', '9999']),
  ).rejects.toThrow('ENOENT')
})

test.each(['plan', 'status'])(
  '%s requires separate trusted identity for an unknown hosted profile',
  async (command) => {
    const root = mkdtempSync(join(tmpdir(), 'trusted-identity-cli-'))
    try {
      const knownDirectory = fileURLToPath(
        new URL('../../profiles/veda-moderato/', import.meta.url),
      )
      const folder = join(root, 'profiles', 'external-cli')
      cpSync(knownDirectory, folder, { recursive: true })
      const path = join(folder, 'profile.json')
      const authored = JSON.parse(readFileSync(path, 'utf8'))
      authored.id = 'external-cli'
      writeFileSync(path, JSON.stringify(authored))
      const known = loadEarnProfileBundle(join(knownDirectory, 'profile.json'))
      const trusted = { deployer: known.profile.deployer, factories: known.profile.factories }
      const expected = loadEarnProfile(path, trusted)
      const recordPath = join(folder, 'deployment.json')
      writeFileSync(
        recordPath,
        JSON.stringify({
          ...known.record,
          deploymentId: expected.id,
          deploymentIntentHash: deploymentIntentHash(expected),
          componentDeploymentIntentHashes: componentDeploymentIntentHashes(expected),
          source: {
            ...known.record.source,
            factoryDeploymentId: profileFactoryDeploymentId(expected),
          },
        }),
      )
      const identityPath = join(root, 'reviewed-identity.json')
      writeFileSync(identityPath, JSON.stringify(trusted))
      vi.stubEnv('DEPLOYER_PRIVATE_KEY', '')
      vi.stubEnv('TEMPO_RPC_URL', '')
      const output = { log: vi.fn(), warn: vi.fn() }
      await expect(main([command, path, '--json'], output, '/')).rejects.toThrow(
        'cannot approve itself',
      )
      await expect(
        main([command, path, '--trusted-identity', recordPath, '--json'], output, '/'),
      ).rejects.toThrow('not a deployment record')
      await main([command, path, '--trusted-identity', identityPath, '--json'], output, '/')
      expect(JSON.parse(output.log.mock.calls[0]![0]).deploymentId).toBe(expected.id)
    } finally {
      vi.unstubAllEnvs()
      rmSync(root, { recursive: true, force: true })
    }
  },
)
