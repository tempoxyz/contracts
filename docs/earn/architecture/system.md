# System architecture

An EarnShare represents a claim on a changing amount of backing. The vault and token persist
when the venue changes. The engine, not the vault, holds the venue position.

[Vault interface](../../../src/interfaces/earn/IEarnVault.sol) · [Flows](flows.md) · [Fees](fees.md) ·
[Engines](../integrations/engines.md) · [Private routing](../modules/zone-router.md) · [Rewards](../modules/rewards.md).

## Units

Distinguish base `assets`, holder `earnShares` and the engine’s raw custody units (`engineShares`).
A venue token is not interchangeable with an EarnShare. See the [engine interface](../../../src/interfaces/earn/engines/IEarnEngine.sol).

## EarnShare

Yield changes redemption value, not token balances. The [factory tests](../../../test/earn/core/EarnFactory.t.sol)
cover issuance and policy binding. Choose the [transfer policy](../../../deployments/modules/earn/access-policy/)
before creation: the factory relinquishes its administrator role.

## Whole-pool engine migration

Choose `UserOnly` for individual exits and re-entry. `OperatorEnabled` permanently makes the
[operator](security-and-privacy.md#earnvault-operator) a custody trust boundary: it can move the
entire position, including surplus. Plan around open claims and liquidity: queued exits cannot
fund an atomic migration. [Migration tests](../../../test/earn/core/EarnVaultMigration.t.sol).

## Custody model

| Asset or state                  | Custodian                                                     |
| ------------------------------- | ------------------------------------------------------------- |
| Active backing                  | Current engine, as managed venue shares                       |
| Quarantined venue-share surplus | Current engine; excluded from active Earn accounting          |
| Public EarnShare                | User or integration                                           |
| Private EarnShare               | Zone Portal on Tempo, represented privately in the Zone       |
| Open async claim                | EarnVault record and engine queue; fee snapshot in `EarnFees` |
| Unclaimed fee EarnShare         | `EarnFees`                                                    |

## Accounting anchors

Use the [accounting invariants](../../../test/earn/core/EarnVaultAccountingInvariant.t.sol)
and [rounding tests](../../../test/earn/core/EarnRoundingAndGuards.t.sol) for conversion rules.
Do not use token supply as active supply: two units keep balance slots open.
[Share residue](../../../test/earn/core/EarnVaultShareResidue.t.sol) is distinct from a queued claim.

`EngineShareShortfallReconciled` signals missing custody, not a price decline.
Pause new exposure and investigate while preserving exits. A contribution restores backing
without minting principal shares; an ordinary deposit should not recapitalize old holders.

### Reward-admission limit

The reward limit is an admission check, not a global ceiling. Exit rounding can block subsequent
rewards in a small pool; venue yield changes share value rather than share count.
The [managed-assets cap](../../../test/earn/core/EarnVaultCapacity.t.sol) likewise limits voluntary inflows, not exits or future value.

## Roles and authority

[Authority boundaries](security-and-privacy.md#authority-boundaries) · [Operator and emergency roles](../../../test/earn/core/EarnVaultControls.t.sol) · [Fee authority](fees.md#configuration-and-authority).

## Core invariants

[Core accounting](../../../test/earn/core/EarnVaultAccountingInvariant.t.sol) · [Vault state transitions](../../../test/earn/core/EarnVaultInvariant.t.sol) · [Venue composition](../../../test/earn/engines/erc4626/ERC4626CompositionInvariant.t.sol) · [Asynchronous claims](../../../test/earn/core/EarnVaultAsync.t.sol) · [Fee allocation](../../../test/earn/core/EarnFeeMathFuzz.t.sol) · [Factory bindings](../../../test/earn/core/EarnFactory.t.sol) · [Access and pause controls](../../../test/earn/core/EarnVaultControls.t.sol).
