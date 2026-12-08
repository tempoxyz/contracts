# System architecture

This page is the accounting specification of the core stack: what each contract owns, how active
backing, quarantined surplus, and pending claims stay separate, who may change what, and where to run the
invariant tests. Fee economics are in [Earn fees](fees.md), transaction order in
[flows](flows.md), trust assumptions in [security and privacy](security-and-privacy.md), and function
signatures in the [contract reference](../reference/contracts.md). Audit coverage is on the
[audits page](../../audits.md).

## Goal

Tempo Earn gives every integrator the same onchain shape for vault-backed yield. A native,
non-rebasing TIP-20 EarnShare represents ownership. A persistent `EarnVault` is its sole issuer and
keeps accounting stable when the yield venue changes. The engine is the adapter that holds the position in the underlying yield venue. An
ownerless `EarnFees` module holds fee state and fee custody. An optional ownerless router adds
closed-loop private deposits and redemptions from one Tempo Zone.

The architecture has four layers:

1. **Core stack:** EarnShare, `EarnVault`, `EarnFees`, and one current engine.
2. **Yield integration:** a single-EarnVault engine that exclusively holds venue shares.
3. **Private routing:** one ownerless, immutable `SingleZoneEarnRouter` per Zone-connected stack.
4. **Optional periphery:** `EarnContributionController`, `EarnMerkleRewardDistributor`, and the Veda
   registry and forwarding solver.

## Scope

[Earn interfaces](../../../src/interfaces/earn) · [Deployable capabilities](../../../deployments/modules/earn).

The contracts do not supply an end-user API, identity provider, portfolio allocator or commercial policy.

## Units

Amounts on these pages are named by unit ([glossary](../glossary.md) for other terms):

| Term           | Meaning                                                                                                                                                              |
| -------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Earn stack     | One EarnShare, `EarnVault`, `EarnFees`, and current engine.                                                                                                          |
| `earnShares`   | EarnShare token units.                                                                                                                                               |
| `engineShares` | The current engine's raw custody units (`IEarnEngine.totalShares`).                                                                                                  |
| `venueShares`  | The token an engine holds: ERC-4626 or BoringVault shares, or a DirectPropAMM pool's base token. Every implemented engine counts one engine share as one unit of it. |
| `assets`       | Units of the EarnVault and engine's immutable base asset.                                                                                                            |

## Topology

```mermaid
flowchart TB
    EngineFactory["ERC4626EngineFactory"]
    Factory["EarnFactory"]
    RewardsFactory["EarnRewardsFactory"]
    Token["EarnShare<br/>native TIP-20"]
    EarnVault["EarnVault<br/>issuer, anchor"]
    Fees["EarnFees<br/>fee state and claim custody"]
    Engine["Current IEarnEngine<br/>single EarnVault"]
    Venue["Yield venue"]

    Public["Public caller"]
    RewardFunder["Reward funder"]
    RewardOps["Tempo API rewards"]
    Zone["Selected Tempo Zone"]
    ZoneRouter["SingleZoneEarnRouter<br/>scoped closed-loop callbacks"]
    Swap["Immutable DirectPropAMM pool<br/>1:1 par conversion"]
    Controller["EarnContributionController<br/>optional"]
    Rewards["EarnMerkleRewardDistributor<br/>optional EarnShare-only settlement"]

    Factory --> Token
    Factory --> EarnVault
    Factory --> Fees
    RewardsFactory -. "existing-vault installation" .-> Controller
    RewardsFactory -. "existing-vault installation" .-> Rewards
    EngineFactory -. "ERC-4626 only" .-> Engine
    EarnVault <--> Token
    EarnVault --> Fees
    EarnVault <--> Engine
    Engine <--> Venue

    Public --> EarnVault
    Zone --> ZoneRouter
    ZoneRouter --> EarnVault
    ZoneRouter --> Swap
    Token -. "may be held privately" .-> Zone
    RewardOps -. "typed operations" .-> Controller
    RewardOps -. "roots and payouts" .-> Rewards
    RewardFunder -->|"approved base asset"| Controller
    RewardFunder -->|"approved base asset"| Rewards
    Controller -->|"contribute; no funder EarnShare"| EarnVault
    Rewards -->|"deposit; receive backed EarnShare"| EarnVault
    Rewards -->|"EarnShare payout; no core authority"| Public
```

## Core responsibilities

### EarnShare

EarnShare is created by the canonical Tempo TIP-20 factory. It is non-rebasing: yield changes the
assets each EarnShare redeems for, not holder balances. The factory names it after the engine
(`"<engine name> (Earn)"`, symbol `"<engine symbol>E"`) and gives it an empty currency, so an
EarnShare is never treated as a USD stablecoin for fee payment or the stablecoin DEX.

`EarnVault` is the sole issuer. During creation the factory administers the TIP-20, grants the
EarnVault issuer membership, attaches the transfer policy, and then revokes its own administrator
role without installing a replacement. No live account can add an issuer or change the policy ID.
Neither `EarnFees`, an engine, the router, nor optional periphery holds mint or burn authority.

A protected deployment attaches an existing simple TIP-403 whitelist that governs minting, holding,
transfers, and exits ([access policy](../modules/access.md)); an open deployment keeps the
always-allow policy `1`.

### EarnVault

The vault mints shares on deposit and burns them on exit; it persists when its engine changes. Its [public interface](../../../src/interfaces/earn/IEarnVault.sol) and
[core tests](../../../test/earn/core/EarnVaultCore.t.sol) define what a caller can do with principal and shares.

### EarnFees

Every EarnVault has exactly one deterministic, ownerless `EarnFees` clone holding versioned fee
configurations, the high-water mark and target, rounding remainders, recipient claim ledgers, and
async-request fee snapshots. Only its EarnVault may mutate it, and only the EarnVault mints the fee
EarnShare it calculates. Its rules are in [Earn fees](fees.md).

### Yield engines

An engine serves one EarnVault, uses the same immutable base asset, and holds the venue shares. The
EarnVault separately records how many of those raw shares are managed backing for active EarnShare;
any raw shares above that count are quarantined surplus. After its one-time binding, only the
EarnVault can change the venue position. The engine interface, ERC-165 capabilities, installation
rules, and each engine's behavior are in [yield engines](../integrations/engines.md).

### EarnFactory

`EarnFactory` holds immutable locked `EarnVault` and `EarnFees` implementations and creates
EarnShare, the EarnVault proxy, and its `EarnFees` clone atomically around an already-deployed,
unbound engine, which the engine's setup owner then binds. The creation sequence is in the
[contract reference](../reference/contracts.md#earnfactory).

## Whole-pool engine migration

The `controls.migrationMode` input to `EarnFactory.deploy` fixes the authority at deployment, with no setter. `UserOnly` permanently
disables `migrateEngine`; users move their own positions through the ordinary exit and entry paths.
`OperatorEnabled` lets only the operator (the account authorized to manage the vault) call
`migrateEngine(newEngine, minNewEngineShares, minAssetsRetained)` to move the entire pool, including
quarantined raw-share surplus, to a replacement engine. The operator
[timelock or multisig](security-and-privacy.md#earnvault-operator) is therefore a custody trust boundary.

Migration requires no open async claims. The replacement must expose the base engine interface and
an exit capability, use the same base asset, bind reciprocally to this EarnVault, and have a nonzero
share scale. When old raw custody exists, both output bounds must be nonzero. The old engine must
redeem all raw custody immediately; queued-only or illiquid exits cannot migrate. The vault
checkpoints fees, measures the redeemed assets and replacement-share increase, and requires the
replacement to consume all redeemed assets, and revokes the old engine's standing base-asset approval.
Any failed leg reverts the entire transaction.

After the fee checkpoint, EarnShare supply stays unchanged. The vault maps the old managed/raw
share ratio into the replacement denomination, rounding at most one replacement share toward
managed backing and rejecting more than one basis point of managed-value error. The [migration tests](../../../test/earn/core/EarnVaultMigration.t.sol) exercise minimum outputs for the whole position and for its managed portion, including the dust exception.

## Private routing

An optional ownerless `SingleZoneEarnRouter`, deployed after its EarnVault, lets accounts in one
Tempo Zone deposit and redeem through authenticated withdrawal callbacks, converting a fixed private
asset at exact par when it differs from the vault asset. It holds no economic state and has no
authority over the EarnVault, which stores no route configuration. Its contract, flows, and trust
boundaries are in [Tempo Zones](../modules/zone-router.md).

## Optional periphery

`EarnContributionController` and `EarnMerkleRewardDistributor` hold no EarnShare issuer or
EarnVault configuration authority; `EarnRewardsFactory` installs them on an existing EarnVault. They
are specified in [rewards](../modules/rewards.md).

## Custody model

| Asset or state                  | Custodian                                                     |
| ------------------------------- | ------------------------------------------------------------- |
| Active backing                  | Current engine, as managed venue shares                       |
| Quarantined venue-share surplus | Current engine; excluded from active Earn accounting          |
| Public EarnShare                | User or integration                                           |
| Private EarnShare               | Zone Portal on Tempo, represented privately in the Zone       |
| Open async claim                | EarnVault record and engine queue; fee snapshot in `EarnFees` |
| Unclaimed fee EarnShare         | `EarnFees`                                                    |

Engines, the router, and reward periphery document their own transient or engine-specific custody on
their [module pages](../README.md#capability-modules).

## Accounting anchors

### Conversion anchor

The EarnVault converts between EarnShare and engine shares at the stored anchor
`anchorEngineShares : anchorEarnShares`, using floor rounding except where an exact withdrawal
rounds the EarnShare charge up. Whenever supply or managed backing is zero, including at
initialization, the anchor resets to whole units of each token:

```text
anchorEngineShares = engine.shareScale()
anchorEarnShares   = 10 ** EarnShare.decimals()
```

Every economic action ends by restating the anchor from actual state, so after each action:

```text
convertToEngineShares(totalEarnShares()) == engineShares()
```

`totalEarnShares()` is the active supply: EarnShare total supply minus the 2 units `initialize` mints,
1 to the EarnVault and 1 to `EarnFees`, which count as burned so neither balance slot is ever emptied.
Neither unit leaves: the EarnVault never approves a spender of its EarnShare and moves out only
EarnShare it took in within the same call, and `EarnFees` pays out only recorded claims. EarnShare
anyone sends either contract stays active supply. When active supply is zero,
managed backing is zero too: the next action moves any engine shares left over to surplus.

`isAccountingAligned()` reports this equality and nothing else: the anchor stores active supply, which
never counts the minted units, so no other supply needs checking. Deposits and exits change backing and supply
proportionally. Fee mints add supply without backing; contributions and surplus absorption add
backing without supply.
Each restates the anchor against the resulting pair.

### Managed backing and quarantined surplus

`engineShares()` is the managed count, capped at the engine's raw `totalShares()`;
`surplusEngineShares()` is any raw custody above it. `totalAssets()` values only managed shares,
so surplus does not affect fees, quotes, deposits, or exits.

- An engine deposit's reported shares must equal the measured raw-share increase. A principal entry
  then keeps as managed only the engine shares its minted EarnShare represents; the floor-rounding
  remainder stays surplus.
- Engine shares transferred directly to the engine stay surplus. Anyone may call
  `absorbEngineShareSurplus` to recognize some of it as a reward, subject to the deposit pause, the
  managed-assets limit, and the reward-admission limit.
- Every fee checkpoint first reconciles managed shares against raw custody. If raw custody has
  fallen below the managed count, the managed count drops to it and the EarnVault emits
  `EngineShareShortfallReconciled` with the previous managed count, observed custody, shortfall, and
  EarnShare supply. Treat that event as a critical engine-custody signal: pause new exposure and
  investigate while preserving exits. A falling share price alone does not emit it.

If managed backing is worth zero while EarnShare supply is nonzero, `deposit` and
`depositVenueShares` restart the pool at the empty-pool rate (worthless managed engine shares become
surplus). The engine must value the new entry above zero. The stranded shares must not exceed one basis point of the incoming engine shares, and the entrant may lose at most one basis point to dilution, including rounding. If either check fails, entry reverts with
`ActiveSupplyWithoutBacking` rather than recapitalize existing holders from a new depositor's
principal. Supply no one can exit, such as an EarnShare unit an ownerless router holds, therefore never
blocks deposits for good. `contribute` remains the shareless path for a funder that intentionally
restores backing.

### Reward-admission limit

`normalizedRewardRate()` is managed engine shares per whole EarnShare, rounded up.
`rewardRateBaseline()` records that rate at initialization and at every reset to an empty anchor. A `contribute` or `absorbEngineShareSurplus` call that leaves the rate, after
its fee checkpoint, above `MAX_REWARD_RATE_MULTIPLIER` (100) times the baseline reverts with
`RewardRateLimitExceeded`. The multiplier is a constant with no setter.

This is an admission check, not a global invariant. Principal entry and exits are never checked
against it: exits keep all remaining holder backing managed even if rounding moves the rate above
100×, and later rewards stay blocked until fee dilution or a pool reset restores headroom. Venue
yield does not move the rate, because it raises the value of each engine share rather than their
number. Rewards compounding at 7% a year would take about 68 years to reach 100×.

A holder of the whole active supply can also raise the rate through exit rounding, which can block
rewards and later deposits on that pool. It moves no value from other holders and needs the whole
supply, so it affects only a new or emptied pool before other holders enter.

An async request removes its EarnShare and engine shares from the active pool. A request that
empties the pool resets the baseline like any empty anchor, and a cancellation that reopens the pool
keeps that reset baseline. The reopened rate matches it, so the cycle creates no headroom.

### Managed-assets limit

The operator can cap managed assets after voluntary inflows. The [capacity tests](../../../test/earn/core/EarnVaultCapacity.t.sol) exercise inflows at and above that cap.
It is not a ceiling on the position's future value or a restriction on exits.

## Roles and authority

| Authority                    | Scope                                                                                                                                                                                                  |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| EarnShare issuer             | EarnVault only; membership is frozen once factory creation returns                                                                                                                                     |
| TIP-403 policy administrator | Whitelist membership only; cannot alter EarnShare issuer membership                                                                                                                                    |
| EarnVault operator           | Pause and unpause, managed-assets limit, emergency seats, ordinary fees, global fee disable without a distributor, two-step operator handoff; whole-pool engine migration only under `OperatorEnabled` |
| Fee distributor              | Delayed updates to its protected fixed-fee item, two-step distributor handoff                                                                                                                          |
| Emergency guardian           | Pause deposits, in-kind entry, contributions, and surplus absorption; never unpause                                                                                                                    |
| Async janitor                | Cancel an open request; the result goes only to its stored receiver                                                                                                                                    |
| Engine setup owner           | One-time EarnVault binding, optionally with an atomic transfer to the final owner                                                                                                                      |
| Final engine owner           | Engine-specific operational settings                                                                                                                                                                   |
| Anyone                       | `accrueFees`, `contribute`, `absorbEngineShareSurplus`, and a ready `executeDistributorFeeUpdate`                                                                                                      |

`EarnFees` and `SingleZoneEarnRouter` have no owner. The role-bearing seats need not share one
account; a zero guardian or janitor leaves that seat empty. Engine-specific roles, such as Veda's
BoringVault owner and forwarding-solver owner, are on each [engine's
page](../integrations/engines.md).

## Core invariants

Active supply must remain backed by managed engine shares; queued claims are separate, and fees cannot exceed positive accrual. The tests below exercise these properties over sequences of calls.

### Enforcing tests

[Core accounting](../../../test/earn/core/EarnVaultAccountingInvariant.t.sol) · [Vault state transitions](../../../test/earn/core/EarnVaultInvariant.t.sol) · [Venue composition](../../../test/earn/engines/erc4626/ERC4626CompositionInvariant.t.sol) · [Asynchronous claims](../../../test/earn/core/EarnVaultAsync.t.sol) · [Fee allocation](../../../test/earn/core/EarnFeeMathFuzz.t.sol) · [Factory bindings](../../../test/earn/core/EarnFactory.t.sol) · [Access and pause controls](../../../test/earn/core/EarnVaultControls.t.sol).
