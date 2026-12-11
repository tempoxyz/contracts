# Design

[Bridge](bridge/README.md) pays through a spender clone. [Rain](rain/README.md) pays collateral directly.

## Components

Cardholders authorize a [program](../../src/spend/CardSpender.sol), not an interchangeable backend.
A replacement requires new keys and a new router admission. The [factory](../../src/spend/CardFactory.sol)
binds the program to its provider and router factory. Bridge can stop programs at its spender factory;
Rain has no on-chain pause and must revoke the relevant keys.

## The provider

The [provider interfaces](../../src/interfaces/spend/ICardProvider.sol) separate destination and vault
policy from the optional payout mechanism. Allowing a vault is as consequential as adding a destination:
its withdrawal determines where the funds go. A payout target must enforce the policy itself.

## Flows

```mermaid
sequenceDiagram
    participant P as Provider backend
    participant A as Cardholder account
    participant Z as Cardholder Zone account
    participant R as ZoneRouter
    participant C as CardSpender
    participant T as Payout target (Bridge clone) or none
    participant D as Provider destination
    Note over P,A: Public
    P->>A: L1 tx, provider access key
    A->>C: approve(amount + 1), spend, approve(1)
    C->>D: pay directly, or through T
    Note over P,Z: Private
    P->>Z: Zone tx, provider Zone key
    Z->>R: requestWithdrawal (callback)
    R->>C: transfer maxInput, spendFrom
    C->>D: pay directly, or through T
    C->>R: return unused input
    R->>Z: depositEncrypted(change)
```

- **Public.** The provider sends one L1 transaction from the cardholder's account, signed with an access
  key the cardholder scoped to `token.approve(recipient = program)` and `program.spend`, with a periodic
  limit. It approves the amount plus 1 base unit (and, for Earn, the share quote plus 1), spends, and
  sets each approval back to 1 base unit. The provider approves the card on the L1 receipt.
- **Keep the public allowance nonzero.** `spend` pulls with `transferFrom`, so an approval of the exact
  amount, or a reset to 0 afterwards, clears the cardholder's TIP-20 allowance slot, and the next
  approval creates it again (250,000 gas unless a TIP-1060 storage credit covers it). After `spend`, set
  the allowance back to 1 base unit, never 0. The key's limit counts each approval's increase over the
  current allowance, so the first spend from a zero allowance needs headroom for the extra unit; without
  it, approve the exact amount for that spend. Never leave more than 1 unit approved: the key's limit
  counts only approvals, so anything left, such as an unused share tolerance, could be pulled by a later
  spend past the period's limit. Only `spend` can pull the 1 unit, from `msg.sender`: the cardholder's
  own account, in a transaction its key signs.
- **Private.** The provider sends one Zone transaction from the cardholder's Zone account, signed with a
  Zone key scoped to the outbox, that withdraws `maxInput` plus change to the router with Spend callback
  data naming the program as spender. The provider approves the card on the Zone receipt; the L1 settles
  about a second later on a local Zone. If settlement reverts, the portal returns the whole withdrawal to
  the Zone and the provider's reserve covers the card.

The withdrawal parameters, fees, change and callback gas follow the Bridge design's
[private spend](bridge/design.md#withdrawal-parameters); the `CardSpend` callback is 896 bytes of the
outbox's 1,024. Bridge's callback gas figures were measured on its payout path. `warm` does nothing
for a program that pays directly (Rain); anyone calls `warmVault(vault)` instead, for a vault the provider
allows, so its first Earn spend does not create the standing approval to that vault (a new allowance slot,
TIP-1000). Anyone may also send a program one unit of each token it handles: `spendFrom` treats what the
program holds as its baseline and leaves it there, so a spend never creates the program's balance slot
(about 250k gas). The Rain E2E requests 3,000,000.

## What the program checks

[CardSpender](../../src/spend/CardSpender.sol) implements public and router-funded spends.
[Guard tests](../../test/spend/core/CardSpenderGuards.t.sol), [refund tests](../../test/spend/core/RefundReceivePolicy.t.sol) and
[approval tests](../../test/spend/core/CardSpenderApprovals.t.sol) exercise the direct and provider payout paths.
Integrators should set a nonzero maximum share cost when paying from a vault; zero accepts the live price.

## Invariants

The [card spend threat model](../threat-models/card-spend.md#security-invariants) owns the invariants every program keeps.

Tests: [`test/spend/core/`](../../test/spend/core/) runs every program behavior twice, paying directly and
through a payout target, with mock provider contracts and no real provider; each provider's tests run its provider contract on a
real program ([bridge](bridge/harness.md), [rain](rain/README.md#evidence)), and
[`e2e/spend`](../../e2e/spend/) runs both on a real L1 and Zone.

## Privacy

"Private" means the L1 settlement does not name the cardholder: the payer is the router, the destination
is one the program shares across cardholders, and the change returns as an encrypted deposit. The Zone's
sequencer sees the cardholder's withdrawal, and the L1 shows each spend's amount, token, destination and
time. A provider contract that authorized a cardholder-specific destination when `isPrivate` is true would break
this, so providers authorize only pooled destinations for a private spend (Rain:
[destinations](rain/README.md#destinations)). `BridgeProvider` answers alike for both paths, so Bridge
governance must authorize only settlement wallets every cardholder shares. A spend's `ref` is public on
the L1: a provider uses a reference that cannot be linked to the cardholder for a private spend, such as
`keccak256(pullId, programSecret)` with a secret of its own per program.

### Reconciliation

Spend events are not proof of payment, and `ref` is advisory: it comes from callback data anyone can
write. A provider reconciles a spend by its transaction and log index, and binds a private spend's
`CardSpent` and `InputSpent` to the Portal's `WithdrawalProcessed` and the router's `Spent` in the same
transaction, a public one to its own access key's transaction. `availableBalance` is an upper bound on what
one spend can pay: it values shares with `previewRedeem`, while a spend pays at the `previewWithdraw`
cost, which rounds against the payer, and a private spend carries one token, so it never mixes the
stablecoin and shares.

## Accepted risks

The [card spend threat model](../threat-models/card-spend.md#accepted-risks) owns the risks the design accepts.

## Adding a provider

Keep private destinations pooled. Use a payout target only when the provider must move the funds.
[Provider contracts](../../src/spend/providers/) · [Provenance](../../vendor/VENDORED.md) · [E2E adapter](../../e2e/spend/src/provider.ts).
