# Upshift engine

This page owns `UpshiftEngine` and `UpshiftRedeemReceiver`: their valuation, immediate and queued
exits, authorities, failure modes, deployment, and tests. The shared engine contract is in
[yield engines](../integrations/engines.md). Neither contract is covered by a completed audit
([audits](../../audits.md#coverage)). Its registry kind is `upshift`
([definition](../../../deployments/modules/earn/engines/upshift.ts)), so the lifecycle binds an
existing engine and localnet and E2E deploy it over a local fixture vault.

`UpshiftEngine` ([source](../../../src/earn/engines/upshift/UpshiftEngine.sol)) holds the receipt
tokens of one Upshift (August) tokenized vault for one EarnVault. The vault is not ERC-4626: it
issues a separate receipt token, prices it from a NAV its operator reports, pays an instant
redemption from idle cash, and queues a lagged redemption by claim date and receiver. The vault's
source is externally owned and is not vendored here; the engine calls it through
[`IUpshiftVault`](../../../src/interfaces/external/upshift/IUpshiftVault.sol).

## Contracts

### UpshiftEngine

The vault (`vault()`), its receipt token (`shareToken()`), the base asset (the vault's `asset()`), and
the receiver implementation are immutable; the EarnVault binding is set once; `maxNavAge` is nonzero.
One engine share is one raw receipt token.

The engine advertises `IEarnEngineRedeem`, `IEarnEngineAsyncRedeem`, `IEarnEngineFeeValuation`, and
`IEarnEngineHeldDeposit`. It does not advertise `IEarnEngineExactWithdraw` or
`IEarnEngineInKindDeposit`, so the EarnVault's exact-asset withdrawal and in-kind entry revert on
this engine.

Its `Ownable2Step` owner can only change the nonzero `maxNavAge`, and once the engine is bound only
while EarnVault deposits are paused (`setMaxNavAge`). No engine role can move receipt tokens or the
base asset, and there is no sweep.

### UpshiftRedeemReceiver

[`UpshiftRedeemReceiver`](../../../src/earn/engines/upshift/UpshiftRedeemReceiver.sol) is the address
one queued redemption is paid to. The engine deploys the implementation in its constructor and one
minimal proxy of it per request. `sweep(token, to)` sends the receiver's whole balance of `token`
to `to`, and only the engine that deployed the implementation can call it, for every proxy.

## Valuation and freshness

| Read                | Value                                                                                  |
| ------------------- | -------------------------------------------------------------------------------------- |
| `totalShares()`     | Receipt tokens the engine holds. Queued shares are excluded: the vault has taken them. |
| `valueOf(s)`        | `previewRedemption(s, false)` after the vault's lagged withdrawal fee                  |
| `totalAssets()`     | `valueOf(totalShares())`                                                               |
| `previewRedeem(s)`  | `previewRedemption(s, true)` after the vault's instant redemption fee                  |
| `assetsUpdatedOn()` | Read from the vault: when its NAV report was last updated                              |

Active NAV is therefore the lagged redemption value, and an immediate redemption pays less than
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

`redeem` calls the vault's `instantRedeem` with the EarnVault's receiver. It requires the engine's
receipt tokens to fall by exactly the requested shares (`UnexpectedVenueSharesBurned`), reports the
receiver's measured base-asset increase, and reverts below the caller's minimum
(`InsufficientAssetsReceived`). The vault reverts an instant redemption it cannot pay in full from
idle cash; there is no partial fill.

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

| Condition                                                                       | Effect                                                                                                                                                                  |
| ------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| NAV report older than `maxNavAge`                                               | Deposits revert and fee valuation is stale; exits are unaffected.                                                                                                       |
| Vault holds too little idle cash                                                | Immediate redemptions revert. New queued requests are unaffected.                                                                                                       |
| Vault withdrawals paused                                                        | Immediate redemptions, new requests, and claims revert. Open requests stay open and cannot be cancelled.                                                                |
| Vault has no redemption lag, or the request is above its withdrawal limit       | New requests revert in the vault.                                                                                                                                       |
| Engine removed from the vault's sender whitelist                                | Deposits, immediate redemptions, new requests, and claims revert. An open request settles only after its receiver is paid through the vault's `processAllClaimsByDate`. |
| Stored EarnVault receiver cannot receive the payout                             | `settleRedeem` reverts and the claim stays `Open`; nothing can redirect it.                                                                                             |
| Base asset sent to the engine                                                   | Not recoverable: no function moves it.                                                                                                                                  |
| Base asset sent to a receiver                                                   | Before settlement it is paid to that request. After settlement it is not recoverable.                                                                                   |
| Third party queues shares for a request's receiver, before or after the request | For the request's claim date they are claimed with it and paid to that request. For another date the engine never claims them.                                          |
| Receipt tokens sent to the engine                                               | Raw surplus the EarnVault quarantines ([accounting anchors](../architecture/system.md#accounting-anchors)).                                                             |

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
vault exposes no deposit preview.

### Local fixture

Localnet deploys
[`LocalUpshiftVault`](../../../script/earn/local/contracts/LocalUpshift.sol): a fee-free vault
over the base asset with a one-day redemption lag, operated by the deployer, that follows the same
queue rules as the Solidity test fixture. The engine belongs to a separate setup owner, so every
Upshift stack exercises the `bind-core` handoff. The
[`upshift-queued-redeem`](../../../e2e/modules/upshift/module.ts) case requests a queued exit,
checks that it cannot settle before the vault pays and stays open, has the E2E operator pay the
date as the vault's operator, and settles it from an outside account to the stored receiver for
exactly what the vault paid.

## Tests

Foundry, in
[`UpshiftEngine.t.sol`](../../../test/earn/engines/upshift/UpshiftEngine.t.sol): capabilities,
binding, access, deposit custody, valuation net of fees, NAV freshness, whitelist gating, immediate
redemption, the queued request, settlement at the claim-time price after a gain and after a loss,
settlement after the vault's operator already paid, blocked receivers, paused withdrawals,
third-party top-ups, standing allowances, and a custody-conservation fuzz test against a real
EarnVault.

[`UpshiftEngineInvariant.t.sol`](../../../test/earn/engines/upshift/UpshiftEngineInvariant.t.sol)
runs stateful invariants over deposits, immediate and queued exits, operator payouts, settlement,
NAV reports and gains, fees, blocked receivers, and paused withdrawals: the base asset never rests
on the engine or a settled receiver, both allowances stay at the standing unit, open claims match
the EarnVault's open requests, the EarnVault's engine shares match the engine's receipt tokens, and
every settlement pays its stored receiver exactly what the vault paid that request.
[`UpshiftEngineGas.t.sol`](../../../test/earn/gas/UpshiftEngineGas.t.sol) records steady deposit,
immediate redemption, request and settlement gas in `.gas-snapshot`, and
[`EarnUpshiftTip20Gas.t.sol`](../../../test/spend/gas/EarnUpshiftTip20Gas.t.sol) measures the same
paths on a real TIP-20 base asset under Tempo's hardfork in
[`snapshots/earn-upshift-tip20.json`](../../../snapshots/earn-upshift-tip20.json), beside the
EarnVault's cost over a mock async engine.

[`EarnVaultAccountingInvariant.t.sol`](../../../test/earn/core/EarnVaultAccountingInvariant.t.sol)
runs the shared fee and accounting model over the engine with several depositors, NAV gains and
losses, NAV reports and active fees, as it does for the Hold and PropAMM engines; it leaves out
exact-withdrawal actions, which the engine does not support.
[`upshift.test.ts`](../../../deployments/modules/earn/engines/upshift.test.ts) covers the
definition's binding inspection, deposit readiness and deposit quote.

The suite runs against
[`MockUpshiftVault`](../../../test/earn/helpers/UpshiftEngineMocks.sol), a fixture that follows the
vault's queue, fee, pause, and whitelist rules. It is not the vault's bytecode and proves nothing
about release compatibility.
