# Rewards

Use contributions for every active holder and Merkle settlement for recipient-specific amounts.
Tempo API, not the contracts, controls campaign selection, calculation, proof distribution and signing.
A valid [profile](../../../deployments/modules/earn/rewards/schema.ts) does not mean settlements have started.

## Exchange-rate contributions

A [contribution](../architecture/flows.md#contribution) raises the value of active shares without
per-holder records or a separate Zone claim. Queued claims no longer participate.
Budget for [fees](../architecture/fees.md) and [reward headroom](../architecture/system.md#reward-admission-limit).

**Eligibility.** Reward eligibility is the live EarnShare supply. On a protected deployment the
[access policy](../../../deployments/modules/earn/access-policy/) keeps ineligible accounts from acquiring EarnShare; TIP-403 membership is
not Merkle reward registration.

### Optional controller

The funder approves the [controller](../../../src/earn/rewards/EarnContributionController.sol) without
escrowing funds. Size the supply bound for fee crystallization as well as deposits. Check the mined
`Funded` amount and set a reviewed gas limit: estimation can select the cheaper caught-failure path.
Use [exact batches](../../../test/earn/rewards/EarnContributionController.t.sol) when several providers must settle together.

## Merkle distributor

[`EarnMerkleRewardDistributor`](../../../src/earn/rewards/EarnMerkleRewardDistributor.sol) is immutable to
one EarnVault, its base asset and EarnShare, a treasury, a nonzero campaign ID, and a future claim
deadline. It pays only EarnShare. Leaves are cumulative and domain-separated by chain, distributor,
campaign, leaf index, recipient, and cumulative amount (leaf version 2, reported by `leafVersion()`; the leaf is `leaf()` in the contract).

Payouts are recorded per leaf index, not per recipient: `cumulativePaid(index)` holds what the index
has received, and two indexes share one storage slot (index `2k` in the low 128 bits, `2k + 1` in the
high 128 bits), so the second recipient of a pair writes no new slot. The root binds each index to
one recipient for the campaign's whole life, so the statement builder assigns indexes insert-only: an
index never moves to another recipient and a recipient never changes index. A root that aliased one
recipient under two indexes could pay it twice, but only within the root total, like any other amount
the trusted publisher commits. Root totals and `totalPaid` fit `uint88`, sharing one slot with the
pause flag a claim checks and the root version a publication raises, and every cumulative amount,
bounded by the root total, fits its 128-bit lane; a total above `uint88` reverts `EntitlementTooLarge`.

Distributors deployed before leaf version 2 (those from the first rewards factory release) keep the
earlier leaf without an index, `abi.encode(chainId, distributor, campaignId, recipient,
cumulativeEarnShares)`, record payouts per recipient, and have no `leafVersion()`, which lets
offchain code tell the two apart.

Each interval starts from a cumulative statement computed by Tempo API. When the distributor's
unreserved EarnShare covers the new liability, the owner calls `publishRoot`; otherwise
`fundAndPublishRoot` deposits the shortfall through the EarnVault (a measured mint of at least
`minEarnShares`) and publishes in the same call. Payouts follow as `pushBatch` calls.

Root totals cannot decrease, and each root must be covered by the distributor's EarnShare balance for
its total less everything already paid. The check is aggregate, so a corrective root that lowers an
already-paid recipient's cumulative amount can leave other recipients' unpaid entitlement uncovered;
the trusted publisher keeps corrections cumulative. Funding and publication succeed or revert
together, and two checks run before any asset moves. The expected root version rises on every
publication, so a call carrying a stale version reverts `StaleRootVersion`. The settlement ID
(content-addressed by Tempo API) must be nonzero, and the distributor keeps the previous one in
`lastSettlementId`, so resubmitting the settlement that just landed reverts `SettlementAlreadyConsumed`
at any version, even after the caller re-reads `rootVersion`. Only that one ID is kept: once another
settlement or a `publishRoot` has intervened, callers dedupe older IDs against the
`SettlementPublished(settlementId, version)` events, which record every settlement ID beside the root
version it published.

Funding pulls from an explicit funder within its balance and allowance, keeps a standing maximum
approval to its immutable EarnVault, set at construction (Tempo charges every zero-to-nonzero allowance
as a new storage slot), deposits (the EarnVault's `DepositsPaused` reverts the whole call), checks that the distributor's base-asset balance did not grow, and measures the EarnShare minted. Beyond the one-unit
[gas residue](../../deployment/deployment.md#gas-residue-after-deployment), do not send base assets
directly to the distributor: it has no base-asset rescue, and `returnUnspent` moves only EarnShare.

`pushBatch` verifies the complete multiproof before any transfer and pays only each index's
cumulative delta. Its `BatchPushed` batch hash is `keccak256(abi.encode(version, indexes, recipients,
amounts))`. A failed transfer is skipped (`PayoutSkipped`) without consuming the entitlement
or blocking others; `claim` always pays the committed recipient. `PausedSet` is emitted only on an
actual state change. Disabled renunciation keeps a live campaign from abandoning its funding and
corrective-root authority.

The deadline is terminal: root publication and every payout path stop, unpaid entitlements become
permanently unpayable, and remaining EarnShare can go only to the treasury. Resolve deferred
recipients before it passes.

The root publisher is trusted for allocation correctness within the funded budget. That includes leaf
indexes: the contract records payouts per index and does not check which recipient an index belongs
to, so if a root moved an index to another recipient, or gave a recipient a second index, the new
holder would be paid from that index's or a fresh record, within the root total. Indexes are bound to
the distributor address for its whole life: the statement builder assigns them insert-only, and a
campaign recreated at the same distributor address must keep its indexes. The statement
hash and public events support independent reconstruction but do not make attribution trustless;
Tempo API's registration, eligibility, attribution, data sources, transaction recovery, and incident
handling are trusted inputs outside this repository. Public logs cannot attribute encrypted Zone
users.

When target-yield and boost rewards settle together, the onchain shape is one `fundBatchExact`
transaction, one Merkle root transaction, and the payout batches. They stay separate because the
target-yield contribution changes the exchange rate that denominates the boost statement.

## Invariants

[Controller bounds](../../../test/earn/rewards/EarnContributionController.t.sol) · [Cumulative claims, funding and payouts](../../../test/earn/rewards/EarnMerkleRewardDistributorInvariant.t.sol).

## Installation

For a [new profile](../../../profiles/README.md#rewards), verify the distributor’s deadline and
[policy membership](../../../deployments/modules/earn/access-policy/membership.ts) for both distributor and treasury.
[Deployment checks](../../../deployments/modules/earn/rewards/steps.test.ts) cover the onchain steps, not API configuration.

For an [existing vault](../../../test/earn/rewards/EarnRewardsFactory.t.sol), use the verified API configuration:
several distributors can exist for one vault. Factory enumeration cannot establish which one to use.
Leaves remain bound to the distributor address.

### Rewards factory releases

Tempo API installs reward periphery through the rewards factory; profiles never use it.
[`pnpm release`](../../deployment/deployment.md#releases) deploys it at its release address through
the `earnRewardsFactory(uint256)` entry point of `script/earn/deploy/DeployFactoryRelease.s.sol`,
source-verifies it, and records it under `rewards` in the release registry. Tempo API pins each hosted
network's factory itself: require its onchain runtime-code hash to match the local
`deployedBytecode` hash with the verifier reporting `exact_match`, then configure its address and
onchain runtime-code hash in Tempo API; compiler metadata differs between source revisions, so chains
need not share one hash.

## Failure modes and limitations

- Controller `fund` reverts `Inactive` while paused, and otherwise records zero for a failed leg,
  including `EarnShareSupplyOutOfBounds`; `fundBatchExact` reverts on any failure.
- Contributions benefit whoever holds active EarnShare when they are recognized; there is no
  time-weighted or per-user attribution, and direct permissionless contributions have no supply
  bound.
- Contributions are feeable positive accrual and do not insure losses unless policy funds them.
- Venue fees, caps, liquidity, rounding, or accounting delays can change the resulting backing.

## Validation

Before production, verify each component's owner and immutable vault and asset bindings, and every
distributor's EarnShare, treasury, campaign ID, deadline, and funder allowance. Test Merkle solvency,
root-version replay protection, recipient deferral and recovery, pause behavior, and post-deadline
treasury return.

See [`test/earn/rewards/`](../../../test/earn/rewards/), including the invariant suite, and
[`e2e/modules/rewards`](../../../e2e/modules/rewards/module.ts) (group `rewards`).
