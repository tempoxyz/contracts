# Earn fees

Fees apply to growth per share above the pool's high-water mark, not principal. Shareless
contributions count like yield. Venue fees are already reflected in engine value; disclose both layers.
New entrants share the existing mark, even during a drawdown.

[Contract](../../../src/interfaces/earn/IEarnFees.sol) · [Claims](../../../test/earn/core/EarnVaultFees.t.sol) · [Trust model](security-and-privacy.md).

## Fee policies

[Configuration types](../../../src/interfaces/earn/EarnFeeTypes.sol) · [Distributor’s reserved slot](#configuration-and-authority).

### Waterfall

1. Measure gross growth over the mark.
2. Calculate fixed entitlements including carry.
3. [Cap fixed charges and carry unpaid units](../../../test/earn/core/EarnFeeMathFuzz.t.sol).
4. Apply the optional excess fee to remaining gains above target.

## High-water mark and target

The [target](../../../src/earn/core/EarnFeeMath.sol) is a pool benchmark, not a promised return per wallet.
Each checkpoint charges the excess fee against the target grown to that moment and never refunds it. Anyone can
checkpoint, so growth that runs ahead of the target and later falls behind it can pay an excess fee that one later
checkpoint would not have charged.

## Fee-share accounting

Fees dilute holders through new shares, not a withdrawal. Sending shares directly to EarnFees
does not create a claim.

## Accrual checkpoints

The vault checkpoints before principal enters or exits. With fresh valuation, it charges accrual that has reached the fee threshold; growth below that threshold can carry across the action. A stale fee valuation mints nothing and does not by itself block entry or exit; absorbing surplus engine shares with fees on does need a fresh one.
[Vault tests](../../../test/earn/core/EarnVaultFees.t.sol) exercise checkpoint timing, dilution, configuration changes and exits;
[the E2E case](../../../e2e/modules/fees/pending.ts) compares pending previews with what the checkpoint actually mints.

## Configuration and authority

Monitor both authorities, their handoffs and pending changes. A distributor reserves a fixed slot,
not rate headroom. If the operator uses the full allowance, an inactive distributor cannot start
charging until the operator lowers its rates. A pending update constrains operator changes too.

[Configuration changes](../../../test/earn/core/EarnVaultFees.t.sol) settle old terms first.
Removing recipients does not erase earned claims. Even an inactive distributor prevents unilateral
global disablement. Without a distributor, disabling fees can preserve exits during a valuation outage
but permanently waives unsettled fees, including snapshots from the same second as disablement.

## Queued withdrawals

A redemption request burns the shares and reserves the claim outside the active pool. Finalization pays the stored receiver without calculating another fee. Cancellation returns the position to the pool and can charge queued growth under the request’s snapshotted terms, not the current fee configuration. A stale cancellation waives that fee; it is not collected when the valuation becomes fresh. A request filed while the pool has no value to start fee baselines from takes no snapshot, so its cancellation charges nothing, as the pool's own recovery from zero is not charged either. Compare the [request and settlement tests](../../../test/earn/core/EarnVaultAsync.t.sol)
and [fee tests](../../../test/earn/core/EarnVaultFees.t.sol) with the [receiver flow](flows.md#async-redemption).

The queued fee uses the request’s asset totals rounded up to whole asset units. When a chargeable
cancellation reopens an empty pool, the pool keeps the higher of its current value per share and
the request’s original per-share mark. An enabled target uses the same comparison after growing
the request’s per-share target at its original rate.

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
