# End-to-end flows

The links below lead to executable examples of the core transactions. Capability sequences (private
routing, Veda queues, rewards, and holder migration) are on their
[capability module pages](../README.md#capability-modules). Amounts are named by unit
([units](system.md#units)).

## Participants

A holder calls the EarnVault to exchange assets for shares or redeem them. Its engine is the contract that holds the position in the yield venue. EarnFees tracks the shares owed to fee recipients.
See [units and custody](system.md#custody-model).

## Self-recipient public calls

The [self-recipient overloads](../reference/contracts.md#user-and-accounting-api) follow the same
sequences with the receiver fixed to `msg.sender`; for a direct Tempo access-key transaction, that is
the account authorizing the key.

## Direct public deposit

Approve the base asset to the EarnVault, then deposit with a receiver and a minimum share output.
The [deposit tests](../../../test/earn/core/EarnVaultCore.t.sol), [rounding tests](../../../test/earn/core/EarnRoundingAndGuards.t.sol) and
[capacity tests](../../../test/earn/core/EarnVaultCapacity.t.sol) exercise the actual call.

## Direct public redemption and exact withdrawal

Redeem a share amount with a minimum asset output, or withdraw an exact asset amount with a maximum share cost.
With `withdrawExactWithCallback`, the vault calls back to collect shares before it finishes the withdrawal. Do not price another trade from vault views during that call.
[Callback interface](../../../src/interfaces/earn/IEarnWithdrawCallback.sol) · [Payment, refund and reentry tests](../../../test/earn/core/EarnVaultWithdrawCallback.t.sol) ·
[Direct exits](../../../test/earn/core/EarnVaultCore.t.sol).

## Existing ERC-4626 share entry

For a holder who already owns shares in the current venue, use [in-kind entry](../modules/migration.md#entry-with-existing-venue-shares).
[Executable venue-share flows](../../../test/earn/core/EarnVaultVenueShares.t.sol).

## Public and source-vault composition

Public callers use the EarnVault directly. A holder leaving another vault composes its own
redemption, an EarnVault deposit, and an optional Zone deposit in one Tempo Transaction
([source-vault composition](../modules/migration.md#source-vault-composition)).

## Private callback routing

Private deposits and redemptions run through the stack's `SingleZoneEarnRouter` as authenticated
Zone withdrawal callbacks that call the EarnVault's public `deposit` and `redeem`. Their sequence,
par conversion, and failure behavior are in [Tempo Zones](../modules/zone-router.md#private-flows).
The EarnVault never stores, approves, or executes a swap.

## Fee accrual and claim

[Checkpoint, preview and claim](../../../test/earn/core/EarnVaultFees.t.sol) · [End-to-end pending fee transition](../../../e2e/modules/fees/pending.ts).

## Contribution

A contribution is for existing holders. It is not a deposit for the funder.
See [vault tests](../../../test/earn/core/EarnVaultCore.t.sol) and [the bounded contribution flow](../../../test/earn/rewards/EarnContributionController.t.sol).

## Async redemption

### Request

The requester approves EarnShare and names a receiver. Keep that receiver and the emitted request ID; neither the payout nor a cancellation can be redirected.
[Request, burn and snapshot tests](../../../test/earn/core/EarnVaultAsync.t.sol).

### Finalization

The engine pays the stored receiver through the vault. Receiver hooks are notifications, not proof of payment.
[Receiver-hook tests](../../../test/earn/engines/veda/VedaEngineReceiverHook.t.sol) · [Settlement tests](../../../test/earn/core/EarnVaultAsync.t.sol).

### Cancellation

When a venue returns the queued position instead of paying assets, the vault mints shares to the stored receiver. The requester cannot redirect them.
[Cancellation bounds, empty pools and re-entry](../../../test/earn/core/EarnVaultAsync.t.sol).

## Stack replacement

Per-holder moves to a replacement stack are sequenced in
[existing vault migration](../modules/migration.md#stack-replacement).
