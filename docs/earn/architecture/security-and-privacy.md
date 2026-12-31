# Security and privacy

This page states what each privileged party can and cannot do, which accounting protections the
contracts enforce, which external dependencies remain trusted, and what Zone privacy does and does
not hide. Audit coverage is on the [audits page](../../audits.md).

## Security model at a glance

Tempo Earn limits authority by responsibility ([roles](system.md#roles-and-authority) and
[invariants](system.md#core-invariants)). The ownerless Zone router authenticates one canonical Zone
and moves only the value each callback delivers, converting through at most one immutable par pool;
the EarnVault holds no integrator-specific conversion policy. This separation limits the effect of a
defect in one module but does not make the system trustless. The base asset, yield venue, engine
valuation, EarnVault operator, fee distributor, external TIP-403 policy administrator, Zone protocol,
DirectPropAMM pool operator and oracle, and stablecoins remain explicit trust boundaries.

## Authority boundaries

### EarnShare issuance

Issuer membership and the attached policy ID are immutable after the atomic factory creation
([EarnShare](system.md#earnshare)). Deployment inspection rejects a stack unless the EarnVault holds
issuer membership and the factory, operator, and EarnVault hold no EarnShare administrator role; E2E
validation also fails if any other recorded stack contract holds issuer membership.

### Delegated user calls

Self-recipient overloads of deposits and exits fix the receiver to the caller, allowing a Tempo
access key to be scoped to a selector that cannot redirect the result. Explicit-receiver variants
remain separately callable and must not be included in a self-recipient key's scope. The key still
controls operation timing, amounts, and slippage bounds; this is a recipient guarantee, not a
complete investment policy. See [client permission setup](../integrations/client.md#delegated-self-recipient-calls).

### EarnVault operator

The operator manages the EarnVault, whose engine holds the pool's yield-venue shares. A fixed
deployment mode either permits the operator to replace that engine (`OperatorEnabled`) or forbids
that whole-pool action (`UserOnly`).

The operator's powers are listed in [roles and authority](system.md#roles-and-authority).

It cannot change EarnShare, `EarnFees`, the base asset, the migration mode, or the distributor's item,
delay, or role. Under `UserOnly`, users move their own positions through ordinary exit and entry
paths; the operator cannot migrate the pool.

`OperatorEnabled` is whole-pool custody authority, not just an operational setting: the operator
chooses the replacement venue and the migration's output bounds. Compatibility and measured-balance
checks do not establish the replacement engine's economic safety
([migration mechanics](system.md#whole-pool-engine-migration)). The operator must be a reviewed
timelock or multisig when this mode is enabled. EarnVault itself imposes no migration delay, signer
threshold, or holder approval; the production operator account must enforce its intended approval
and delay policy. The distributor fee-update delay does not protect engine migration.

The handoff is two-step: the operator nominates a nonzero successor, which must accept; until then
the operator may cancel or replace the nomination.

### Emergency guardian and async janitor

Their powers are listed in [roles and authority](system.md#roles-and-authority).

### Stack operator, fee distributor, and EarnFees

The operator's ordinary fee items, the optional `distributor`'s protected, publicly delayed item,
their shared 10,000-bps fixed-fee bound, and global disablement (operator only, and only without a
distributor) are specified in [configuration and authority](fees.md#configuration-and-authority).
Neither authority can call `EarnFees` directly, apply new terms retroactively, or charge deposited
principal; users and integrators must monitor operator configurations, pending distributor updates,
and role transfers.

`EarnFees` has no owner, issuer role, engine authority, route authority, or rescue function. It
transfers only the caller's recorded `claimableEarnShares`, and only the EarnVault mints the
calculated fee EarnShare to it. A fee-module compromise therefore cannot independently create
claims or change policy. A defect in fee calculation could still cause the EarnVault to mint an
incorrect amount, so fee math and engine NAV remain security-critical.

### Engine owners

An engine setup owner binds the EarnVault once and may transfer ownership to the final owner in the
same call. After binding, only the EarnVault can deposit, redeem, withdraw, queue, or cancel against
the engine's venue position. Final-owner powers are engine-specific; Veda's owner, registry, and
forwarding-solver authorities are in [Veda](../modules/veda.md#contracts).

### Earn router

The ownerless `SingleZoneEarnRouter` has no authority over EarnVault, its pool, or EarnShare
issuance and retains no balances after success; its only allowances are standing maximums to its
immutable EarnVault and pool. Its authentication, par-conversion
dependency, and failure behavior are specified in [Tempo Zones](../modules/zone-router.md).

### Reward periphery

`EarnContributionController` and `EarnMerkleRewardDistributor` hold no EarnShare issuer, EarnVault,
EarnFees, engine, router, or policy authority. Their owner powers and the trust placed in the
Merkle root publisher are specified in [rewards](../modules/rewards.md).

### EarnShare access administrator

The external TIP-403 policy administrator controls eligibility, not issuance or backing. Its
authority, the protocol members it must preserve, and the base-asset policy boundary are specified
in [access policy](../../../deployments/modules/earn/access-policy/).

## Accounting protections

### Measured inputs and outputs

[Accounting tests](../../../test/earn/core/EarnVaultAccountingInvariant.t.sol) check measured custody.
Balance deltas cannot prove solvency. For example, an ERC-4626 venue that pulls less than the
requested deposit can strand the remainder in the engine. See [accounting anchors](system.md#accounting-anchors).

### Managed-assets capacity

The optional `maxManagedAssets` limit ([accounting anchors](system.md#accounting-anchors)) blocks only
voluntary inflows; exits and cancellation remain available. It is only as sound as the
engine's valuation: it is a vault exposure control, not a per-user allocation, reward budget, or
protection against a dishonest venue or oracle. Integrators must treat the operator as the
capacity-policy trust boundary and monitor `MaxManagedAssetsChanged`.

### Slippage and exactness

[Client output bounds](../integrations/client.md#output-bounds) · [Rounding and guard tests](../../../test/earn/core/EarnRoundingAndGuards.t.sol) · [Queued claims](../../../test/earn/core/EarnVaultAsync.t.sol).

### Reentrancy and standing approvals

EarnVault economic calls, `EarnFees.claim`, engine asset paths, and the router callback use local
reentrancy locks. The EarnVault, EarnFees, engine, and router locks are transient flags, so they occupy no
storage slot (Tempo charges 250,000 gas for each slot first written nonzero), and an EarnVault refuses
locked calls until it is initialized. Deposits and contributions to an engine with
`IEarnEngineHeldDeposit` (every engine in this repository) go from the caller straight to the engine,
with no allowance. For an engine without it, and when `migrateEngine` moves backing into a new engine,
the EarnVault keeps a standing maximum base-asset approval to its installed engine, topped up only
when it is below the amount moved; it holds base assets only within a call, and `migrateEngine`
revokes the retired engine's approval. The router
keeps standing maximum approvals only to its immutable EarnVault and pool and its source Zone's
Portal (Tempo charges every zero-to-nonzero allowance as a new storage slot; the Portal moves the
router's tokens only inside a `depositEncrypted` call the router makes), performs one downstream call, and verifies touched
token balances against the operation baseline, so no token balance an allowance could reach survives
a successful call. The Veda, PropAMM and Upshift engines keep a one-unit standing allowance to each
immutable venue spender (Veda's BoringVault and active Queue, PropAMM's pool, Upshift's vault for both
the base asset and its receipt token) and approve one unit above each
pull, then confirm by measured balance or remaining allowance that the spender took exactly the amount
moved. External token callbacks remain a trust boundary; a revert rolls back approval and
balance changes atomically.

### Async claim isolation

EarnShare burns when a request is created; the pending entitlement is not active supply or NAV.
Finalization and cancellation use one stored receiver. The request's fee snapshot pins its
configuration ID, so active fee changes cannot rewrite prior cancellation terms. Disabling fees
at or after the request's recorded time permanently waives that request's cancellation fees
([queued withdrawals](fees.md#queued-withdrawals)).
Cancellation cannot expand the contribution limit
([reward-admission limit](system.md#reward-admission-limit)).

Engine-specific claim protections, such as Veda's Queue pinning, earmarks, and external-solver
recovery, are in [Veda queued exits](../modules/veda.md#queued-exits).

## External dependency risk

### Yield venues and valuation

An engine is only as safe as its venue ([yield engines](../integrations/engines.md#engine-contract)).
Fee EarnShare is an irreversible claim on backing, so an inflated valuation can over-mint fees; the
requirements before enabling fees are in [Earn fees](fees.md#security-and-deployment-requirements).
A stale expiring valuation suppresses fee crystallization without blocking exits.

### Source ERC-4626 vaults

Earn has no source-vault entrypoint; holders compose their own exit, and each supported source
requires integration-specific review.

### Permissionless contributions

Anyone can increase active backing with `contribute`. This can change quotes and accrue configured
fees, so clients must bind user actions to current `minEarnShares`, `minAssets`, or `maxEarnShares`
rather than assume a stable exchange rate between quote and execution. Direct engine-share transfers
cannot bypass the 100× admission limit ([rewards](../modules/rewards.md#exchange-rate-contributions)).

## Privacy model

Zones hide balances and history from outside observers, not from the Zone sequencer. The sequencer
sees and orders Zone activity.

Public observers can see:

- public input token, amount, sender, and timing;
- target EarnVault and router;
- source or target Portal;
- swap and EarnVault calls;
- aggregate engine, supply, fee, and claim state;
- callback flow, bounds, action ID, and public refund recipient; and
- router, EarnVault, fee, and engine events.

Encrypted recipient and memo data are not public. The callback's `senderTag` is deliberately ignored
and never emitted or persisted by Earn.

This does not make amount- and timing-correlated actions unlinkable. A unique private withdrawal
followed by an immediate public action or encrypted return can be correlated. The protocol does not
reveal the private recipient from that correlation alone, but it does not hide the public legs.

## Operational failure modes

| Failure                                      | Onchain result                                                                                                                                                                                                           | Recovery                                                                                                                                                                                                                                     |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Deposit pause                                | New exposure reverts; exits stay open                                                                                                                                                                                    | Operator reviews and unpauses                                                                                                                                                                                                                |
| Broken valuation with fees active            | Fee-checkpointed action may revert                                                                                                                                                                                       | Operator disables fees on a stack without a distributor; otherwise restore the valuation                                                                                                                                                     |
| Immediate venue liquidity exhausted          | Immediate exit reverts                                                                                                                                                                                                   | Use public async request where supported                                                                                                                                                                                                     |
| Async request stalls                         | Entitlement stays open                                                                                                                                                                                                   | Veda: solve through the forwarding solver; or requester/janitor cancels                                                                                                                                                                      |
| Swap misses bound                            | Complete route reverts                                                                                                                                                                                                   | Refresh quote or deploy/select a compatible router                                                                                                                                                                                           |
| Zone callback fails                          | Original private withdrawal bounces under protocol rules                                                                                                                                                                 | Fix cause and submit a new withdrawal                                                                                                                                                                                                        |
| Engine valuation becomes stale               | Veda and PropAMM deposits revert, as does absorbing surplus with fees on; fee crystallization is deferred                                                                                                                | Publish a fresh report; exits remain available                                                                                                                                                                                               |
| Veda receiver hook spends a batch's gas      | Later claims in a solve stay claimable, or the solve reverts                                                                                                                                                             | Omit that request from the batch; anyone pays out with `claimRedeem`                                                                                                                                                                         |
| Receiver's TIP-1028 policy blocks a payout   | A deposit or cancellation mint, an `EarnFees` claim, a Merkle reward payout or a finalized async redemption goes to the receive-policy guard, and the entitlement is closed                                              | Name only receivers that accept EarnShare from the vault, `EarnFees` and each Merkle distributor, and the base asset from the vault; a receiver that is its own recovery authority can claim the receipt                                     |
| Base asset starts refusing a queued receiver | The request cannot close: `migrateEngine`, and on Veda base-asset sweeps, stay blocked. A Veda solve leaves it `Claimable` with its payout earmarked for that receiver; unsolved, it stays `Open` with nothing earmarked | Veda: while `Open`, solve it or have the requester or janitor cancel; once `Claimable` and the token accepts the receiver again, anyone calls `claimRedeem`. Upshift: once the token accepts the receiver again, anyone calls `settleRedeem` |
| Cancellation after active backing is lost    | `cancelRedeem` re-anchors all supply over only the returned engine shares, moving part of the claimant's backing to other holders                                                                                        | Finalize the queued claim instead of cancelling                                                                                                                                                                                              |

## Production readiness checklist

- Release covered by the completed [Solidity audits](../../audits.md), with any
  post-audit change separately reviewed, plus an independent economic review.
- Sole-issuer verification and issuer-role monitoring.
- Reviewed base asset, venue, engine, and valuation behavior against the real venue:
  - a dedicated or gated venue, so unrelated shareholders do not receive Earn contributions;
  - share and asset decimals, including first-deposit rounding;
  - deposit, redeem, exact withdrawal, and illiquidity;
  - contributions under the venue's fees, rate caps, and accounting rules;
  - `totalAssets` and `previewRedeem` under stale, inflated, illiquid, and fee-bearing states; and
  - venue pause, loss, and insolvency as explicit runbook cases.
- Engine owner and EarnVault operator assigned to the intended production accounts. Verify the
  deployment-fixed migration mode; for `OperatorEnabled`, verify the operator timelock or multisig
  configuration, approval threshold or delay, and role-handoff procedure. Monitor `EngineMigrated`
  and operator transfers; review each replacement engine and its bounds before authorizing migration.
- Verified immutable EarnVault–EarnFees and EarnVault–engine bindings.
- Verified that the installed engine advertises at least one redeem, exact-withdraw, or async-redeem
  capability.
- Tested async cancellation, loss recovery, and fee disablement.
- For a Zone-connected stack, the [Zone go-live checklist](../modules/zone-router.md#go-live-checklist).
- Verified EarnShare directly uses the intended simple TIP-403 whitelist and every required
  protocol member remains authorized.
- For reward periphery, the [rewards validation](../modules/rewards.md#validation) checks.
- Tested the exact production scripts, manifests, consuming application, local E2E, and hosted flows.
- Published v1 addresses and ABIs; deployments are replaced rather than upgraded in place.

Passing repository tests reduces implementation risk but does not replace the audits or a venue review.
