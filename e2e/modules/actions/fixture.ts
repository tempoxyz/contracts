import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { bytesToHex, isAddressEqual, zeroHash, type Abi, type Address, type Hex } from 'viem'
import { deployContract } from 'viem/actions'
import { Actions } from 'viem/tempo'
import { propAMMPoolAbi, zoneAdmissionAbi } from '@tempoxyz/contracts/abis'
import { setAccessEligibility } from '@tempoxyz/contracts/deployments/operations'
import type { E2eZoneContext } from '../../harness/context.js'
import { waitForSuccessfulWrite, write } from '../../harness/support/transactions.js'
import { assert } from '../../harness/support/utils.js'

const root = fileURLToPath(new URL('../../../', import.meta.url))
const names = {
  LocalProgram: 'LocalActions',
  LocalBridgeAction: 'LocalActions',
  LocalEarnAction: 'LocalActions',
  ZoneAdmission: 'ZoneAdmission',
  EarnAction: 'EarnAction',
  ExactSupply: 'ExactSupply',
  Simple4626Vault: 'Simple4626Vault',
} as const
type Name = keyof typeof names
type Artifact = { abi: Abi; bytecode: { object: Hex } }

/** Build test-only fixtures in a fresh directory, never the caller's cached artifacts. */
function build() {
  const dir = mkdtempSync(join(tmpdir(), 'action-fixtures-'))
  try {
    execFileSync(
      'forge',
      [
        'build',
        '--no-cache',
        '--out',
        dir,
        'test/spend/bridge/actions/LocalActions.sol',
        'test/zone/actions/ExactSupply.sol',
        'src/demo/Simple4626Vault.sol',
        'src/zone/actions/ZoneAdmission.sol',
      ],
      { cwd: root, stdio: 'pipe' },
    )
    return Object.fromEntries(
      Object.entries(names).map(([name, file]) => [
        name,
        JSON.parse(readFileSync(join(dir, file + '.sol', name + '.json'), 'utf8')),
      ]),
    ) as Record<Name, Artifact>
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

let artifacts: ReturnType<typeof build> | undefined
export const randomId = () => bytesToHex(crypto.getRandomValues(new Uint8Array(32)))

/** The only substitute for the unavailable action transport lives in LocalActions.sol. */
export async function withFixtures(
  context: E2eZoneContext,
  run: (local: ReturnType<typeof fixtures>) => Promise<void>,
) {
  assert(
    context.provider === 'local' && context.deployment.network.chainId === 1337,
    'Action fixtures require the disposable local chain',
  )
  const cleanup: (() => Promise<unknown>)[] = []
  try {
    artifacts ??= build()
    await run(fixtures(context, artifacts, cleanup))
  } finally {
    for (const undo of cleanup.reverse()) await undo()
  }
}

function fixtures(
  context: E2eZoneContext,
  contracts: Record<Name, Artifact>,
  cleanup: (() => Promise<unknown>)[],
) {
  const operator = context.actors.operator.wallet
  const zone = context.deployment.network.zone

  async function deploy(name: Name, ...args: unknown[]) {
    const { abi, bytecode } = contracts[name]
    const hash = await deployContract(operator, {
      abi,
      bytecode: bytecode.object,
      args,
      chain: operator.chain,
      account: operator.account,
    })
    const receipt = await waitForSuccessfulWrite(context, hash)
    assert(!!receipt.contractAddress, 'No deployment address for ' + name)
    return receipt.contractAddress
  }

  async function allowShare(target: Address) {
    if (context.deployment.access.kind !== 'tip403-whitelist') return
    const change = (allowed: boolean) =>
      setAccessEligibility({
        client: context.l1Public,
        deployment: context.deployment,
        target,
        allowed,
        wallet: context.actors.accessAdministrator.wallet,
      })
    await change(true)
    cleanup.push(() => change(false))
  }

  async function allowPool(target: Address) {
    const pool = context.funding?.conversionPool?.pool
    assert(!!pool, 'No local conversion pool')
    for (const functionName of ['setTakerAllowed', 'setRecipientAllowed'] as const) {
      const change = (value: boolean) =>
        write(operator, {
          address: pool,
          abi: propAMMPoolAbi,
          functionName,
          args: [target, value],
        })
      await change(true)
      cleanup.push(() => change(false))
    }
  }

  async function admit(gate: Address, receiver: Address) {
    const contract = { address: gate, abi: zoneAdmissionAbi }
    const scope = [receiver, zone.portal, 1n] as const
    await write(operator, { ...contract, functionName: 'admit', args: [...scope, randomId()] })
    const id = await context.l1Public.readContract({
      ...contract,
      functionName: 'active',
      args: scope,
    })
    assert(id !== zeroHash, 'Missing admission')
    let active = true
    async function revoke() {
      if (!active) return
      active = false
      await write(operator, { ...contract, functionName: 'revoke', args: [...scope, id] })
    }
    cleanup.push(revoke)
    return { id, revoke }
  }

  async function stage(receiver: Address) {
    const { keyIndex, encrypted, sender } = await Actions.zone.encryptedDeposit.prepareRecipient(
      context.l1Public,
      {
        sender: receiver,
        recipient: context.user.address,
        portalAddress: zone.portal,
        zoneId: zone.id,
      },
    )
    assert(isAddressEqual(receiver, sender), 'Unexpected fixture return sender')
    await write(operator, {
      address: receiver,
      abi: contracts.LocalEarnAction.abi,
      functionName: 'stage',
      args: [keyIndex, encrypted, context.user.address],
    })
  }
  return { deploy, allowShare, allowPool, admit, stage, contracts }
}
