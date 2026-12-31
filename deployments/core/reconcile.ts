import {
  engineDefinitions,
  inspectEngineBindings,
  readEngineBinding,
} from '../modules/earn/engines/index.js'
import { existsSync, readFileSync, statSync } from 'node:fs'
import { basename, resolve } from 'node:path'
import {
  TransactionReceiptNotFoundError,
  keccak256,
  zeroAddress,
  type Address,
  type PublicClient,
} from 'viem'
import { assertStepCreation, type CreationDependencies } from './creation.js'
import { isBytes32, object } from './parse.js'
import { deploymentActions, planEarnDeployment, type EarnDeploymentAction } from './plan.js'
import {
  configuredEngineAddress,
  deploysEngine,
  engineOwnerAccepted,
  profileEngineFactory,
  type EarnDeploymentProfile,
} from './profile.js'
import {
  runtimeCodeHash,
  fillImmutableReferences,
  normalizeImmutableReferences,
  type CompiledRuntimeCode,
  validateSharedFactoryRelease,
  type SharedFactoryRuntimeCodeHashes,
} from './releases.js'
import { inspectEarnDeployment } from './inspection.js'
import { readCurrentEngine } from './stack.js'
import { stepSignerAvailable } from '../modules/module.js'
import {
  assertFoundryProjectEnvironment,
  foundryProcessEnvironment,
  foundryRpcEnvironment,
} from '../chain/foundry.js'
import {
  completeAction,
  foundryOutputPath,
  foundryBroadcastPath,
  parsePendingOutputs,
  loadPendingDeployment,
  savePendingDeployment,
  stageFoundryOutputs,
  syncFoundryOutputs,
  type PendingDeployment,
} from './pending.js'
import { pendingDeploymentPath } from './bundle.js'
import { raiseReadFloor, rpcClient } from '../chain/runtime.js'
import {
  authorityStep,
  capabilityModules,
  deploymentStep,
  resolvePredictedCore,
} from '../../deployments/modules/index.js'
import { foundryScript, required } from '../../deployments/modules/module.js'

export type ReconciliationStep =
  | { kind: 'complete'; pending: PendingDeployment }
  | {
      kind: 'handoff'
      action: EarnDeploymentAction
      instructions: string
      pending: PendingDeployment
      /** Set when the step is already satisfied and only its best-effort execution is offered. */
      optional?: true
    }
  | {
      kind: 'foundry'
      action: EarnDeploymentAction
      /** The Foundry project directory Forge runs in: the repository root. */
      root: string
      arguments: string[]
      environment: Record<string, string>
      /** Whether the step needs Forge's raw gas estimate; see `FoundryStep.rawGasEstimate`. */
      rawGasEstimate: boolean
      /** The script's `run(Input)` calldata, also part of `arguments`. */
      calldata: `0x${string}`
      pending: PendingDeployment
      outputPath: string
      /**
       * The modification time of this step's latest Forge broadcast file before Forge runs, or
       * null when there was none. A file Forge did not rewrite belongs to an earlier run.
       */
      broadcastBefore?: number | null
    }

/**
 * Reconciles one action at a time. Pending state is only a cache: external handoffs and recovered
 * Foundry outputs are accepted only after their desired state is observed onchain.
 */
export async function prepareLifecycleStep(
  options: {
    root: string
    profilePath: string
    profile: EarnDeploymentProfile
    rpcUrl: string
    environment: NodeJS.ProcessEnv
    actions?: EarnDeploymentAction[] | undefined
    discoveredOutputs?: Record<string, `0x${string}`> | undefined
    /** Best-effort steps this run already offered, so each is offered at most once per run. */
    attempted?: ReadonlySet<string> | undefined
  },
  dependencies: Partial<CreationDependencies> = {},
): Promise<ReconciliationStep> {
  const { profile, profilePath } = options
  const client = rpcClient(options.rpcUrl)
  syncFoundryOutputs(options.root, profilePath)
  let pending = loadPendingDeployment(profilePath, profile)
  if (options.discoveredOutputs) {
    // Discovery metadata is a fresh set, not an append-only list of former principals.
    const retained = Object.fromEntries(
      Object.entries(pending.outputs).filter(
        ([key]) => !capabilityModules.some((module) => module.metadataOutput?.(key)),
      ),
    )
    pending = { ...pending, outputs: { ...retained, ...options.discoveredOutputs } }
    savePendingDeployment(profilePath, profile, pending)
  }
  const complete = async (action: EarnDeploymentAction, transactions: `0x${string}`[] = []) => {
    const step = deploymentStep(action.id)
    if (step.execution === 'foundry' && transactions.length > 0)
      await assertStepCreation(
        {
          client,
          root: options.root,
          environment: options.environment,
          outputs: pending.outputs,
          profile,
          step,
          transactions,
        },
        dependencies,
      )
    pending = completeAction(pending, action.id, 'chain', transactions)
    savePendingDeployment(profilePath, profile, pending)
  }

  for (const action of options.actions ?? planEarnDeployment(profile)) {
    const step = deploymentStep(action.id)
    // A release contract's address is its creation evidence, so no Forge receipt is collected for it.
    const createsContracts =
      step.execution === 'foundry' &&
      !step.source?.release &&
      Boolean(step.source || step.creationEvent || step.creates?.length)
    // Each activation acts on a published deployment, so it is inspected again first.
    const inspection =
      step.execution === 'authority' && step.phase === 'activation'
        ? await inspectEarnDeployment(client, profile, pending.outputs)
        : undefined
    if (await step.satisfied(client, profile, pending.outputs)) {
      const recorded = pending.actions[action.id]
      // A satisfied step with best-effort work is offered to every run that can sign it, once per run,
      // so a run without its signer records it and a later run with the signer still does the work.
      if (
        step.execution === 'authority' &&
        step.attemptWhenSatisfied &&
        !options.attempted?.has(action.id) &&
        stepSignerAvailable(step, profile, options.environment, false)
      )
        return {
          kind: 'handoff',
          action,
          instructions: step.handoff(profile, pending.outputs),
          pending,
          optional: true,
        }
      // Earlier resumes may have cached the bindings before Forge saved a creation receipt.
      const recoverCreation = createsContracts && recorded?.transactions.length === 0
      if (!recorded || recoverCreation) {
        const adopted =
          step.execution === 'foundry' && step.adopt
            ? await step.adopt(client, profile, pending.outputs)
            : undefined
        if (adopted && !recorded) pending = { ...pending, outputs: adopted.outputs }
        const transactions = adopted
          ? [adopted.transaction]
          : step.execution === 'foundry' && createsContracts
            ? await successfulBroadcastTransactions(
                client,
                foundryBroadcastPath(options.root, profilePath),
                foundryScript(step, profile),
                step.input(profile, pending.outputs, foundryOutputPath(options.root, profilePath)),
                profile.chainId,
              )
            : []
        if (!recorded) await complete(action, transactions)
        else if (transactions.length > 0 && step.execution === 'foundry') {
          await assertStepCreation(
            {
              client,
              root: options.root,
              environment: options.environment,
              outputs: pending.outputs,
              profile,
              step,
              transactions,
            },
            dependencies,
          )
          // Receipt repair must preserve completion metadata and a later interrupted step's outputs.
          pending = {
            ...pending,
            actions: { ...pending.actions, [action.id]: { ...recorded, transactions } },
          }
          savePendingDeployment(profilePath, profile, pending)
        }
      }
      continue
    }
    if (step.execution === 'authority') {
      return {
        kind: 'handoff',
        action,
        instructions: [
          authorityStep(action.id).handoff(profile, pending.outputs),
          ...Object.values(inspection ?? {}).flatMap((capability) =>
            capability.blockers.length > 0
              ? [
                  `${capability.label}: ${capability.blockers.join('; ')}. Review and resolve these blockers before approving this action.`,
                ]
              : [],
          ),
        ].join('\n'),
        pending,
      }
    }
    if (pending.actions[action.id]) {
      throw new Error(
        `Pending deployment marks ${action.id} complete, but its expected state is no longer present onchain`,
      )
    }
    // An interrupted run may have deployed before recording; adopt its outputs once satisfied.
    const outputPath = foundryOutputPath(options.root, profilePath)
    const recoveredOutputs = readActionOutputs(pendingDeploymentPath(profilePath))
    if (Object.keys(recoveredOutputs).length > 0) {
      const outputs = { ...pending.outputs, ...recoveredOutputs }
      if (await step.satisfied(client, profile, outputs)) {
        pending = { ...pending, outputs }
        const adopted = step.adopt ? await step.adopt(client, profile, outputs) : undefined
        if (adopted) pending = { ...pending, outputs: adopted.outputs }
        await complete(
          action,
          adopted
            ? [adopted.transaction]
            : createsContracts
              ? await successfulBroadcastTransactions(
                  client,
                  foundryBroadcastPath(options.root, profilePath),
                  foundryScript(step, profile),
                  step.input(profile, outputs, outputPath),
                  profile.chainId,
                )
              : [],
        )
        continue
      }
    }

    // Another deployer created this step's contract through the same factory: adopt it.
    const adopted = step.adopt ? await step.adopt(client, profile, pending.outputs) : undefined
    if (adopted && (await step.satisfied(client, profile, adopted.outputs))) {
      pending = { ...pending, outputs: adopted.outputs }
      await complete(action, [adopted.transaction])
      continue
    }

    savePendingDeployment(profilePath, profile, pending)
    stageFoundryOutputs(options.root, profilePath)
    const calldata = step.input(profile, pending.outputs, outputPath)
    const root = options.root
    assertFoundryProjectEnvironment(root)
    const target = foundryScript(step, profile)
    const broadcastRoot = foundryBroadcastPath(options.root, profilePath)
    return {
      kind: 'foundry',
      action,
      root,
      arguments: ['script', target, '--sig', calldata, '--network', 'tempo', '--broadcast'],
      // Only the deployer key reaches Forge; every other input is typed calldata. Receipts go
      // to `<root>/broadcast` too, where they are read back.
      environment: {
        ...foundryRpcEnvironment(foundryProcessEnvironment(options.environment), options.rpcUrl),
        FOUNDRY_BROADCAST: foundryBroadcastPath(options.root, profilePath),
      },
      calldata,
      rawGasEstimate: step.rawGasEstimate === true,
      pending,
      outputPath,
      broadcastBefore: modifiedAt(broadcastFile(broadcastRoot, target, calldata, profile.chainId)),
    }
  }

  return { kind: 'complete', pending }
}

export async function recordFoundryAction(
  options: {
    root: string
    profilePath: string
    profile: EarnDeploymentProfile
    rpcUrl: string
    step: Extract<ReconciliationStep, { kind: 'foundry' }>
  },
  dependencies: Partial<CreationDependencies> = {},
) {
  syncFoundryOutputs(options.root, options.profilePath)
  const outputs = {
    ...options.step.pending.outputs,
    ...readActionOutputs(pendingDeploymentPath(options.profilePath)),
  }
  await requireSatisfied(
    options,
    outputs,
    'exited successfully',
    await broadcastBlock(
      rpcClient(options.rpcUrl),
      broadcastFile(
        options.step.environment.FOUNDRY_BROADCAST ??
          foundryBroadcastPath(options.root, options.profilePath),
        required(options.step.arguments[1], 'Foundry target'),
        options.step.calldata,
        options.profile.chainId,
      ),
      options.step.broadcastBefore,
    ),
  )
  // A factory call can return a contract someone created after planning; record the transaction
  // that created it, which the factory's event names, rather than this run's call.
  const step = deploymentStep(options.step.action.id)
  const created =
    step.execution === 'foundry' && step.adopt
      ? await step.adopt(rpcClient(options.rpcUrl), options.profile, outputs)
      : undefined
  const transactions = created
    ? [created.transaction]
    : step.execution === 'foundry' && step.source?.release
      ? []
      : await successfulBroadcastTransactions(
          rpcClient(options.rpcUrl),
          options.step.environment.FOUNDRY_BROADCAST ??
            foundryBroadcastPath(options.root, options.profilePath),
          required(options.step.arguments[1], 'Foundry target'),
          options.step.calldata,
          options.profile.chainId,
        )
  if (step.execution === 'foundry' && transactions.length > 0)
    await assertStepCreation(
      {
        client: rpcClient(options.rpcUrl),
        root: options.root,
        environment: options.step.environment,
        outputs,
        profile: options.profile,
        step,
        transactions,
      },
      dependencies,
    )
  const pending = completeAction(
    { ...options.step.pending, outputs },
    options.step.action.id,
    transactions.length > 0 ? 'broadcast' : 'chain',
    transactions,
  )
  savePendingDeployment(options.profilePath, options.profile, pending)
  return pending
}

/** Records an authority transaction only after its exact desired state is observed onchain. */
export async function recordAuthorityAction(options: {
  root: string
  profilePath: string
  profile: EarnDeploymentProfile
  rpcUrl: string
  step: Extract<ReconciliationStep, { kind: 'handoff' }>
  transactions: `0x${string}`[]
}) {
  await requireSatisfied(
    options,
    options.step.pending.outputs,
    'transaction succeeded',
    await receiptBlock(rpcClient(options.rpcUrl), options.transactions),
  )
  const pending = completeAction(
    options.step.pending,
    options.step.action.id,
    options.transactions.length > 0 ? 'broadcast' : 'chain',
    options.transactions,
  )
  savePendingDeployment(options.profilePath, options.profile, pending)
  return pending
}

/**
 * Checks the step's state as of `block`, the latest block of the transactions that set it: a
 * load-balanced RPC can serve `latest` from a node that has not imported that block yet.
 */
async function requireSatisfied(
  options: {
    profile: EarnDeploymentProfile
    rpcUrl: string
    step: { action: EarnDeploymentAction }
  },
  outputs: Record<string, Address>,
  outcome: string,
  block: bigint | undefined,
) {
  const { id } = options.step.action
  // Later reads, such as the next step's prepare, must not observe state before this block either.
  if (block !== undefined) raiseReadFloor(options.rpcUrl, block)
  const client = rpcClient(options.rpcUrl, block)
  if (!(await deploymentStep(id).satisfied(client, options.profile, outputs))) {
    throw new Error(`${id} ${outcome} but its expected state was not found onchain`)
  }
}

/** Read-only validation before any key is consumed. Existing engines are fully ownership-checked. */
export async function preflightEarnDeployment(
  profile: EarnDeploymentProfile,
  rpcUrl: string,
  expectedEarnVault?: Address,
  expectedFactoryRuntimeCodeHashes?: SharedFactoryRuntimeCodeHashes,
  poolInspectionMode: 'ready' | 'bindings' = 'ready',
  outputs: Record<string, Address> = {},
  expectedEngineRuntime?: CompiledRuntimeCode & { created?: CompiledRuntimeCode },
) {
  const client = rpcClient(rpcUrl)
  const chainId = await client.getChainId()
  if (chainId !== profile.chainId)
    throw new Error(`RPC chain ID ${chainId} does not match target ${profile.chainId}`)
  await Promise.all(
    preflightAddresses(profile).map(([label, address]) => runtimeCodeHash(client, address, label)),
  )
  if (expectedFactoryRuntimeCodeHashes) {
    await validateSharedFactoryRelease(client, profile, expectedFactoryRuntimeCodeHashes)
  }
  for (const module of capabilityModules) await module.preflight?.(client, profile, outputs)
  const existingEngine = configuredEngineAddress(profile)
  if (existingEngine) {
    if (expectedEngineRuntime) {
      const { bytecode, references, referenceGroups } = expectedEngineRuntime
      const actual = await runtimeCodeHash(
        client,
        existingEngine,
        'existing engine',
        references,
        referenceGroups,
      )
      if (actual !== keccak256(normalizeImmutableReferences(bytecode, references)))
        throw new Error(
          'Existing engine runtime does not match this checkout; review the engine address and sources before binding custody',
        )
      const { createdContract } = engineDefinitions[profile.engine.kind]
      if (createdContract) {
        const { contract } = createdContract
        const created = required(expectedEngineRuntime.created, contract)
        const code = await client.getCode({
          address: await createdContract.readAddress(client, existingEngine),
        })
        if (
          code?.toLowerCase() !==
          fillImmutableReferences(created.bytecode, created.references, existingEngine)
        )
          throw new Error(
            `Existing engine's ${contract} does not match this checkout's build bound to the engine; review the engine address and sources before binding custody`,
          )
      }
    }
    const { asset, owner, earnVault, vaultOperator } = await readEngineBinding(
      client,
      existingEngine,
    )
    if (asset === zeroAddress) throw new Error('Existing engine has a zero asset')
    if (earnVault === zeroAddress && owner === zeroAddress)
      throw new Error(`Existing engine ${existingEngine} has no owner to initialize its vault`)
    if (earnVault !== zeroAddress) {
      const expected =
        expectedEarnVault ??
        (await resolvePredictedCore(client, profile, { ...outputs, engine: existingEngine }))
          ?.earnVault
      if (earnVault !== expected)
        throw new Error(
          `Existing engine is already bound to ${earnVault}, not this profile's predicted vault`,
        )
      const current = await readCurrentEngine(client, {
        creationEngine: existingEngine,
        engineKind: profile.engine.kind,
        asset,
        earnVault,
      })
      if (current.engine !== existingEngine && profile.core.migrationMode !== 'OperatorEnabled')
        throw new Error('Configured immutable vault cannot migrate its engine')
      await inspectEngineBindings(client, current.engineKind, current.engine, poolInspectionMode)
      const currentOwner =
        current.engine === existingEngine
          ? owner
          : (await readEngineBinding(client, current.engine)).owner
      if (!engineOwnerAccepted(profile, currentOwner, vaultOperator)) {
        throw new Error(
          `Current engine owner is ${currentOwner}, expected ${profile.owner} or EarnVault operator ${vaultOperator}`,
        )
      }
    } else
      await inspectEngineBindings(client, profile.engine.kind, existingEngine, poolInspectionMode)
  }
}

/** Verifies every derived action without broadcasting or mutating pending deployment state. */
export async function verifyEarnDeploymentState(
  profile: EarnDeploymentProfile,
  rpcUrl: string,
  outputs: Record<string, Address>,
  factoryDeploymentId?: `0x${string}` | null,
  actions = deploymentActions(profile),
  expectedEngine?: Address,
) {
  await preflightEarnDeployment(profile, rpcUrl, outputs.earnVault, undefined, 'bindings', outputs)
  const client = rpcClient(rpcUrl)
  for (const action of actions) {
    const satisfied = await deploymentStep(action.id).satisfied(client, profile, outputs)
    if (!satisfied) throw new Error(`Deployment action ${action.id} is not satisfied onchain`)
  }
  return await inspectEarnDeployment(client, profile, outputs, factoryDeploymentId, expectedEngine)
}

/** Resume caches may contain discovery metadata; only contract identity is commit-ready output. */
function preflightAddresses(profile: EarnDeploymentProfile): Array<[string, Address]> {
  const addresses: Array<[string, Address]> = [['EarnFactory', profile.factories.earn]]
  if (deploysEngine(profile)) {
    const factory = profileEngineFactory(profile)
    addresses.push(
      [factory.contract, factory.address],
      [engineDefinitions[profile.engine.kind].venueLabel, profile.engine.venue],
    )
  } else
    addresses.push([
      'existing engine',
      required(configuredEngineAddress(profile), 'engine.address'),
    ])
  return addresses
}

function readActionOutputs(path: string): Record<string, `0x${string}`> {
  if (!existsSync(path)) return {}
  const raw = object(JSON.parse(readFileSync(path, 'utf8')), path)
  if (raw.latestOutputs === undefined) return {}
  return parsePendingOutputs(raw.latestOutputs, `${path}.latestOutputs`)
}

/** Forge names a calldata invocation's latest broadcast after the function selector. */
function broadcastFile(root: string, target: string, calldata: `0x${string}`, chainId: number) {
  const script = basename(required(target.split(':')[0], 'Foundry script'))
  return resolve(root, script, String(chainId), `${calldata.slice(2, 10)}-latest.json`)
}

function modifiedAt(path: string): number | null {
  return existsSync(path) ? statSync(path).mtimeMs : null
}

/**
 * The block of the last successful transaction this Forge run broadcast, where its effects are
 * certainly visible. Undefined, meaning `latest`, when the broadcast file predates this run or any
 * of its transactions has no receipt yet.
 */
async function broadcastBlock(
  client: Pick<PublicClient, 'getTransactionReceipt'>,
  path: string,
  before: number | null | undefined,
): Promise<bigint | undefined> {
  const modified = modifiedAt(path)
  if (modified === null || (before !== undefined && modified === before)) return undefined
  let raw: unknown
  try {
    raw = JSON.parse(readFileSync(path, 'utf8'))
  } catch {
    // Pinning is best effort; steps that need the broadcast as provenance read it strictly.
    return undefined
  }
  const entries = (key: string) => {
    const value =
      raw !== null && typeof raw === 'object' ? (raw as Record<string, unknown>)[key] : []
    if (value === undefined) return []
    if (!Array.isArray(value)) return undefined
    return value.filter(
      (entry): entry is Record<string, unknown> => entry !== null && typeof entry === 'object',
    )
  }
  const receipts = entries('receipts')
  const transactions = entries('transactions')
  if (receipts === undefined || transactions === undefined) return undefined
  const saved = new Map<string, { status?: unknown; blockNumber?: unknown }>()
  for (const receipt of receipts)
    if (typeof receipt.transactionHash === 'string')
      saved.set(receipt.transactionHash.toLowerCase(), receipt)
  let latest: bigint | undefined
  for (const { hash } of transactions) {
    if (!isBytes32(hash)) continue
    const receipt = saved.get(hash.toLowerCase())
    let block: bigint
    if (receipt?.status === '0x0') continue
    if (
      receipt?.status === '0x1' &&
      typeof receipt.blockNumber === 'string' &&
      /^0x[0-9a-f]+$/i.test(receipt.blockNumber)
    ) {
      block = BigInt(receipt.blockNumber)
    } else {
      // Forge can save a hash before its receipt, or a receipt without a status; without a
      // complete one the final state block is unknown.
      const fetched = await client.getTransactionReceipt({ hash }).catch(() => undefined)
      if (!fetched || fetched.transactionHash.toLowerCase() !== hash.toLowerCase()) return undefined
      if (fetched.status !== 'success') continue
      block = fetched.blockNumber
    }
    if (latest === undefined || block > latest) latest = block
  }
  return latest
}

/**
 * The latest block among `transactions`' receipts, waiting for a node that has them. Undefined,
 * meaning `latest`, when a receipt cannot be fetched.
 */
async function receiptBlock(
  client: Pick<PublicClient, 'waitForTransactionReceipt'>,
  transactions: readonly `0x${string}`[],
): Promise<bigint | undefined> {
  let latest: bigint | undefined
  for (const hash of transactions) {
    // The transaction already succeeded; without its receipt the check falls back to `latest`.
    const receipt = await client
      .waitForTransactionReceipt({ hash, pollingInterval: 250 })
      .catch(() => undefined)
    // Viem can resolve a replacement's receipt; only this transaction's own block will do.
    if (!receipt || receipt.transactionHash.toLowerCase() !== hash.toLowerCase()) return undefined
    if (receipt.status !== 'success') return undefined
    if (latest === undefined || receipt.blockNumber > latest) latest = receipt.blockNumber
  }
  return latest
}

async function successfulBroadcastTransactions(
  client: Pick<PublicClient, 'getTransactionReceipt'>,
  root: string,
  target: string,
  calldata: `0x${string}`,
  chainId: number,
): Promise<`0x${string}`[]> {
  const path = broadcastFile(root, target, calldata, chainId)
  if (!existsSync(path)) return []
  const raw = JSON.parse(readFileSync(path, 'utf8')) as {
    transactions?: Array<{ hash?: unknown }>
    receipts?: Array<{ transactionHash?: unknown; status?: unknown }>
  }
  const successful = new Set(
    (raw.receipts ?? []).flatMap((receipt) =>
      receipt.status === '0x1' && typeof receipt.transactionHash === 'string'
        ? [receipt.transactionHash.toLowerCase()]
        : [],
    ),
  )
  const transactions: `0x${string}`[] = []
  const missing: string[] = []
  for (const { hash } of raw.transactions ?? []) {
    if (!isBytes32(hash)) continue
    if (!successful.has(hash.toLowerCase())) {
      // Forge can save a broadcast hash before its receipt. Only the RPC can confirm it landed.
      const receipt = await client.getTransactionReceipt({ hash }).catch((error: unknown) => {
        // A dropped hash must not hide a later mined replacement in the same broadcast artifact.
        if (error instanceof TransactionReceiptNotFoundError) {
          missing.push(hash)
          return undefined
        }
        // RPC errors can contain endpoint credentials; retain only the hash needed for recovery.
        throw new Error(
          `Cannot recover creation receipt for ${hash}; retry when the RPC receipt is available`,
        )
      })
      if (!receipt) continue
      if (receipt.transactionHash.toLowerCase() !== hash.toLowerCase())
        throw new Error(`RPC returned a different transaction receipt for ${hash}`)
      if (receipt.status !== 'success') continue
    }
    transactions.push(hash)
  }
  if (transactions.length === 0 && missing.length > 0)
    throw new Error(
      `Missing creation receipts for ${missing.join(', ')} in ${path}; wait for mining or recover the successful original/replacement transaction in this broadcast artifact`,
    )
  return transactions
}
