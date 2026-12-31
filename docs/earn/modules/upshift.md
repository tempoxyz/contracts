# Upshift engine

[Deployment definition](../../../deployments/modules/earn/engines/upshift.ts) · [Review coverage](../../audits.md#coverage).

`UpshiftEngine` ([source](../../../src/earn/engines/upshift/UpshiftEngine.sol)) holds the receipt
tokens of one Upshift (August) tokenized vault for one EarnVault. The vault is not ERC-4626: it
issues a separate receipt token, prices it from a NAV its operator reports, pays an instant
redemption from idle cash, and queues a lagged redemption by claim date and receiver. The vault's
source is externally owned and is not vendored here; the engine calls it through
[`IUpshiftVault`](../../../src/interfaces/external/upshift/IUpshiftVault.sol).

Each queued request gets a dedicated [receiver](../../../src/earn/engines/upshift/UpshiftRedeemReceiver.sol).
[Binding, capabilities and settlement tests](../../../test/earn/engines/upshift/).

## Valuation and freshness

Active NAV is the lagged redemption value, and an immediate redemption pays less than
`valueOf` whenever the instant fee is above the withdrawal fee.

`deposit` and `depositHeld` require a NAV report that is set, not in the future
(`InvalidNavTimestamp`), and no older than `maxNavAge` (`StaleNav`). `isFeeValuationFresh` returns
false under the same conditions. Exits have no age check, so a late report cannot freeze them.

The engine keeps a one-unit standing allowance to the vault for both the base asset and the receipt
token, set in its constructor, so neither allowance slot returns to zero between calls. A deposit
approves the vault for `assets` plus that unit, credits the measured increase in the engine's
receipt tokens, and reverts unless that increase is nonzero (`NoVenueSharesReceived`) and the vault
used the whole amount, leaving exactly the standing unit (`UnexpectedAllowance`).

## Immediate exits

[Measured instant redemption](../../../src/earn/engines/upshift/UpshiftEngine.sol) · [Bounds and insufficient liquidity](../../../test/earn/engines/upshift/UpshiftEngine.t.sol).

## Queued exits

The vault adds a queued redemption to a total for its claim date and receiver. It returns no request
ID and has no way to return queued shares. The engine therefore gives every request its own
receiver:

1. `requestRedeem(engineShares, requestData)` requires empty `requestData`
   (`UnexpectedRequestData`) and nonzero shares that fit 128 bits (`InvalidEngineShares`).
2. It deploys a new `UpshiftRedeemReceiver` proxy. The request ID is that address, left-padded to 32
   bytes.
3. It approves the vault for the shares plus the standing unit and calls the vault's
   `requestRedeem` with the new receiver. The engine's receipt tokens must fall by exactly the
   shares, the allowance must return to exactly the standing unit, and the vault's queued total for that date and receiver must be at least the shares
   (`UnexpectedQueuedShares`). It can be more: a receiver's address is predictable, so a third party
   can queue shares for it before the request.
4. It stores the claim as `Open` with the vault's claim date and emits
   `RedeemRequested(requestId, engineShares, claimableEpoch)`.

`getClaim(requestId)` returns the status, receiver, queued shares, and claim date.

### Settlement

The vault prices a queued redemption when it is claimed, not when it is requested, so the holder
carries the vault's gains, losses, and withdrawal fee until the claim.

`settleRedeem(requestId)` is permissionless, because the payout can only reach the receiver the
EarnVault stored at request time. For an `Open` claim (`ClaimNotOpen` otherwise) it:

1. calls the vault's `claim` for the stored date and receiver when the vault still shows queued
   shares for them, and requires none to remain; when the vault's operator has already paid the
   receiver, this step is skipped;
2. marks the claim `Settled`;
3. sweeps the receiver's whole base-asset balance to the EarnVault and measures the EarnVault's
   increase; and
4. calls `EarnVault.finalizeRedeem` with that measured amount, which may be zero.

If any step reverts, the call reverts and the claim stays `Open`. The vault refuses a claim before
its claim date and while its withdrawals are paused. Nothing settles a request by itself: an
offchain caller must call `settleRedeem` once the claim date passes.

### No cancellation

`cancelRedeem` always reverts with `CancelUnsupported`. On an EarnVault using this engine:

- `EarnVault.cancelRedeem` reverts for the requester and for the async janitor;
- a request closes only through `settleRedeem`; and
- `migrateEngine` is unavailable while any request is open, so a migration waits for every open
  request's claim date and settlement.

## Authorities

The engine is only as safe as its vault. The vault's owner and operator report its NAV, set its
fees and redemption lag, pause deposits and withdrawals, deploy its capital, and maintain its
sender whitelist; none of these are bounded by the engine. Engine ownership carries only
`setMaxNavAge`.

When the vault enforces a sender whitelist, the engine must be on it: the vault's deposit, instant
redemption, redemption request, and claim all check their caller. Receivers are not callers and
need no entry.

## Venue assumptions

The vault's source is private and unconfirmed by its team, so the engine and its fixtures rest on
the assumptions below, taken from the vault's public interface and #133's description. The engine is
built so that none of them failing can move a holder's backing to anyone else; the column on the
right says what happens instead.

| Assumption                                                                                                                  | If it is wrong                                                                                                                                                                                                                                       |
| --------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The vault's operator may pay a queued claim by pushing the base asset to its receiver, as well as letting anyone `claim` it | Neither path is required: `settleRedeem` claims when the vault still shows the shares queued and only forwards when it does not ([settlement](#settlement)).                                                                                         |
| Any contract can be a queued receiver                                                                                       | The vault refuses the request, `requestRedeem` reverts, and the EarnVault's request rolls back with no EarnShare burned; immediate redemption is unaffected.                                                                                         |
| A queued total is per claim date and receiver, and a claim pays the receiver's whole total for that date                    | The engine requires the vault's queued total to cover the request at request time and nothing to remain after its claim (`UnexpectedQueuedShares`), so a partial or merged claim reverts rather than settling short.                                 |
| A queued redemption is priced when claimed, net of the withdrawal fee                                                       | Settlement pays whatever reaches the receiver, measured, so a different price changes only the amount, never its destination.                                                                                                                        |
| `instantRedeem` either pays in full or reverts                                                                              | The engine checks the exact receipt-token burn and the receiver's measured increase against the caller's minimum, so a partial fill reverts.                                                                                                         |
| `deposit` pulls exactly the approved amount and mints receipt tokens to the engine                                          | The engine requires the allowance to return to its standing residue and credits only the measured receipt-token increase, so any other pull reverts.                                                                                                 |
| `assetsUpdatedOn` is the time of the vault's last NAV report                                                                | Deposits and fee valuation trust it for freshness only; exits never read it.                                                                                                                                                                         |
| The vault is upgradeable by its owner                                                                                       | Nothing in the engine prevents a change; the measured-delta checks above make a changed vault revert rather than misreport, but a malicious upgrade can still devalue or strand backing, as any venue owner can. Treat the vault's owner as trusted. |

## Failure modes

The venue can refuse an immediate exit for lack of cash. Do not treat a pending queued withdrawal as cancellable or pay an unconfirmed claim.
[Timestamp, liquidity, receipt and settlement tests](../../../test/earn/engines/upshift/UpshiftEngine.t.sol) ·
[Claim state invariants](../../../test/earn/engines/upshift/UpshiftEngineInvariant.t.sol). See [venue assumptions](#venue-assumptions) for what the mocks cannot establish.

## Deployment

The engine has no factory. Deploy it unbound with the vault, a setup owner, `maxNavAge`, a name, and
a symbol; deploy the EarnVault with it as an existing engine; then the setup owner calls
`initializeEarnVault(earnVault, finalOwner)`, which requires the EarnVault's asset to equal the
vault's. Add the engine to the vault's sender whitelist before opening deposits when the vault
enforces one. Set `maxNavAge` above the vault's NAV reporting interval, or deposits stop between
reports.

A profile names the deployed engine as `{ "kind": "upshift", "address": … }`. The lifecycle's
binding inspection checks that the engine's vault reports its asset and receipt token, and reports
deposits blocked while the vault's NAV report is older than `maxNavAge`. The lifecycle sends the
engine one base unit, which keeps its base-asset balance slot nonzero as deposits pass through; no
engine read counts it. Deposit quotes invert the vault's redemption value before fees, since the
vault exposes no deposit preview. That value rounds down, so the quote brackets the mint and holds
only if every amount in the bracket converts; it reports the smallest amount's EarnShare.

[Local fixture](../../../script/earn/local/contracts/LocalUpshift.sol) · [Queued exit scenario](../../../e2e/modules/upshift/module.ts).

The [unit tests](../../../test/earn/engines/upshift/) run against
[`MockUpshiftVault`](../../../test/earn/helpers/UpshiftEngineMocks.sol), a fixture that follows the
vault's queue, fee, pause, and whitelist rules. It is not the vault's bytecode and proves nothing
about release compatibility.
