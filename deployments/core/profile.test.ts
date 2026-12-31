import { readdirSync } from 'node:fs'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

import { describe, expect, test } from 'vitest'
import { getAddress } from 'viem'

import { assertNoPublicFixtureAuthority } from './deploy.js'
import { accessMembers } from '../modules/earn/access-policy/membership.js'
import { loadEarnProfile, loadEarnProfileBundle } from './bundle.js'
import {
  authoredProfile,
  componentDeploymentIntentHashes,
  deploymentIntentHash,
  parseEarnDeploymentProfile as parseProfile,
  profileCapabilities,
  engineAddress,
  privilegedPrincipals,
} from './profile.js'
import { engineDefinitions } from '../modules/earn/engines/index.js'
import rewardExample from './testdata/profiles/example-rewards-moderato/profile.json' with { type: 'json' }

const address = (suffix: string) => getAddress(`0x${suffix.padStart(40, '0')}`) as `0x${string}`
const deployer = address('3')
const factories = { earn: address('4'), erc4626Engine: address('1') }

const boostRewards = {
  startTimestamp: 1_900_000_000,
  endTimestamp: 1_900_000_120,
  intervalSeconds: 60,
  targetAnnualRateBps: 300,
  perUserPrincipalCapAssets: '1000000',
  totalPrincipalCapAssets: '10000000',
  treasury: address('7'),
  funding: {
    wallet: address('17'),
  },
}

const generic = {
  version: 1,
  id: 'generic-erc4626',
  chainId: 4217,
  owner: address('5'),
  engine: {
    kind: 'erc4626',
    venue: address('2'),
  },
  core: {
    migrationMode: 'OperatorEnabled',
  },
}

function parseEarnDeploymentProfile(
  value: Record<string, unknown>,
  options: Parameters<typeof parseProfile>[1] = {},
) {
  return parseProfile(value, { deployer, factories, ...options })
}

describe('Earn deployment profile', () => {
  test('the documented rewards profile round-trips through the deployment parser', () => {
    const path = fileURLToPath(
      new URL(`./testdata/profiles/${rewardExample.id}/profile.json`, import.meta.url),
    )
    expect(authoredProfile(loadEarnProfile(path, { deployer, factories }))).toEqual(rewardExample)
  })

  const { targetYield: target, boostRewards: boost } = rewardExample
  test.each([
    [
      'benchmark clamp',
      { targetYield: { ...target, annualRate: { ...target.annualRate, maxBps: 900 } } },
    ],
    [
      'funding split',
      {
        targetYield: {
          ...target,
          funding: [{ wallet: address('78'), upToAnnualRate: { bps: 200 } }, target.funding[1]!],
        },
      },
    ],
    ['boost rate', { boostRewards: { ...boost, targetAnnualRateBps: 400 } }],
    ['principal cap', { boostRewards: { ...boost, perUserPrincipalCapAssets: '100000000' } }],
  ] as const)('changing the %s does not identify a new deployment', (_, change) => {
    const original = parseEarnDeploymentProfile(rewardExample)
    const revised = parseEarnDeploymentProfile({ ...rewardExample, ...change })
    expect(deploymentIntentHash(revised)).toBe(deploymentIntentHash(original))
    expect(componentDeploymentIntentHashes(revised)).toEqual(
      componentDeploymentIntentHashes(original),
    )
  })

  test.each([
    ['treasury', { treasury: address('20') }],
    ['claim deadline', { endTimestamp: boost.endTimestamp - boost.intervalSeconds }],
  ] as const)('changing the %s changes only the boost component', (_, change) => {
    const original = parseEarnDeploymentProfile(rewardExample)
    const revised = parseEarnDeploymentProfile({
      ...rewardExample,
      boostRewards: { ...boost, ...change },
    })
    const { boostRewards: oldBoost, ...oldOthers } = componentDeploymentIntentHashes(original)
    const { boostRewards: newBoost, ...newOthers } = componentDeploymentIntentHashes(revised)
    expect(newBoost).not.toBe(oldBoost)
    expect(newOthers).toEqual(oldOthers)
    expect(deploymentIntentHash(revised)).not.toBe(deploymentIntentHash(original))
  })

  test.each([
    [
      { targetYield: { ...target, funding: [...target.funding].reverse() } },
      'end with exactly one remainder',
    ],
    [
      {
        targetYield: {
          ...target,
          funding: [
            ...target.funding.slice(0, 1),
            { wallet: target.funding[0]!.wallet, remainder: true },
          ],
        },
      },
      'Duplicate',
    ],
    [
      {
        boostRewards: {
          ...boost,
          startTimestamp: boost.startTimestamp + 30,
          endTimestamp: boost.endTimestamp + 30,
        },
      },
      'align to targetYield intervals',
    ],
    [
      { boostRewards: { ...boost, endTimestamp: target.endTimestamp + boost.intervalSeconds } },
      'end no earlier than boostRewards',
    ],
  ] as const)('rejects invalid funding or schedule boundaries %#', (change, reason) => {
    expect(() => parseEarnDeploymentProfile({ ...rewardExample, ...change })).toThrow(reason)
  })

  test('derives complete Zone policy membership without owner, deployer, or distributor', () => {
    const profile = parseEarnDeploymentProfile({
      ...generic,
      id: 'protected-zone',
      core: {
        ...generic.core,
        fees: {
          fixed: [{ recipient: address('6'), rateBps: 20 }],
          protectedFixed: {
            recipient: address('7'),
            rateBps: 10,
            distributor: address('8'),
            updateDelaySeconds: '86400',
          },
        },
      },
      zone: {
        id: 2,
        enableEarnShare: true,
        router: {
          privateAsset: address('a'),
          pool: address('b'),
          customerId: `0x${'c'.repeat(64)}`,
        },
      },
      tip403PolicyId: '469',
      boostRewards: { ...boostRewards, treasury: address('16') },
    })
    const members = accessMembers(profile, {
      earnVault: address('e'),
      earnFees: address('f'),
      earnRouter: address('10'),
      zonePortal: address('11'),
      zoneMessenger: address('12'),
      zoneSequencer0: address('13'),
      zoneSequencer1: address('15'),
      zoneOutbox: address('14'),
      zoneFeeRecipient: address('17'),
    })
    expect(members).toEqual(
      expect.arrayContaining([
        address('6'),
        address('7'),
        address('e'),
        address('f'),
        address('10'),
        address('11'),
        address('12'),
        address('13'),
        address('15'),
        address('14'),
        address('16'),
        address('17'),
      ]),
    )
    expect(members).not.toContain(address('3'))
    expect(members).not.toContain(address('5'))
    expect(members).not.toContain(address('8'))
  })

  test('rejects a builtin TIP-403 policy', () => {
    expect(() =>
      parseEarnDeploymentProfile({
        ...generic,
        tip403PolicyId: '1',
      }),
    ).toThrow('reusable uint64')
  })

  test('advertises only the exits its engine declares', () => {
    const profile = parseEarnDeploymentProfile(generic)
    const engine = engineDefinitions[profile.engine.kind]
    const declared = engine.capabilities
    engine.capabilities = {
      inKindDeposit: false,
      redeem: false,
      boundedRedeem: false,
      exactWithdraw: false,
      asyncRedeem: true,
    }
    try {
      const advertised = profileCapabilities(profile)
      expect(advertised).toMatchObject({ deposit: true, ...engine.capabilities })
      expect(Object.keys(advertised)).toEqual(expect.arrayContaining(Object.keys(declared)))
    } finally {
      engine.capabilities = declared
    }
  })
})

const profilesRoot = resolve(fileURLToPath(new URL('../../profiles', import.meta.url)))
const zoneProfiles = readdirSync(profilesRoot, { withFileTypes: true })
  .filter((entry) => entry.isDirectory())
  .map((entry) => loadEarnProfileBundle(resolve(profilesRoot, entry.name, 'profile.json')).profile)
  .filter((profile) => profile.zone !== null)

describe('committed Zone profiles', () => {
  test.each(zoneProfiles.map((profile) => [profile.id, profile] as const))(
    '%s round-trips through its authored form',
    (_, profile) => {
      const authored = JSON.parse(JSON.stringify(authoredProfile(profile))) as unknown
      expect(
        parseProfile(authored, { deployer: profile.deployer, factories: profile.factories }),
      ).toEqual(profile)
    },
  )
})

describe('pre-broadcast profile guards', () => {
  test('rejects zero ordinary fees but preserves omitted fees and inactive protected fees', () => {
    expect(() =>
      parseEarnDeploymentProfile({
        ...generic,
        core: { fees: { fixed: [{ recipient: address('6'), rateBps: 0 }] } },
      }),
    ).toThrow('rateBps')
    expect(parseEarnDeploymentProfile(generic).core.fees.fixed).toEqual([])
    expect(
      parseEarnDeploymentProfile({
        ...generic,
        core: {
          fees: {
            protectedFixed: {
              recipient: address('0'),
              rateBps: 0,
              distributor: address('7'),
              updateDelaySeconds: '60',
            },
          },
        },
      }).core.fees.protectedFixed?.rateBps,
    ).toBe(0)
  })

  test('rejects duplicate ordinary and active protected recipients regardless of case', () => {
    const recipient = address('ab')
    const fee = { recipient, rateBps: 10 }
    for (const fees of [
      { fixed: [fee, { ...fee, recipient: recipient.toLowerCase() }] },
      {
        fixed: [fee],
        protectedFixed: { ...fee, distributor: address('7'), updateDelaySeconds: '60' },
      },
    ])
      expect(() => parseEarnDeploymentProfile({ ...generic, core: { fees } })).toThrow('unique')
    expect(
      parseEarnDeploymentProfile({
        ...generic,
        core: {
          fees: {
            fixed: [fee, { ...fee, recipient: address('8') }],
          },
        },
      }).core.fees.fixed,
    ).toHaveLength(2)
  })

  test('keeps the deployer privileged when an independent owner is configured', () => {
    const profile = parseEarnDeploymentProfile(generic)
    expect(profile.owner).not.toBe(profile.deployer)
    expect(privilegedPrincipals(profile)).toContainEqual(['deployer', deployer])
    expect(() => assertNoPublicFixtureAuthority(profile, new Set([deployer]))).toThrow(
      'deployer is the public fixture identity',
    )
  })

  test('rejects contradictory recorded creation engines', () => {
    const profile = parseEarnDeploymentProfile({
      ...generic,
      engine: { kind: 'erc4626', address: address('6') },
    })
    expect(() => engineAddress(profile, { engine: address('7') })).toThrow(
      'does not match configured engine',
    )
    expect(engineAddress(profile, { engine: address('6') })).toBe(address('6'))
  })

  test('bounds the boost claim deadline including its grace period to uint40', () => {
    const lastEnd = 2 ** 40 - 1 - 30 * 24 * 60 * 60
    const configuration = { ...boostRewards, startTimestamp: lastEnd - 120, endTimestamp: lastEnd }
    expect(
      parseEarnDeploymentProfile({ ...generic, boostRewards: configuration }).boostRewards
        ?.endTimestamp,
    ).toBe(lastEnd)
    for (const endTimestamp of [lastEnd + 1, 1_900_000_000_000])
      expect(() =>
        parseEarnDeploymentProfile({
          ...generic,
          boostRewards: {
            ...configuration,
            startTimestamp: endTimestamp - 120,
            endTimestamp,
          },
        }),
      ).toThrow('must fit uint40')
  })
})
