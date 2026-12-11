# ERC-4626 engine

[ERC4626Engine](../../../src/earn/engines/erc4626/ERC4626Engine.sol) requires atomic deposits,
redemptions and exact withdrawals. Review the venue’s actual redeemable value including exit fees:
the engine’s valuation does not expire. Its immutable venue has a standing allowance to avoid
recreating storage slots. [Venue tests](../../../test/earn/engines/erc4626/) · [In-kind entry](../../../test/earn/core/EarnVaultVenueShares.t.sol).

## Factory

[Factory and address prediction](../../../src/earn/engines/erc4626/ERC4626EngineFactory.sol) ·
[Owner, salt and duplicate-deployment checks](../../../test/earn/engines/erc4626/ERC4626EngineFactory.t.sol) ·
[Reviewed releases](../../deployment/deployment.md#releases).

**Why a concrete factory:** integrators create reviewed engines through ordinary contract calls
instead of broadcasting arbitrary creation bytecode, and the factory predicts addresses while
assigning the setup owner directly. Each engine kind that the lifecycle provisions therefore needs
its own reviewed factory, and the setup owner still binds the engine after core creation.

## Deployment

Use the [profile schema](../../../profiles/README.md#schema) to choose a venue with a nonempty name
and symbol, or provide an existing unbound engine for metadata overrides. See [installation](../integrations/engines.md#installation).

## Failure modes

The engine adds no liquidity of its own: a paused, illiquid, or fee-charging venue makes deposits or
exits revert or deliver less, and the receiver-measured bounds turn any underdelivery into a
revert rather than a loss. `NoVenueSharesReceived` means the venue minted nothing (or an in-kind
transfer moved nothing). A manipulable `previewRedeem` affects fee crystallization and NAV, so the
venue must be dedicated or gated and reviewed against the
[production readiness checklist](../architecture/security-and-privacy.md#production-readiness-checklist).
