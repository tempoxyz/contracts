# Yield engines

A yield engine is the contract that holds an Earn deployment's position in one venue. This page is for
integrators choosing an engine and for contributors adding one. It owns the shared engine contract,
installation checks, and the recipe for a new engine kind. Each kind is a module with its own page:

| Kind      | Engine          | Venue              | Provisioning                     | In-kind entry | Queued exits              | Page                                     |
| --------- | --------------- | ------------------ | -------------------------------- | ------------- | ------------------------- | ---------------------------------------- |
| `erc4626` | `ERC4626Engine` | ERC-4626 vault     | Factory from venue, or existing  | Yes           | No                        | [ERC-4626](../modules/erc4626-engine.md) |
| `veda`    | `VedaEngine`    | BoringVault        | Existing engine                  | No            | When a Queue is active    | [Veda](../modules/veda.md)               |
| `propamm` | `PropAMMEngine` | DirectPropAMM pool | Existing engine                  | No            | No                        | [PropAMM](../modules/propamm.md)         |
| None      | `HoldEngine`    | None (holds asset) | Contract only (no registry kind) | No            | No                        | [Hold](../modules/hold.md)               |
| `upshift` | `UpshiftEngine` | Upshift vault      | Existing engine                  | No            | Yes, without cancellation | [Upshift](../modules/upshift.md)         |

Every kind supports immediate redemption, and every kind but `upshift` exact withdrawal. Tooling,
localnet, and E2E
read each kind's properties from the shared
[engine registry](../../../deployments/modules/earn/engines/index.ts) instead of branching on the kind.
`HoldEngine` has no registry kind, so the lifecycle, localnet and E2E cannot deploy it; it is
deployed by hand ([Hold deployment](../modules/hold.md#deployment)). `UpshiftEngine` supports
immediate redemption but not exact withdrawal.

## Engine contract

The [engine interfaces](../../../src/interfaces/earn/engines/) define custody, valuation and exits.
[Binding checks](../../../deployments/modules/earn/engines/binding.test.ts) test installation;
the [vault](../../../src/earn/core/EarnVault.sol) measures custody and receiver deltas instead of
trusting a venue's returned amounts. The engine needs a discoverable exit, not just a deposit entry
point. Cached capabilities must stay valid for the life of the binding.

Fee-enabled deployments rely on the engine's NAV views to crystallize irreversible fee shares.
Production valuations must be fresh, manipulation-resistant, and consistent with realistically
redeemable value; a bad or reverting valuation stops fee-enabled actions rather than reusing stale
data. An engine is only as safe as its venue: pause controls, fee behavior, illiquidity, share
inflation, oracle manipulation, report staleness, and insolvency can affect deposits, exits,
and fee calculation.

## Installation

A profile names either an existing engine `address` or, for a kind whose definition has a
`factory`, a `venue` from which the lifecycle provisions an engine
([ERC-4626 factory](../modules/erc4626-engine.md#factory)). Before any broadcast the
[deployment lifecycle](../../deployment/deployment.md) checks an existing engine for runtime code, a
nonzero asset, and the kind's own `inspectBindings`. An engine that is already bound must be bound
to this profile's EarnVault and owned by an accepted owner. `bind-core` then calls
`initializeEarnVault(earnVault, owner)` when the deployer key holds the engine, or emits a handoff
for the current engine owner.

Ownership handoffs are two-step and leave the profile and record unchanged: the nominee
accepts the EarnVault operator role and engine ownership separately. Reconciliation, `verify`, and
inspection therefore accept a bound engine owned either by the profile owner or by the EarnVault's
current operator.

## Adding an engine

Before writing a new engine, establish:

1. the exact asset and share units;
2. who holds venue shares at every point;
3. whether exits execute immediately, asynchronously, or both;
4. how the EarnVault can independently measure deposits and exits;
5. how partial liquidity, blocked receivers, and cancellation behave;
6. how EarnVault contributions are deposited and reflected in redeemable NAV;
7. which roles can move backing or change venue configuration; and
8. how active and queued positions are valued in the base asset, including freshness and
   manipulation bounds.

A new engine should not require changes to EarnVault, EarnShare, or the Earn router. If it does,
the proposed interface is probably leaking venue behavior into the persistent layers.

### Recipe

A new kind `<kind>` (for example `propamm`) with engine contract `<Name>Engine` adds seven files,
registers itself in four existing files with an import, list entry, or table row, and regenerates
the ABI module. Every other workspace reads the new kind from those registrations.

New files:

| File                                       | Contents                                                                                                                                 |
| ------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `src/earn/engines/<kind>/<Name>Engine.sol` | The engine and any periphery contracts                                                                                                   |
| `test/earn/engines/<kind>/*.t.sol`         | Foundry tests                                                                                                                            |
| `deployments/modules/engines/<kind>.ts`    | One `defineEngine` ([fields](#definition-fields))                                                                                        |
| `localnet/src/earn/engines/<kind>.ts`      | Its `LocalEngine` ([fields](#localnet-and-e2e))                                                                                          |
| `localnet/script/DeployLocal<Kind>.s.sol`  | Contract `DeployLocal<Kind>Script is FixtureScript`, one `broadcast` function per fixture; local fixture contracts go in `localnet/src/` |
| `e2e/engines/<kind>/engine.ts`             | `export const engine: E2eEngine` ([fields](#localnet-and-e2e))                                                                           |
| `docs/modules/<kind>.md`                   | The kind's one owning page                                                                                                               |

Registrations:

| File                                                                                         | Change                                                                                                                       |
| -------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| [`deployments/modules/engines/index.ts`](../../../deployments/modules/earn/engines/index.ts) | Import the definition and add it to `registry`                                                                               |
| [`localnet/src/engines/index.ts`](../../../localnet/src/engines/index.ts)                    | Import the `LocalEngine` and add it to `localEngines`, typed `Record<EngineKind, LocalEngine>`, so type checking requires it |
| [`.github/workflows/local-zone.yml`](../../../.github/workflows/local-zone.yml)              | Add `<kind>` to `matrix.variant`; `e2e/harness/modules.test.ts` requires the list to equal `engineKinds`                     |
| This page                                                                                    | Add a row to the [engine table](#yield-engines)                                                                              |
| [`deployments/abis/generated.ts`](../../../deployments/abis/generated.ts)                    | Regenerate: `forge build src script test localnet`, then `pnpm --filter @tempoxyz/contracts abis`                            |

[ABI generation](../../../deployments/abis/generate.ts) exports every deployable contract under `src/`
as `<name>Abi` (`PropAMMEngine` becomes `propAMMEngineAbi`) and every `script/earn/deploy/` and
`localnet/script/` script's state-changing entry points as `<name>ScriptAbi`, so a new
contract needs no entry there. Add a venue built in another repository to
[`deployments/abis/external.ts`](../../../deployments/abis/external.ts). Export an engine's helpers from
[`deployments/index.ts`](../../../deployments/index.ts) only when its localnet or E2E module imports
them, as `quotePropAMMRoute` is.

A kind whose engines the lifecycle provisions from a venue also adds:

- the factory contract under `src/earn/engines/` and its tests;
- a `script/earn/deploy/` script whose `run(Input)` deploys an engine and whose
  `<releaseKey>Factory(uint256 expectedChainId)` deploys the ownerless factory, encoded by the
  definition's `deployInput` and `releaseInput`
  ([`DeployERC4626Engine.s.sol`](../../../script/earn/deploy/DeployERC4626Engine.s.sol)); and
- the `releaseKey` in each hosted network's `canonicalReleases.<network>.factories` in
  [`releases.ts`](../../../deployments/core/releases.ts) (`mainnet` and `moderato`), with the
  reviewed factory address or `null` until it is released there. The entry is typed
  `Record<EngineFactoryKey, Address | null>`, so type checking fails until every network has the
  key ([releases](../../deployment/deployment.md#releases)).

### Definition fields

The [engine type](../../../deployments/modules/earn/engines/engine.ts) defines the required reads,
quotes and optional factory hooks. The [registry](../../../deployments/modules/earn/engines/index.ts)
derives the supported kinds; the [boundary test](../../../deployments/modules/earn/engines/boundary.test.ts)
keeps kind-specific logic out of generic code.

### Localnet and E2E

A `LocalEngine` has:

- `provision`, which deploys the venue fixtures, and the engine too when the profile binds an
  existing one (use `deployAsEngineOwner` so the run exercises the `bind-core` handoff);
- an optional `validate` of the provisioned fixtures beyond the shared stack inspection;
- `profileEngine(target)`, the profile `engine` for the venue or engine;
- the EarnShare and venue token `metadata`; and
- `hostedFixture`: `false` for a local-only kind, or `{ overPathUsd, engineConstructorArgs? }` for
  the hosted fixture bootstrap (`pnpm e2e:fixture`).

Test fixtures are not periphery. `provision` returns them by name as `engineFixtures`, a hosted test
profile records them in its `fixture.json`, and E2E reads them through
`engineFixtures(context, names)`.

`e2e/engines/index.ts` imports every `e2e/engines/<kind>/engine.ts` and fails unless the folders
match `engineKinds`. An `E2eEngine` supplies `quoteRedeem`, the exact assets an immediate
redemption pays, and optional hooks such as `morphoFeeWrapper`. Cases never select by kind: they
declare `requiredCapabilities` or `requiredEngineHooks`, so they run on every engine that supports
them. CI runs `pnpm e2e:local -- --variant <kind> --all` for each kind.

### Related pages

Per-holder moves into and between stacks are in
[existing vault migration](../modules/migration.md). Venue review and launch checks are in the
[production readiness checklist](../architecture/security-and-privacy.md#production-readiness-checklist).
