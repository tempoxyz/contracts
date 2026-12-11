# Earn transaction flows

[Client integration](../integrations/client.md) · [Private callbacks](../modules/zone-router.md#private-flows)

## Self-recipient public calls

For direct access-key transactions, the self-recipient [overloads](../../../src/interfaces/earn/IEarnVault.sol)
pay the account authorizing the key. [Deposits and redemptions](../../../test/earn/core/EarnVaultCore.t.sol) ·
[In-kind entry](../../../test/earn/core/EarnVaultVenueShares.t.sol).

## Direct public redemption and exact withdrawal

Do not price another trade from vault views during the [withdrawal callback](../../../test/earn/core/EarnVaultWithdrawCallback.t.sol).

## Fee accrual and claim

[Pending to minted](../../../e2e/modules/fees/pending.ts) · [Claims](../../../test/earn/core/EarnVaultFees.t.sol).

## Contribution

[Bounded funding](../../../test/earn/rewards/EarnContributionController.t.sol) benefits existing holders, not the funder.

## Async redemption

Keep the request ID and receiver. [Settlement and cancellation](../../../test/earn/core/EarnVaultAsync.t.sol)
cannot redirect the payout. [Receiver hooks](../../../test/earn/engines/veda/VedaEngineReceiverHook.t.sol)
are notifications, not proof of payment.
