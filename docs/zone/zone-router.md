# Zone router

[`ZoneRouter`](../../src/zone/ZoneRouter.sol) takes a Zone's withdrawal callbacks on Tempo: Earn
deposits and redemptions, and spends through spenders fixed at deployment.
[`ZoneRouterFactory`](../../src/zone/ZoneRouterFactory.sol) deploys it, and the
[spenders](#spenders) pay a spend: `SendSpender`, in [`src/zone/spenders/`](../../src/zone/spenders/),
to a public address, and [card programs](../spend/design.md) through their providers.

`SingleZoneEarnRouter` ([Earn's zone router](../earn/modules/zone-router.md)) is the router Earn runs in
production today. `ZoneRouter`'s Earn ops accept its callback data byte for byte and report the same
views, so Earn clients can move to it.

For the separate T15 design with one L1 receiver per integration, see [Shared Zone endpoints](endpoints.md).

## Modes

The [profile parser and mode encoder](../../deployments/modules/zone-router/profile.ts) bind a Zone,
its enabled operations, and its ordered spenders into the constructor. The
[constructor tests](../../deployments/modules/zone-router/profile.test.ts) exercise Earn, Spend,
same-asset and combined modes. A deployed mode cannot be edited; one router can serve several
programs by listing each program's spender at creation.

## Factory

Before admitting a gateway, check [factory provenance and mode](../../test/zone/ZoneRouter.t.sol).
A new version needs a new factory and gateway admission. Keep the old router available for
[in-flight callbacks](../../test/zone/ZoneRouterReplacement.t.sol).

## Deployment

A [profile](../../profiles/README.md#zone-routers) uses the [released factory](../deployment/deployment.md#releases).
Its ordered list identifies deployed spenders, including a program the profile provisions separately.
[Deployment and activation tests](../../deployments/modules/zone-router/steps.test.ts) cover adoption and handoffs.

For a router with spenders, the pool owner and Portal administrator must review each spender before
granting access. An address or getter alone does not attest to its runtime. Check the
[inspection results](../../deployments/modules/zone-router/inspection.ts), [policy membership](../../deployments/modules/earn/access-policy/membership.ts)
and [balance residues](../deployment/deployment.md#gas-residue-after-deployment) before enabling traffic.
Changing the gateway mode can require replacing a Portal role, not adding another one.

## Ops

The router reads the first callback word before decoding, so ops 0 and 1 keep
`SingleZoneEarnRouter`'s layout and `viem/tempo`'s `earnRouterCallbackData` works unchanged.

| Op        | Input                               | What the router does                                            | Back to the Zone |
| --------- | ----------------------------------- | --------------------------------------------------------------- | ---------------- |
| 0 Deposit | Private asset                       | As `SingleZoneEarnRouter`                                       | EarnShare        |
| 1 Redeem  | EarnShare                           | As `SingleZoneEarnRouter`                                       | Private asset    |
| 2 Spend   | Any token the source Portal enables | Transfers `maxInput` to a listed spender, measures what it used | Unused input     |

Every return to the source Zone is an encrypted deposit, with a refund recipient, of a token enabled
with deposits active. The router checks the refund recipient itself and leaves the token checks to
the Portal: its `depositEncrypted` reverts while it is paused, for a token it has not enabled or whose
deposits are inactive, and for an amount below its deposit fee plus its bounce-back reserve
(`DepositTooSmall`). Ops 0 and 1 use `SingleZoneEarnRouter`'s `ZoneReturn`; Spend's `SpendReturn`
adds `maxDepositFee` and reverts if the Portal's deposit fee is above it, a cap the Portal does not
enforce. Any revert bounces the whole input to the withdrawal's fallback recipient in the Zone.

Ops 0 and 1 have no deposit-fee cap, so the Zone admin is trusted on the deposit fee for Earn
deposits and redemptions. The router hands their whole output to `depositEncrypted`, and the Portal
charges `FIXED_DEPOSIT_GAS` times `zoneGasRate`, which the admin sets (up to `MAX_GAS_FEE_RATE`) and
receives, refusing only a return below the fee plus the bounce-back reserve. An admin that raises
the rate just before processing an Earn withdrawal keeps nearly all of its return; `minEarnShares`
and `minOutputAmount` bound the output before the fee. The
[threat model](../threat-models/zone-router.md#accepted-risks) records this.

The router reads each op's tuple in place from calldata rather than copying it to memory. Its
member reads are bounded by the end of the call's calldata, so the callback data must end it: a
callback whose length is not whole words (an `abi.encode` result with stray bytes after it)
reverts `BadFlow`. The ZoneMessenger's typed call always ends with the callback data.

### Spend

Callback data: `op`, `spender`, `maxInput`, `spenderData` and `SpendReturn`. With the Portal's 64-byte
ciphertext, a `SendSpender` send is 768 of the outbox's 1,024 bytes and a card spend (nine static
words of `CardSpend`) 896; a test pins both. A Spend callback:

1. authenticates as ops 0 and 1, and requires the spender to be listed;
2. requires `0 < maxInput <= amount` and a nonzero refund recipient;
3. transfers exactly `maxInput` to the spender and calls `spendFrom(token, maxInput, spenderData)`;
   the spender hands back what it did not use;
4. requires `0 < used <= maxInput`, measured from its own balance;
5. returns the change, `amount - used`, to the source Zone when it is not zero, through a standing
   approval to that Portal (below), after checking the deposit fee against `maxDepositFee` (read once
   the spender has run, since the Portal's admin may change it meanwhile). The Portal refuses the
   deposit while it is paused, for a token whose deposits are not active, and below its deposit fee
   plus its bounce-back reserve (`calculateDepositFee() + calculateBouncebackFee()`, reverting
   `DepositTooSmall`), so the whole input bounces and the spender's payment rolls back with it. A
   sender sizes `maxInput` so the change is either zero or at least that minimum;
6. emits `Spent`, with a zero hash when there is no
   change, and no `senderTag`, action ID or Zone account. The spender emits its own detail. Neither
   event proves a Zone spend alone: bind it to the source Portal's `WithdrawalProcessed` for the
   router in the same transaction.

`maxInput` is set in the sender's Zone transaction, not by the spender, so no spender can take more
than the sender allowed, and the change always returns. The router transfers rather than approves:
the spender never holds an allowance from it, and the callback skips the roughly 250k gas Tempo
charges for writing an allowance slot. A listed spender that keeps its input without paying looks
settled, within `maxInput`, so spenders are trusted to the extent of the sender's `maxInput`. The
router accepts any enabled token and leaves it to the spender to refuse one it cannot use.

The change goes back through a standing maximum approval to the source Portal, set on the first
spend of a token and topped up only when it runs low. Clearing it after each deposit would create
the allowance slot again on every callback, which Tempo charges (TIP-1000) against the callback's
gas limit; the Portal is the Zone's own, and the router holds nothing between callbacks. This rests on
an invariant of the Portal: it moves the router's tokens only inside a `depositEncrypted` call the
router makes, pulling exactly that deposit's amount. Anyone can
set it ahead of the first callback with `warm(token)`. Earn ops keep it too, on every router, and
`SingleZoneEarnRouter` does the same.

## Spenders

A spender adapts one payee system to the Spend op through `ISpender`. A generic one lives in
[`src/zone/spenders/`](../../src/zone/spenders/); one built for a single integrator lives
with that integration and imports the interface from here. Each has no owner and keeps none of a
callback's input. A mode lists the spenders it allows, and only those can be named in a
callback.

Each spender also authenticates the router: it binds one `ZoneRouterFactory` (`ROUTER_FACTORY`) at
deployment and accepts `spendFrom` only from a router that factory deployed whose mode lists it
([`SpenderAuth`](../../src/zone/spenders/SpenderAuth.sol)), otherwise reverting `NotRouter`.
So `maxInput` is always what a router measured out, and nobody can spend a balance a spender holds
or drive a pool that admitted it outside a router's spend. List a spender only in modes deployed
through the factory it binds. A router trusts each listed spender up to `maxInput`, so before
admitting a router a Zone admin checks that every listed spender has no proxy or upgrade path: its
codehash matches its released build.

| Spender       | Pays                                                                                | `spenderData`           | Binding fixed at deployment              |
| ------------- | ----------------------------------------------------------------------------------- | ----------------------- | ---------------------------------------- |
| `SendSpender` | A public address, in the withdrawn token or redeemed from Earn                      | `abi.encode(Send)`      | Optional vault, par pool and customer ID |
| `CardSpender` | A destination its provider authorizes (Rain collateral, a Bridge settlement wallet) | `abi.encode(CardSpend)` | The provider                             |

The `SendSpender` that never converts is a [release](../deployment/deployment.md#releases) and a
Bridge program's `CardSpender` deploys from a profile's [`cards`](../../profiles/README.md#card-programs),
each at a deterministic address, and listed in a profile's `zoneRouter.spenders`.

### `ISpender`

[`ISpender`](../../src/interfaces/zone/ISpender.sol) is the interface.

### `SendSpender`

Use [SendSpender](../../src/zone/spenders/SendSpender.sol) to pay a public address. An unbound spender can send the withdrawn token or redeem EarnShare into its vault asset. Converting to a different stablecoin requires a spender bound to that vault and its equal-decimal pool. A closed-loop card mode should list its card program's spender, not a public send spender.

[Executable send, redeem and conversion examples](../../test/zone/SendSpender.t.sol) · [Callback, input and destination checks](../../test/zone/SendSpenderGuards.t.sol).
Public payments disclose the recipient and amount; a private source does not make the destination private.

### `CardSpender`

[`CardSpender`](../../src/spend/CardSpender.sol) is a card program's spender: `spendFrom` pays the
`CardSpend` in `spenderData` to a destination its provider authorizes for a private spend, directly or through
the provider's payout target (a Bridge program's spender clone and "TS" handler), and returns the unused
input. Its checks are in the [card spend design](../spend/design.md#what-the-program-checks).

## Invariants

The [router guard tests](../../test/zone/ZoneRouterGuards.t.sol), [Earn custody tests](../../test/zone/earn/ZoneRouterEarnCustody.t.sol)
and [send spender guards](../../test/zone/SendSpenderGuards.t.sol) exercise the implementation. The
[threat model](../threat-models/zone-router.md) records assumptions outside those tests.

## Not built yet

- **One shared router.** Once modes settle, each mode becomes an immutable route on one ownerless
  router, and each Zone's Portal admin approves the routes it accepts. `routeId` adds 32 bytes per
  callback (a `SendSpender` send becomes 800 bytes and a card spend 928).
