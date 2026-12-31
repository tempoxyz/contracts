import type { AbiEvent, Address, Hex, PublicClient } from 'viem'

type ReadClient = Pick<PublicClient, 'readContract'>

/** One engine-specific contract a stack records beside its engine and venue. */
export type PeripheryContract = {
  /** Key in `DeploymentContracts.periphery`. */
  name: string
  /** The contract may be absent from a stack, e.g. an inactive Veda Queue. */
  optional?: true
}

/** The stack contracts an engine reads to quote. */
export type EngineStack = { asset: Address; engine: Address; venue: Address }

/** Live deposit readiness an engine reports beyond its immutable bindings; never a guarantee. */
export type EngineReadiness = {
  scope: 'deposit'
  status: 'ready' | 'blocked'
  blockers: string[]
  warnings: string[]
}

/**
 * Everything tooling, localnet, and E2E know about one engine kind, so they look it up
 * instead of branching on the kind. Each kind is one `defineEngine` module in this directory,
 * registered once in `index.ts`. Reads use only `viem` and generated ABIs, so the browser-safe entry
 * can import every engine.
 */
export type Engine = {
  /** Short product name, used in logs and errors. */
  label: string
  /** The Earn engine contract. */
  engineContract: string
  /** Solidity source of `engineContract`, for source verification. */
  engineSource: string
  /**
   * A contract the engine's constructor creates with the engine as its every immutable. Admission of an
   * existing engine masks the immutable naming it, so it checks that contract's code as well.
   */
  createdContract?:
    | {
        contract: string
        source: string
        readAddress(client: ReadClient, engine: Address): Promise<Address>
      }
    | undefined
  /** The venue the engine holds shares of. */
  venueLabel: string
  /**
   * Engine-specific contracts a stack records in `contracts.periphery`, in record order. The
   * engine's own module reads them through a typed view.
   */
  periphery: readonly PeripheryContract[]
  /** Contract that solves queued exits, when the engine queues them. */
  exitSolver?: string | undefined
  /** Actions a stack over this engine advertises beyond deposit, which every stack offers. */
  capabilities: {
    /** Existing venue shares can enter Earn without redeeming to the asset. */
    inKindDeposit: boolean
    /** EarnShare redeems for the asset immediately. */
    redeem: boolean
    /** Immediate redemption with a minimum-assets bound. */
    boundedRedeem: boolean
    /** Immediate withdrawal of an exact asset amount. */
    exactWithdraw: boolean
    /** Exits may queue and settle later through the venue's withdrawal queue. */
    asyncRedeem: boolean
  }
  /**
   * Present when the lifecycle can provision the engine from a venue through a shared factory; a
   * profile can then name `engine.venue` instead of a reviewed, deployed `engine.address`.
   */
  factory?: EngineFactory | undefined
  /**
   * The engine holds no asset between calls and every balance check it makes is a before/after delta,
   * so the lifecycle sends it 1 base unit of the stack asset to keep that balance slot nonzero.
   */
  idleAssetResidue?: true | undefined
  /** Identifies a supported adapter after an operator changes the vault's current engine. */
  recognizes(client: ReadClient, engine: Address): Promise<boolean>
  /** Runtime capabilities override defaults when an engine's configuration makes them conditional. */
  readCapabilities?(client: ReadClient, engine: Address): Promise<Partial<Engine['capabilities']>>
  /** Raw engine-share units used by an empty EarnVault's conversion anchor. */
  shareScale(client: ReadClient, engine: Address): Promise<bigint>
  /** The venue a deployed engine holds shares of, read from the engine itself. */
  readVenue(client: ReadClient, engine: Address): Promise<Address>
  /** The `contracts.periphery` a deployed engine reports, when the kind declares periphery. */
  readPeriphery?(client: ReadClient, engine: Address): Promise<Record<string, Address>>
  /**
   * Binding inspection beyond the shared stack checks; mismatches throw. `ready` also requires live
   * deposit readiness, while `bindings` reports it when the engine has one.
   */
  inspectBindings?(
    client: Pick<PublicClient, 'getCode' | 'readContract'>,
    engine: Address,
    mode: 'ready' | 'bindings',
  ): Promise<EngineReadiness | undefined>
  /** Engine shares a deposit of `assets` mints at the current state; EarnVault converts them. */
  quoteDeposit(client: ReadClient, stack: EngineStack, assets: bigint): Promise<bigint>
  /**
   * The fewest and most engine shares a deposit of `assets` can mint, for an engine whose venue has no
   * exact deposit preview. Without it, `quoteDeposit` is taken as exact.
   */
  quoteDepositRange?(
    client: ReadClient,
    stack: EngineStack,
    assets: bigint,
  ): Promise<{ least: bigint; most: bigint }>
}

/** The shared factory that provisions one engine kind from a venue. */
export type EngineFactory = {
  /** The factory contract. */
  contract: string
  /** Solidity source of `contract`. */
  source: string
  /**
   * The factory's key in a shared release, `profile.factories`, and committed records. It also names
   * the release entry point and the pending runtime hash (`<releaseKey>Factory`).
   */
  releaseKey: string
  /** `path:Contract` of the Foundry script the `deploy-engine` step runs. */
  deployScript: string
  /** Creation event emitted once by the shared factory. */
  creationEvent: AbiEvent
  /** Calldata for `deployScript`'s typed `run(Input)`. */
  deployInput(input: EngineDeployInput): Hex
  /** Calldata for `deployScript`'s release entry point `<releaseKey>Factory(uint256 expectedChainId)`. */
  releaseInput(expectedChainId: bigint): Hex
  /** The engine the factory deploys for this input, whether or not it exists yet. */
  predictEngine(
    client: ReadClient,
    factory: Address,
    input: Pick<EngineDeployInput, 'deploymentId' | 'venue' | 'owner'>,
  ): Promise<Address>
  /** ABI-encoded constructor arguments of a factory-deployed engine, for source verification. */
  engineConstructorArgs(input: Pick<EngineDeployInput, 'venue' | 'owner'>): Hex
  /** The asset a venue accepts, which the provisioned engine adopts. */
  venueAsset(client: ReadClient, venue: Address): Promise<Address>
}

export type EngineDeployInput = {
  expectedChainId: bigint
  deploymentId: Hex
  factory: Address
  venue: Address
  /** Holds the unbound engine until binding transfers it to `finalOwner`. */
  owner: Address
  finalOwner: Address
  /** Pending-state path the script writes its outputs to. */
  outputPath: string
}

/** Declares an engine module, keeping its literal factory release key for the release types. */
export function defineEngine<const Definition extends Engine>(engine: Definition) {
  return engine
}

/** The `<releaseKey>Factory` entry point name, also the factory's key in serialized release hashes. */
export function factoryReleaseEntryPoint<const Key extends string>(factory: { releaseKey: Key }) {
  return `${factory.releaseKey}Factory` as const
}

/**
 * The step that deploys a factory's shared release: its `deployScript`'s `<releaseKey>Factory`
 * entry point, one CREATE of the ownerless factory.
 */
export function factoryReleaseStep(factory: EngineFactory, expectedChainId: bigint) {
  return {
    name: `${factory.deployScript.split(':')[1]}.${factoryReleaseEntryPoint(factory)}`,
    target: factory.deployScript,
    calldata: factory.releaseInput(expectedChainId),
  }
}
