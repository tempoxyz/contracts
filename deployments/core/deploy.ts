import { execFileSync, spawnSync } from 'node:child_process'
import { existsSync, readFileSync } from 'node:fs'
import { basename, resolve } from 'node:path'
import { isDeepStrictEqual, parseEnv } from 'node:util'
import { fileURLToPath } from 'node:url'

import { erc20Abi, getAddress, isHex, type Address, type Hex, type PublicClient } from 'viem'
import { privateKeyToAccount } from 'viem/accounts'

import { earnVaultAbi } from '../abis/index.js'
import { engineDefinitions, inspectEngineBindings } from '../modules/earn/engines/index.js'
import {
  capabilityModules,
  deploymentStep,
  executeAvailableAuthority,
} from '../../deployments/modules/index.js'
import {
  requiredOutput,
  type DiscoveryOptions,
  type InspectionReport,
  type PrivilegedPrincipal,
} from '../../deployments/modules/module.js'
import {
  assertFoundryVersion,
  assertFoundryProjectEnvironment,
  foundryVerificationEnvironment,
  sourceVerificationCompilerArguments,
} from '../chain/foundry.js'
import { activationActions, deploymentActions, type EarnDeploymentAction } from './plan.js'
import {
  loadPendingDeployment,
  lockPendingDeployment,
  removePendingDeployment,
  restorePendingDeployment,
  savePendingDeployment,
  syncFoundryOutputs,
  type PendingDeployment,
} from './pending.js'
import {
  preflightEarnDeployment,
  prepareLifecycleStep,
  recordAuthorityAction,
  recordFoundryAction,
  verifyEarnDeploymentState,
  type ReconciliationStep,
} from './reconcile.js'
import { assertStepCreation } from './creation.js'
import {
  deploymentAddressComponents,
  type DeploymentAddressKey,
  type IntentComponent,
} from './components.js'
import {
  changedIntentComponents,
  deploymentAddressKeysForProfile,
  deploymentTarget,
  sameDeploymentTarget,
  type DeploymentAddresses,
  type DeploymentTarget,
  type EarnDeploymentRecord,
} from './record.js'
import { rpcClient } from '../chain/runtime.js'
import { redactRpcCredentials } from '../chain/rpc-credentials.js'
import { isHostedDeploymentChain } from '../chain/tempo.js'
import {
  componentDeploymentIntentHashes,
  configuredEngineAddress,
  deploysEngine,
  deploymentIntentHash,
  engineAddress,
  privilegedPrincipals,
  profileEngineFactory,
  type EarnDeploymentProfile,
} from './profile.js'
import { inspectEarnDeployment } from './inspection.js'
import { readCurrentEngine } from './stack.js'
import {
  sharedFactoryRuntimeCodeHashes,
  type CompiledRuntimeCode,
  type ReviewedDeploymentIdentity,
} from './releases.js'
import {
  captureDeploymentSource,
  earliestDeploymentBlock,
  replacedComponents,
  runtimeCodeHashes,
  verifyDeploymentProvenance,
} from './provenance.js'
import {
  VerifierUnavailableError,
  verifyDeploymentSources,
  verifyRecordedDeploymentSources,
  verifyRecordedStepCreation,
} from './verify.js'
import {
  loadEarnProfileBundle,
  loadEarnProfileForEnvironment,
  loadProfileDeploymentRecord,
  loadProfileDeploymentRecordForReconciliation,
  profileDeploymentPath,
  publishProfileDeploymentRecord,
} from './bundle.js'

type Handoff = Extract<ReconciliationStep, { kind: 'handoff' }>

type DeploymentSummary = {
  profile: EarnDeploymentProfile
  deploymentIntentHash: string
  addresses: Record<string, Address>
}

export type EarnDeploymentResult =
  | (DeploymentSummary & {
      state: 'complete'
      record: EarnDeploymentRecord
      recordPath: string
      /** Live capability readiness; reported, never a reconciliation failure. */
      capabilityReadiness: InspectionReport
    })
  | (DeploymentSummary & {
      state: 'handoff'
      record?: EarnDeploymentRecord
      recordPath?: string
      handoff: { action: Handoff['action']; instructions: string }
      sourceVerification?: 'pending'
      verificationInstructions?: string
    })
  | (DeploymentSummary & {
      state: 'verification-pending'
      record: EarnDeploymentRecord
      recordPath: string
      instructions: string
    })

type LifecycleOptions = {
  /** Request canonical verifier repairs without changing recorded creation or source identity. */
  resubmit?: boolean
  environment: NodeJS.ProcessEnv
  profilePath: string
  root: string
  rpcUrl: string
  /** An independently reviewed identity for hosted records not in the built-in registry. */
  trustedIdentity?: ReviewedDeploymentIdentity
}

/** Reconciles one authored profile until it is complete or reaches external authority. */
export async function deployEarnProfile(options: LifecycleOptions): Promise<EarnDeploymentResult> {
  const unlock = lockPendingDeployment(options.profilePath)
  try {
    return await deployEarnProfileLocked(options)
  } finally {
    unlock()
  }
}

async function deployEarnProfileLocked(options: LifecycleOptions): Promise<EarnDeploymentResult> {
  const profile = loadEarnProfileForEnvironment(
    options.profilePath,
    options.environment,
    options.trustedIdentity,
  )
  assertNoPublicFixtureAuthority(profile, publicFixtureAddresses())
  const client = rpcClient(options.rpcUrl)
  const livePrincipals = (
    await Promise.all(
      capabilityModules.map((module) => module.livePrivilegedPrincipals?.(client, profile) ?? []),
    )
  ).flat()
  assertNoPublicFixtureAuthority(profile, publicFixtureAddresses(), livePrincipals)
  const summary = (addresses: Record<string, Address>): DeploymentSummary => ({
    profile,
    deploymentIntentHash: deploymentIntentHash(profile),
    addresses,
  })
  const committed = existsSync(profileDeploymentPath(options.profilePath))
    ? loadProfileDeploymentRecordForReconciliation(options.profilePath, profile)
    : undefined
  // Optional components the profile changed since its record; core and engine never change in place.
  const reconciling = committed
    ? changedIntentComponents(committed.componentDeploymentIntentHashes, profile)
    : new Set<IntentComponent>()
  // Immutable periphery built from other code than this checkout's is replaced like changed intent.
  const compile = (contract: string) =>
    compiledRuntimeCode(options.root, contract, options.environment)
  const replaced = committed
    ? await replacedComponents(client, profile, committed, compile)
    : new Set<IntentComponent>()
  for (const component of replaced) reconciling.add(component)
  syncFoundryOutputs(options.root, options.profilePath)
  // A paused replacement may itself predate this checkout's build, so cached contracts are checked too.
  const staleCached = committed
    ? await replacedComponents(
        client,
        profile,
        { addresses: await cachedPendingOutputs(client, options.profilePath, profile) },
        compile,
      )
    : new Set<IntentComponent>()
  let pending: PendingDeployment
  if (committed) {
    await verifyDeploymentProvenance(client, committed)
    if (reconciling.size === 0) {
      if (committed.source.contractVerification !== 'pending') {
        await verifyRecordedDeploymentSources({ ...options, client, profile, record: committed })
      }
      await inspectEarnDeployment(
        client,
        profile,
        committed.addresses as Record<string, Address>,
        committed.source.factoryDeploymentId,
      )
    }
    pending = restorePendingDeployment(
      options.profilePath,
      profile,
      committed,
      replaced,
      staleCached,
    )
  } else {
    pending = loadPendingDeployment(options.profilePath, profile)
  }

  // A fresh deployment validates the selected release against this checkout once, then pins those
  // hashes in private resume state. Committed deployments carry durable runtime/source provenance.
  const expectedFactoryRuntimeCodeHashes = committed
    ? undefined
    : (pending.factoryRuntimeCodeHashes ??
      sharedFactoryRuntimeCodeHashes(
        (contract) => compiledRuntimeCode(options.root, contract, options.environment),
        deploysEngine(profile) ? profileEngineFactory(profile) : undefined,
      ))
  // A pending record may not have admitted its engine yet; retained source identity avoids recompiling verified history.
  const engine = engineDefinitions[profile.engine.kind]
  const expectedEngineRuntime =
    configuredEngineAddress(profile) &&
    (!committed || (isHostedDeploymentChain(profile.chainId) && !committed.source.contracts.engine))
      ? {
          ...compiledRuntimeCode(
            options.root,
            `${engine.engineSource}:${engine.engineContract}`,
            options.environment,
          ),
          ...(engine.createdContract && {
            created: compiledRuntimeCode(
              options.root,
              `${engine.createdContract.source}:${engine.createdContract.contract}`,
              options.environment,
            ),
          }),
        }
      : undefined
  await preflightEarnDeployment(
    profile,
    options.rpcUrl,
    pending.outputs.earnVault ?? pending.latestOutputs?.earnVault,
    expectedFactoryRuntimeCodeHashes,
    'ready',
    { ...pending.outputs, ...pending.latestOutputs },
    expectedEngineRuntime,
  )
  if (expectedFactoryRuntimeCodeHashes && !pending.factoryRuntimeCodeHashes) {
    pending = { ...pending, factoryRuntimeCodeHashes: expectedFactoryRuntimeCodeHashes }
    savePendingDeployment(options.profilePath, profile, pending)
  }
  const discoveredOutputs = await discoverOutputs({
    environment: options.environment,
    profile,
    rpcUrl: options.rpcUrl,
    requireLive: false,
  })
  const target = await discoverDeploymentTarget(client, profile, discoveredOutputs)
  if (committed && !sameDeploymentTarget(committed.target, target, reconciling)) {
    throw new Error(
      'Committed deployment record belongs to a different chain or capability identity',
    )
  }

  const reconcile = (actions: EarnDeploymentAction[]) =>
    reconcileEarnProfileActions({ ...options, actions, discoveredOutputs, profile })
  const deployed = await reconcile(deploymentActions(profile))
  if (deployed.kind === 'handoff') {
    return {
      state: 'handoff',
      ...summary(deployed.pending.outputs),
      handoff: { action: deployed.action, instructions: deployed.instructions },
    }
  }

  let record = reconciling.size > 0 ? undefined : committed
  let recordPath = profileDeploymentPath(options.profilePath)
  if (!record) {
    const candidate = await buildDeploymentRecord(client, {
      pending: deployed.pending,
      committed,
      replaced,
      rpcUrl: options.rpcUrl,
      environment: options.environment,
      profile,
      root: options.root,
      target,
    })
    await verifyEarnDeploymentState(
      profile,
      options.rpcUrl,
      { ...candidate.addresses, ...discoveredOutputs },
      candidate.source.factoryDeploymentId,
    )
    recordPath = publishProfileDeploymentRecord(options.profilePath, profile, candidate)
    formatCommitReadyOutput(options.root, recordPath)
    record = loadProfileDeploymentRecord(options.profilePath, profile)
  } else if (record.source.contractVerification === 'pending') {
    // Persist recovered creation evidence before verification, or the next restore discards it.
    // Existing transactions, deployment identity, and already-verified history stay unchanged.
    const recovered: EarnDeploymentRecord['actions'] = {}
    for (const { id } of deploymentActions(profile)) {
      const step = deploymentStep(id)
      const recorded = record.actions[id]
      const transactions = deployed.pending.actions[id]?.transactions
      if (
        step.execution !== 'foundry' ||
        !(step.source || step.creationEvent || step.creates?.length) ||
        recorded?.transactions.length !== 0 ||
        !transactions?.length
      )
        continue
      await assertStepCreation({
        client,
        root: options.root,
        environment: options.environment,
        outputs: record.addresses as Record<string, Address>,
        profile,
        step,
        transactions,
      })
      recovered[id] = { ...recorded, transactions }
    }
    if (Object.keys(recovered).length > 0) {
      const candidate = { ...record, actions: { ...record.actions, ...recovered } }
      // Recovered creation may predate the recorded receipts; widen the claim scan, never narrow it.
      const earliest = await earliestDeploymentBlock(client, candidate.actions)
      if (earliest !== undefined && earliest < BigInt(candidate.deploymentBlock))
        candidate.deploymentBlock = earliest.toString()
      await verifyDeploymentProvenance(client, candidate)
      recordPath = publishProfileDeploymentRecord(options.profilePath, profile, candidate)
      formatCommitReadyOutput(options.root, recordPath)
      record = loadProfileDeploymentRecord(options.profilePath, profile)
    }
  }

  // Every activation action is attempted; the first handoff is reported afterward.
  let activationHandoff: Handoff | undefined
  for (const action of activationActions(profile)) {
    const result = await reconcile([action])
    if (result.kind === 'handoff') activationHandoff ??= result
  }

  let verificationInstructions: string | undefined
  try {
    record = await completeDeploymentSourceVerification(client, { ...options, profile, record })
  } catch (error) {
    // Only an unreachable verifier is pending; a mismatch or non-canonical source fails the command.
    if (!(error instanceof VerifierUnavailableError)) {
      if (!activationHandoff) throw error
      const message = error instanceof Error ? error.message : String(error)
      throw new Error(
        `${message} Activation also waits on ${activationHandoff.action.id}: ${activationHandoff.instructions}`,
        { cause: error },
      )
    }
    verificationInstructions = `Source verification is pending: ${error instanceof Error ? error.message : String(error)} Re-run the same deploy command later; deployed contracts and activation will not be repeated.`
  }

  if (activationHandoff) {
    return {
      state: 'handoff',
      ...summary(record.addresses),
      record,
      recordPath,
      handoff: {
        action: activationHandoff.action,
        instructions: activationHandoff.instructions,
      },
      ...(verificationInstructions
        ? { sourceVerification: 'pending' as const, verificationInstructions }
        : {}),
    }
  }

  if (verificationInstructions) {
    return {
      state: 'verification-pending',
      ...summary(record.addresses),
      record,
      recordPath,
      instructions: verificationInstructions,
    }
  }

  removePendingDeployment(options.profilePath)
  recordPath = publishProfileDeploymentRecord(options.profilePath, profile, record)
  formatCommitReadyOutput(options.root, recordPath)
  return {
    state: 'complete',
    ...summary(record.addresses),
    record,
    recordPath,
    capabilityReadiness: await inspectEarnDeployment(
      client,
      profile,
      { ...(record.addresses as Record<string, Address>), ...discoveredOutputs },
      record.source.factoryDeploymentId,
    ),
  }
}

/**
 * Executes planned actions until they are complete or reach an authority without a local signer.
 * `executeFoundry` lets a disposable chain run the same steps under its own Foundry profile and
 * broadcast directory; `root` is where the `broadcast/` receipts are read.
 */
export async function reconcileEarnProfileActions(
  options: LifecycleOptions & {
    actions: EarnDeploymentAction[]
    discoveredOutputs: Record<string, Address>
    executeFoundry?: (step: Extract<ReconciliationStep, { kind: 'foundry' }>) => void
    profile: EarnDeploymentProfile
  },
): Promise<Extract<ReconciliationStep, { kind: 'complete' | 'handoff' }>> {
  const compilersChecked = new Set<string>()
  const attempted = new Set<string>()
  for (;;) {
    const step = await prepareLifecycleStep({ ...options, attempted })
    if (step.kind === 'complete') return step
    if (step.kind === 'handoff') {
      const authority = {
        action: step.action,
        environment: options.environment,
        outputs: step.pending.outputs,
        profile: options.profile,
        rpcUrl: options.rpcUrl,
      }
      if (step.optional) {
        // Best-effort work on a satisfied step never fails the deploy; the next prepare records the
        // step as found if this run sent nothing.
        attempted.add(step.action.id)
        const execution = await executeAvailableAuthority(authority).catch((error: unknown) => {
          const message = error instanceof Error ? error.message : String(error)
          console.warn(
            `${step.action.id} left for a later run: ${redactRpcCredentials(message, options.rpcUrl, options.environment)}`,
          )
          return undefined
        })
        if (execution && !step.pending.actions[step.action.id])
          await recordAuthorityAction({ ...options, step, transactions: execution.transactions })
        continue
      }
      const execution = await executeAvailableAuthority(authority)
      if (!execution) return step
      await recordAuthorityAction({ ...options, step, transactions: execution.transactions })
      continue
    }

    if (options.executeFoundry) {
      options.executeFoundry(step)
    } else {
      if (isHostedDeploymentChain(options.profile.chainId)) {
        assertFoundryVersion(options.root)
        // Hosted contracts must source verify after broadcast, so resolve the compiler build the
        // verifier needs before each project's first Forge step rather than after it.
        if (!compilersChecked.has(step.root)) {
          sourceVerificationCompilerArguments(step.root, options.environment)
          compilersChecked.add(step.root)
        }
      }
      executeFoundry(step)
    }
    await recordFoundryAction({ ...options, step })
  }
}

async function buildDeploymentRecord(
  client: PublicClient,
  options: {
    pending: PendingDeployment
    committed: EarnDeploymentRecord | undefined
    replaced: ReadonlySet<IntentComponent>
    rpcUrl: string
    environment: NodeJS.ProcessEnv
    profile: EarnDeploymentProfile
    root: string
    target: DeploymentTarget
  },
): Promise<EarnDeploymentRecord> {
  const { profile } = options
  const { outputs } = options.pending
  const addresses = Object.fromEntries(
    deploymentAddressKeysForProfile(profile).flatMap((key) =>
      outputs[key] ? [[key, outputs[key]]] : [],
    ),
  ) as DeploymentAddresses
  const actions = Object.fromEntries(
    deploymentActions(profile).flatMap((action) =>
      options.pending.actions[action.id] ? [[action.id, options.pending.actions[action.id]]] : [],
    ),
  ) as EarnDeploymentRecord['actions']
  const previous = options.committed
  const changed = previous
    ? new Set([
        ...changedIntentComponents(previous.componentDeploymentIntentHashes, profile),
        ...options.replaced,
      ])
    : undefined
  // Carry proof with its creator's unchanged intent, address, and action, not with consumers that may change independently.
  const contracts = Object.fromEntries(
    Object.entries(previous?.source.contracts ?? {}).filter(([name]) => {
      const key = name as DeploymentAddressKey
      const component = deploymentAddressComponents[key]
      return (
        !changed!.has(component) &&
        addresses[key] !== undefined &&
        previous!.addresses[key] === addresses[key] &&
        deploymentActions(profile).every(({ id }) => {
          const step = deploymentStep(id)
          if (step.execution !== 'foundry') return true
          const output =
            step.source?.output ??
            step.creationEvent?.(profile, addresses as Record<string, Address>).output
          const creates = output === key || step.creates?.includes(component)
          return (
            !creates ||
            (step.intent.every((part) => !changed!.has(part)) &&
              isDeepStrictEqual(previous!.actions[id], actions[id]))
          )
        })
      )
    }),
  ) as EarnDeploymentRecord['source']['contracts']
  for (const { id } of deploymentActions(profile)) {
    const step = deploymentStep(id)
    const action = actions[id]
    if (step.execution !== 'foundry' || !action || action.transactions.length === 0) continue
    // Retained history uses its own verified compilation; fresh or recovered evidence uses today's checkout.
    if (
      isHostedDeploymentChain(profile.chainId) &&
      previous &&
      step.source &&
      !step.creationEvent &&
      contracts[step.source.output]
    ) {
      try {
        await verifyRecordedStepCreation({
          client,
          root: options.root,
          rpcUrl: options.rpcUrl,
          environment: options.environment,
          profile,
          record: previous,
          action: id,
        })
      } catch (error) {
        // Keep admitted history pending during outages; completion rechecks its persisted identity before declaring verification.
        if (!(error instanceof VerifierUnavailableError)) throw error
      }
    } else
      await assertStepCreation({
        client,
        root: options.root,
        environment: options.environment,
        outputs: addresses as Record<string, Address>,
        profile,
        step,
        transactions: action.transactions,
      })
  }
  const asset = addresses.asset
  if (!asset) throw new Error('Completed deployment record is missing its asset')
  const [assetDecimals, deploymentBlock] = await Promise.all([
    client.readContract({ address: asset, abi: erc20Abi, functionName: 'decimals' }),
    earliestDeploymentBlock(client, actions),
  ])
  if (deploymentBlock === undefined) {
    throw new Error('Cannot derive deploymentBlock without a successful deployment transaction')
  }
  return {
    version: 4,
    deploymentId: profile.id,
    deployer: profile.deployer,
    owner: profile.owner,
    factories: profile.factories,
    deploymentIntentHash: deploymentIntentHash(profile),
    componentDeploymentIntentHashes: componentDeploymentIntentHashes(profile),
    target: options.target,
    assetDecimals,
    deploymentBlock: deploymentBlock.toString(),
    generatedAt: new Date().toISOString(),
    source: {
      ...captureDeploymentSource({
        profile,
        root: options.root,
        contractVerification: isHostedDeploymentChain(profile.chainId)
          ? 'pending'
          : 'not-applicable',
      }),
      // This record names today's checkout, so a retained source keeps the commit it was admitted from.
      contracts: Object.fromEntries(
        Object.entries(contracts).map(([key, source]) => [
          key,
          'sourceInputsHash' in source ? { commit: previous!.source.commit, ...source } : source,
        ]),
      ),
      verifierUrl: Object.keys(contracts).length > 0 ? previous!.source.verifierUrl : null,
    },
    runtimeCodeHashes: await runtimeCodeHashes(client, addresses),
    addresses,
    actions,
  }
}

async function completeDeploymentSourceVerification(
  client: PublicClient,
  options: LifecycleOptions & { profile: EarnDeploymentProfile; record: EarnDeploymentRecord },
) {
  if (options.record.source.contractVerification !== 'pending') {
    await verifyRecordedDeploymentSources({ client, ...options })
    return options.record
  }
  const verification = await verifyDeploymentSources({ client, ...options })
  const verified: EarnDeploymentRecord = {
    ...options.record,
    source: captureDeploymentSource({
      profile: options.profile,
      root: options.root,
      ...verification,
    }),
  }
  const recordPath = publishProfileDeploymentRecord(options.profilePath, options.profile, verified)
  formatCommitReadyOutput(options.root, recordPath)
  return loadProfileDeploymentRecord(options.profilePath, options.profile)
}

/**
 * Verifies a completed record without rewriting it; explicit resubmission may repair verifier entries.
 * Each `skipLive` flag names a module's `liveCheck`, whose external chain is then reported in
 * `unverified` instead of checked.
 */
export async function verifyEarnProfile(
  options: LifecycleOptions & { skipLive?: readonly string[] },
) {
  const { profile, record } = loadEarnProfileBundle(options.profilePath, options.trustedIdentity)
  const skipLive = options.skipLive ?? []
  const unverified = skipLive.map((flag) => {
    const check = capabilityModules.find((module) => module.liveCheck?.flag === flag)?.liveCheck
    if (!check) throw new Error(`--skip-${flag} names no live check`)
    if (!check.applies(profile)) {
      throw new Error(`--skip-${flag} does not apply: profile ${profile.id} has no ${check.label}`)
    }
    return check.label
  })
  const client = rpcClient(options.rpcUrl)
  const discovered = await discoverOutputs({
    environment: options.environment,
    profile,
    rpcUrl: options.rpcUrl,
    skipLive,
  })
  const target = await discoverDeploymentTarget(client, profile, discovered)
  if (!sameDeploymentTarget(record.target, target)) {
    throw new Error('Deployment record belongs to a different chain or capability identity')
  }
  for (const [key, address] of Object.entries(discovered)) {
    const recorded = (record.addresses as Record<string, Address | undefined>)[key]
    if (recorded && getAddress(recorded) !== getAddress(address)) {
      throw new Error(`Deployment record ${key} does not match its current discovered identity`)
    }
  }
  const outputs = { ...record.addresses, ...discovered }
  const earnVault = requiredOutput(outputs, 'earnVault')
  const inspectedEngine = await client.readContract({
    address: earnVault,
    abi: earnVaultAbi,
    functionName: 'engine',
  })
  const inspection = await verifyEarnDeploymentState(
    profile,
    options.rpcUrl,
    outputs,
    record.source.factoryDeploymentId,
    undefined,
    inspectedEngine,
  )
  await verifyDeploymentProvenance(client, record)
  await verifyRecordedDeploymentSources({ ...options, client, profile, record })
  // Deposits enter the vault's current engine, which an operator migration may have replaced.
  const { engine, engineKind } = await readCurrentEngine(client, {
    creationEngine: engineAddress(profile, outputs),
    engineKind: profile.engine.kind,
    asset: requiredOutput(outputs, 'asset'),
    earnVault,
  })
  // Readiness is reported only for the engine whose owner the inspection above accepted.
  if (engine !== getAddress(inspectedEngine))
    throw new Error('EarnVault engine changed during verification; rerun verify')
  return {
    profile,
    deploymentIntentHash: deploymentIntentHash(profile),
    record,
    readiness: await inspectEngineBindings(client, engineKind, engine),
    capabilityReadiness: inspection,
    unverified,
  }
}

function executeFoundry(step: Extract<ReconciliationStep, { kind: 'foundry' }>) {
  assertFoundryProjectEnvironment(step.root)
  const result = spawnSync('forge', step.arguments, {
    cwd: step.root,
    // The child receives only the deployment allowlist, not the parent's environment.
    env: step.environment as NodeJS.ProcessEnv,
    stdio: 'inherit',
  })
  if (result.error) throw result.error
  if (result.status !== 0) {
    throw new Error(
      `Forge failed while executing ${step.action.id} (status ${result.status ?? 'unknown'})`,
    )
  }
}

/** Formats the published record without giving package-manager children any signing authority. */
export function formatCommitReadyOutput(root: string, outputPath: string) {
  const result = spawnSync('pnpm', ['exec', 'vp', 'fmt', outputPath], {
    cwd: root,
    encoding: 'utf8',
    env: foundryVerificationEnvironment(process.env),
  })
  if (result.error) throw result.error
  if (result.status !== 0) {
    throw new Error(
      `Could not format commit-ready deployment result ${outputPath}: ${result.stderr.trim()}`,
    )
  }
}

/**
 * The live external addresses every configured capability uses but does not deploy, such as a
 * Zone's Portal. With `requireLive: false`, only the L1 is required; `skipLive` lists the
 * `liveCheck` flags of modules that skip their live check.
 */
export async function discoverOutputs(
  options: Omit<DiscoveryOptions, 'requireLive'> & {
    requireLive?: boolean
    skipLive?: readonly string[]
  },
) {
  const { requireLive = true, skipLive = [], ...discovery } = options
  const outputs: Record<string, Address> = {}
  for (const module of capabilityModules) {
    const skipped = module.liveCheck !== undefined && skipLive.includes(module.liveCheck.flag)
    Object.assign(
      outputs,
      await module.discover?.({ ...discovery, requireLive: requireLive && !skipped }),
    )
  }
  return outputs
}

/** Reads the chain's genesis and binds each capability's discovered identity into the target. */
async function discoverDeploymentTarget(
  client: PublicClient,
  profile: EarnDeploymentProfile,
  outputs: Record<string, Address>,
) {
  const genesis = await client.getBlock({ blockNumber: 0n })
  if (!genesis.hash) throw new Error(`Chain ${profile.chainId} has no genesis hash`)
  return deploymentTarget(profile, genesis.hash, outputs)
}

/**
 * Refuses a hosted deployment whose privileged roles are held by an identity anyone can recover
 * from the checked-in `.env.example` template, including an owner defaulted from its deployer.
 */
export function assertNoPublicFixtureAuthority(
  profile: EarnDeploymentProfile,
  fixtureAddresses: ReadonlySet<Address>,
  livePrincipals: readonly PrivilegedPrincipal[] = [],
) {
  const exposed = [...privilegedPrincipals(profile), ...livePrincipals].find(([, address]) =>
    fixtureAddresses.has(getAddress(address)),
  )
  if (exposed) {
    throw new Error(
      `Profile ${profile.id} ${exposed[0]} is the public fixture identity ${exposed[1]} from .env.example`,
    )
  }
}

/** The checked-in deployment environment template at the repository root. */
const environmentTemplate = fileURLToPath(new URL('../../.env.example', import.meta.url))

export function publicFixtureAddresses() {
  const values = parseEnv(readFileSync(environmentTemplate, 'utf8'))
  return new Set(
    Object.entries(values).flatMap(([name, value]) =>
      name.endsWith('_PRIVATE_KEY') &&
      typeof value === 'string' &&
      /^0x[0-9a-fA-F]{64}$/.test(value)
        ? [getAddress(privateKeyToAccount(value as Hex).address)]
        : [],
    ),
  )
}

/**
 * The contracts a resumable pending file holds, including those an interrupted Forge step deployed
 * before its action was recorded, or none when there is no usable file.
 */
async function cachedPendingOutputs(
  client: Pick<PublicClient, 'getCode'>,
  profilePath: string,
  profile: EarnDeploymentProfile,
): Promise<DeploymentAddresses> {
  let pending: PendingDeployment
  try {
    pending = loadPendingDeployment(profilePath, profile)
  } catch {
    return {}
  }
  const outputs: Record<string, Address> = { ...pending.outputs }
  // Forge also writes these while simulating, so an address without code was never deployed.
  for (const [key, address] of Object.entries(pending.latestOutputs ?? {})) {
    const code = await client.getCode({ address })
    if (code && code !== '0x') outputs[key] = address
  }
  return outputs
}

/** Compiles one release contract with the deploy profile and reads its immutable slots. */
export function compiledRuntimeCode(
  root: string,
  contract: string,
  environment: Readonly<Record<string, string | undefined>>,
): CompiledRuntimeCode {
  assertFoundryProjectEnvironment(root)
  const [source, name] = contract.split(':')
  if (!source || !name) throw new Error(`Invalid Foundry contract identifier ${contract}`)
  const bytecode = execFileSync('forge', ['inspect', contract, 'deployedBytecode'], {
    cwd: root,
    encoding: 'utf8',
    env: foundryVerificationEnvironment(environment) as NodeJS.ProcessEnv,
  }).trim()
  if (!isHex(bytecode) || bytecode === '0x') {
    throw new Error(`Forge returned invalid deployed bytecode for ${contract}`)
  }
  const artifact = JSON.parse(
    readFileSync(resolve(root, 'out', 'deploy', basename(source), `${name}.json`), 'utf8'),
  ) as {
    deployedBytecode?: {
      immutableReferences?: Record<string, { start: number; length: number }[]>
    }
  }
  const referenceGroups = Object.values(artifact.deployedBytecode?.immutableReferences ?? {})
  return { bytecode, references: referenceGroups.flat(), referenceGroups }
}
