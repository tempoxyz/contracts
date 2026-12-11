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

Establish who holds each asset, which exits remain possible under partial liquidity or a blocked
receiver, and how the vault independently measures movements and values active and queued claims.
Venue-specific behavior belongs behind the [engine interface](../../../src/interfaces/earn/engines/).

[Typed definitions](../../../deployments/modules/earn/engines/engine.ts) · [Local fixtures](../../../localnet/src/engines/index.ts) · [E2E coverage](../../../e2e/harness/modules.test.ts).

### Related pages

Per-holder moves into and between stacks are in
[existing vault migration](../../../e2e/modules/zone/migration.ts). Venue review and launch checks are in the
[production readiness checklist](../architecture/security-and-privacy.md#production-readiness-checklist).
