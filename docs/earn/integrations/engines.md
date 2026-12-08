# Yield engines

A yield engine holds a vault’s position in a venue. The [engine registry](../../../deployments/modules/earn/engines/index.ts)
defines the kinds the deployment tooling supports. For venue-specific integration details see
[ERC-4626](../modules/erc4626-engine.md), [Veda](../modules/veda.md), [PropAMM](../modules/propamm.md)
or [Upshift](../modules/upshift.md). A Veda queue must be active for queued exits; an Upshift queued
exit cannot be cancelled. [Hold](../modules/hold.md#deployment) holds the asset itself and is
deployed separately, not through the registry.

## Engine contract

An engine is bound to one EarnVault: only that vault can use it to move backing. The
[vault](../../../src/earn/core/EarnVault.sol) measures the change in its engine shares or the
recipient’s asset balance rather than trusting a venue’s return value. When installing an engine,
the vault checks which [operations](../../../src/interfaces/earn/engines/) it supports, such as
immediate redemption or exact withdrawal. An operation the vault caches as supported must stay available
for as long as that engine is installed.

When fees are enabled, the vault uses the engine’s estimate of its holdings’ asset value to mint
EarnShare for fee recipients. An overstated value can mint too many shares; minting cannot be undone.
Production valuations must be fresh, manipulation-resistant, and consistent with realistically
redeemable value; a bad or reverting valuation stops fee-enabled actions rather than reusing stale
data. An engine is only as safe as its venue: pause controls, fee behavior, illiquidity, share
inflation, oracle manipulation, report staleness, and insolvency can affect deposits, exits,
and fee calculation.

## Installation

A [deployment profile](../../../profiles/README.md) is the JSON description of the intended stack.
It either selects an existing engine or names a venue for a [factory](../modules/erc4626-engine.md#factory)
to wrap. The [binding checks](../../../deployments/modules/earn/engines/binding.test.ts) validate
the engine against that vault. If the deployer does not own an unbound engine, the
[deployment workflow](../../deployment/deployment.md#authority-boundaries) hands initialization
to the engine owner.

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

Use the [typed engine definition](../../../deployments/modules/earn/engines/engine.ts) and register it
in the [deployment registry](../../../deployments/modules/earn/engines/index.ts). If the kind needs
a deployable factory, the [ERC-4626 definition](../../../deployments/modules/earn/engines/erc4626.ts)
shows how to encode deployment and verify a release; keep an unreleased factory unset rather than
inventing an address.

### Localnet and E2E

The [local registry](../../../localnet/src/engines/index.ts) requires a fixture adapter for each kind;
the [E2E registry](../../../e2e/engines/index.ts) checks the discovered adapters against the same
kinds. The [selection tests](../../../e2e/harness/modules.test.ts) check that each kind actually runs
in CI. Keep fixture-only addresses in the fixture record, not the production profile.

### Related pages

Per-holder moves into and between stacks are in
[existing vault migration](../../../e2e/modules/zone/migration.ts). Venue review and launch checks are in the
[production readiness checklist](../architecture/security-and-privacy.md#production-readiness-checklist).
