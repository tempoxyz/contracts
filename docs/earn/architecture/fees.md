# Earn fees

Earn charges fees on growth, not principal. At a checkpoint the vault measures growth since the last settled value (its high-water mark) and mints any fee shares to EarnFees. An asynchronous redemption can outlive the current fee configuration, so a request made with active fees and a fresh valuation records the terms for later settlement.
Function signatures are in the [contract reference](../../../src/interfaces/earn/IEarnFees.sol), transaction
order in [fee accrual and claim](flows.md#fee-accrual-and-claim), and trust assumptions in
[security and privacy](security-and-privacy.md).

## Fee base

Earn-level fees apply only to **positive value accrual**: an increase in aggregate asset value per
EarnShare above a post-fee high-water mark. The source of the increase does not matter: venue yield
and permissionless contributions are charged alike once they reach the active pool. Deposited
principal is never a fee base, and if no positive value accrues, no fee is charged. A commercially
described management or infrastructure fee is therefore configured as a percentage of positive
accrual, not of assets under management.

Deposits increase backing and EarnShare supply proportionally, so they create no feeable growth.
Contributions increase backing without minting EarnShare, so they raise existing holders' redemption
value and are feeable like yield.

Fees charged inside a venue are outside this model: the adapter holding the yield position reports its value after venue fees, and Earn
applies only its own configured fees. Integrators must disclose the complete fee stack.

## Contract boundary

```mermaid
flowchart TB
    Users["Public users or Tempo Zone"] -->|"principal deposit"| EarnVault["EarnVault<br/>verified context and sole issuer"]
    Rewards["Reward providers"] -->|"shareless backing contribution"| EarnVault
    EarnVault <--> Token["EarnShare"]
    EarnVault -->|"checkpoint context"| Fees["EarnFees<br/>fee state and claim custody"]
    EarnVault -->|"mint calculated fee EarnShare"| Fees
    Fees -->|"recipient claim"| Recipients["Fee recipients"]
    EarnVault --> Engine["Current yield engine"]
    Engine --> Venue["Underlying yield venue<br/>venue fees already reflected"]
```

`EarnFees` is an ownerless clone initialized once with one EarnVault, one EarnShare, and an initial
configuration:

- only its EarnVault can checkpoint, configure, disable, raise the stored mark and target or set new starting values, or record and
  settle async-request snapshots;
- it takes active EarnShare supply, active assets and valuation freshness from its EarnVault, as
  arguments to `accrueFees`, `initializeBaselines` and `reopenBaselines` and by reading the
  EarnVault elsewhere, and
  never chooses an engine or moves backing;
- it has no issuer role: the EarnVault calls `EarnFees.accrueFees`, then mints the returned
  `totalFeeEarnShares` to `EarnFees`;
- it credits recipient ledgers and holds the fee EarnShare backing them; recipients claim directly;
- the EarnVault enforces operator and distributor authorization, so `EarnFees` offers no way around
  either; and
- replacing it requires a new Earn stack.

Neither contract identifies users, inspects Zone activity, or distinguishes the source of growth.

## Fee policies

A configuration has:

- up to four **fixed fees**, each a percentage of gross positive accrual paid to one recipient; and
- one optional **excess-return fee**, a percentage of value above an aggregate holder-return target
  paid to one recipient.

Rates are `uint16` basis points (`10_000` is 100%). A valid configuration has unique fixed
recipients, each with a nonzero rate; fixed rates summing to at most 10,000; when the excess fee is
enabled, a nonzero excess rate and an annual target rate each at most 10,000; and no recipient equal
to zero, `EarnFees`, or the EarnVault. Unused slots must be empty. The same address may receive a
fixed fee and the excess fee. These are structural bounds of the mechanism, not commercial caps.

A deployment may configure a `distributor` with a protected fixed-fee item. When the initial
configuration has fixed fees, the first is the distributor's item; otherwise the item starts at zero
and the distributor may activate it later. The item's slot stays reserved, leaving at most three
operator fixed fees. Without a distributor, the operator controls all four.

The holder target is an aggregate EarnShare exchange-rate benchmark, not a guaranteed or per-wallet
return. Entry and exit timing determine whether a holder takes part in later growth.

### Waterfall

Each fixed fee uses the same gross accrual and includes that recipient's carried remainder. If the
fixed fees exceed accrual, apportion the accrual by largest remainder and carry unpaid units forward.
After fixed fees, apply the excess rate to the smaller of remaining accrual and assets above the
holder target (target value per share times supply, in asset units). The excess fee uses its own
carried remainder. Total fees cannot exceed gross accrual.
[Fee calculation](../../../src/earn/core/EarnFeeMath.sol) · [Rounding, allocation and cap tests](../../../test/earn/core/EarnFeeMathFuzz.t.sol).

## High-water mark and target

The mark belongs to the pool, not the depositor. A drawdown must recover before growth becomes chargeable.
The optional target grows by simple annual interest; it is a benchmark, not a guaranteed return.
Use [targetAt and preview](../../../src/earn/core/EarnFeeMath.sol) for the integer arithmetic, including where each division rounds.
[EarnFees](../../../src/earn/core/EarnFees.sol) owns the baselines; the [checkpoint tests](../../../test/earn/core/EarnVaultFees.t.sol)
cover loss, pool restart, stale valuation and fee configuration changes.

## Fee-share accounting

The vault pays fees by minting EarnShare to EarnFees, without withdrawing from the venue.
[Allocation and rounding tests](../../../test/earn/core/EarnFeeMathFuzz.t.sol) cover the conversion from fee assets and the division among recipients.
EarnShare sent directly to EarnFees credits no claim.

## Accrual checkpoints

The vault checkpoints before principal enters or exits. With fresh valuation, it charges accrual that has reached the fee threshold; growth below that threshold can carry across the action. A stale fee valuation mints nothing and does not by itself block entry or exit.
[Vault tests](../../../test/earn/core/EarnVaultFees.t.sol) exercise checkpoint timing, dilution, configuration changes and exits;
[the E2E case](../../../e2e/modules/fees/pending.ts) compares pending previews with what the checkpoint actually mints.

## Claims

A checkpoint increases `claimableEarnShares(recipient)`; the recipient then calls
`EarnFees.claim(to, earnShares)`. Removing a recipient affects only future accrual; earned
EarnShare stays claimable.

Recipients are never called during accrual, so a blocked or reverting recipient cannot stop
deposits, exits, contributions, or other recipients; only its own claim fails. Claimed and unclaimed
fee EarnShare takes part in later yield, losses, contributions, and fees like any EarnShare.

## Configuration and authority

The operator sets ordinary fixed fees and the excess-return fee with `EarnVault.setFeeConfig`. On a
distributor-enabled stack, every operator configuration must keep the current distributor item
exactly. Without a distributor, the operator can allocate up to all future positive accrual,
including contribution value. With one, both authorities share the 10,000-bps fixed-fee bound: an
update from either side reverts if the combined configuration would exceed it. The excess fee is a
later waterfall step and does not count against that bound.

The bound reserves no headroom for an inactive distributor item. Operator fixed fees may use the
full bound, and a nonzero distributor schedule then reverts until the operator lowers them. While a
distributor update is pending, an operator configuration must stay valid with both the active and
the pending distributor item, so the operator cannot invalidate the pending update.

The distributor calls `scheduleDistributorFeeUpdate(recipient, rateBps)`. A nonzero rate needs a
valid nonzero recipient; `(address(0), 0)` disables only the distributor item. There is no rate cap
beyond the shared bound. Scheduling restarts the deployment-fixed delay. The distributor may cancel
while the update is pending; after the delay anyone may call `executeDistributorFeeUpdate`, which
revalidates the combined configuration, checkpoints the old terms, installs a new configuration
version, and clears the update.

The distributor hands off its role by nominating a nonzero successor other than itself, which must
accept; it may cancel before acceptance, and the operator can neither start nor cancel the handoff.
Acceptance cancels any update the previous distributor scheduled but keeps the active item.

Every installed configuration receives the next ID and stays readable through `feeConfig(configId)`.
Each change settles the old terms first and applies only prospectively, so new rates never reach
earlier uncheckpointed growth or deposited principal. The checkpoint before a change settles the old
terms in full: accrual still waiting below one step (one asset unit per whole EarnShare) is charged under them too, in whole asset units. Integrators must disclose and monitor both
authorities, their handoffs, and every pending update.

`disableFees` is the operator's emergency stop for stacks without a distributor. It does not read
valuation and waives fees not yet minted for the active pool or for a cancelled redemption, so exits continue if NAV
becomes unavailable. `EarnFees` records when fees were last disabled, and a disable at or after a
request's recorded time permanently waives its snapshot, even if fees are re-enabled. A disable and
re-enable within the same second therefore also waives requests recorded after the re-enable in that
second, in their favour. On a stack with a distributor,
including one whose item is zero, `disableFees` reverts with `GlobalFeeDisableUnavailable`, because
it would let one authority erase the other's items; each removes only its own items through its
prospective update path. A configuration installed after disablement needs a fresh valuation,
starts from fresh baselines, and charges nothing for the disabled period. A fee-free stack can enable
fees later under the same rules.

## Queued withdrawals

A redemption request burns the shares and reserves the claim outside the active pool. Finalization pays the stored receiver without calculating another fee. Cancellation returns the position to the pool and can charge queued growth under the request’s snapshotted terms, not the current fee configuration. A stale cancellation waives that fee; it is not collected when the valuation becomes fresh. Compare the [request and settlement tests](../../../test/earn/core/EarnVaultAsync.t.sol)
and [fee tests](../../../test/earn/core/EarnVaultFees.t.sol) with the [receiver flow](flows.md#async-redemption).

## Privacy

Fee calculation uses only aggregate public state: engine NAV, EarnShare supply, checkpoint state, and
the public configuration. Observers see recipients, rates, accrual timing, allocations, and claims,
but the fee mechanism alone does not reveal which private Zone holder bore any part of a fee. The
wider model is in [privacy](security-and-privacy.md#privacy-model).

## Security and deployment requirements

Fee EarnShare is an irreversible claim on backing, so engine valuation is security-critical: a stale
or inflated NAV can over-mint fees even if the venue later returns to realizable value. Before
enabling fees against a production engine:

- verify `totalAssets()` and `previewRedeem()` include relevant venue and exit fees;
- define freshness and manipulation-resistance guarantees;
- verify any expiring-NAV engine advertises `IEarnEngineFeeValuation` and reports stale when its
  report timestamp is zero, in the future, or older than its policy;
- test realizable value under rate limits, illiquidity, and queued exits;
- assign the operator, and any distributor, to their intended durable accounts;
- verify the EarnVault–`EarnFees` binding, initial configuration, and claim recipients;
- verify that only the EarnVault holds EarnShare issuer authority; and
- complete independent security and economic review.

Contract tests and the `fees-waterfall` E2E case exercise the mechanism; they do not establish that a
specific venue's NAV is safe for irreversible fee crystallization.

## Worked examples

[Vault fee tests](../../../test/earn/core/EarnVaultFees.t.sol) run these scenarios against the contracts.

### Fixed fee, checkpoint, and claim

A claim transfers EarnShare, not base assets. In the [vault fee tests](../../../test/earn/core/EarnVaultFees.t.sol),
`testFixedFeeUsesCombinedYieldAndContributionsAndCanBeClaimed` checks the fee shares, claim,
unchanged supply and high-water mark; `testPreviewRedeemIncludesPendingFeeDilutionAndMatchesRedeem`
checks what a holder actually receives after fees.

### Excess-return fee only

`testExcessOnlyChargesHalfTheGrowthAboveTarget` in the same suite checks the fee on a year of growth
beyond the target, the integer share payout, and the new target and high-water mark.

### Fixed and excess fees together

`testFixedAndExcessReturnFeesFollowWaterfall` checks each recipient's allocation when both fees
apply. Fixed fees come out before the excess-return fee.

### Depositing during a drawdown

A new depositor shares the pool's existing high-water mark, not a personal entry price. Recovery
below that mark remains fee-free even if the target is lower. The
[fee math test](../../../test/earn/core/EarnFeeMathFuzz.t.sol)
`testExcessFeeRateAppliesOnlyAboveTheUnrecoveredHighWaterMark` checks that the cap applies to
the fee base **before** the rate.
