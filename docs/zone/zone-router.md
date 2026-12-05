# Zone router

[`ZoneRouter`](../../src/zone/ZoneRouter.sol) takes a Zone's withdrawal callbacks on Tempo: Earn
deposits and redemptions, and spends through spenders fixed at deployment.
[`ZoneRouterFactory`](../../src/zone/ZoneRouterFactory.sol) deploys it, and the
[spenders](#spenders) pay a spend: `SendSpender`, in [`src/zone/spenders/`](../../src/zone/spenders/),
to a public address, and a card program's `CardSpender`, in [`src/spend/`](../spend/README.md), through
its card provider. The router, its factory and `SendSpender` live in the
[`src/zone/`](README.md) domain of the repository's one Foundry project, compiled with solar, and import only
Earn's interfaces. Card spend through it is in the [card spend design](../spend/design.md).

`SingleZoneEarnRouter` ([Earn's zone router](../earn/modules/zone-router.md)) is the router Earn runs in
production today. `ZoneRouter`'s Earn ops accept its callback data byte for byte and report the same
views, so Earn clients can move to it.

## Modes

A router has no owner and no setters. Its mode is fixed at deployment; a different mode is a new
router.

- **`zoneId`**, the only source Zone (`allowedZoneId`).
- **`enabledOps`**, a bitmask of Deposit, Redeem and Spend. A disabled op reverts `OpDisabled`.
- **`spenders`**, the `ISpender` contracts Spend may use, written once by the constructor.
  Required when Spend is enabled, empty otherwise.
- **`earnVault`, `privateAsset`, `pool`, `customerId`**, as `SingleZoneEarnRouter` binds them.
  Required when Deposit or Redeem is enabled (`pool` and `customerId` only when the private asset is
  not the vault asset), and all zero otherwise.

The constructor rejects inconsistent combinations. A profile states its mode as `ops`, `earn` and
`spenders`; the common modes are:

| Mode                       | Ops                    | Spenders      | Vault |
| -------------------------- | ---------------------- | ------------- | ----- |
| Earn                       | Deposit, Redeem        | —             | Yes   |
| Card, closed loop          | Spend                  | `CardSpender` | —     |
| Card and Earn, closed loop | Deposit, Redeem, Spend | `CardSpender` | Yes   |

One router per Zone can serve several programs by listing each one's `CardSpender`.

## Factory

- **Ownerless and permissionless.** `deploy(mode)` creates the router with CREATE2, salted by the
  mode's hash: one mode has one address, and deploying it again returns the existing router.
  `predict(mode)` gives the address in advance.
- **Provenance.** `isRouter(address)` and `RouterDeployed(router, modeHash, mode)` let a Zone admin
  check that a gateway came from the factory, with the expected mode, before admitting it.
- **One factory per router version.** A new version ships as a new factory; deployed routers keep
  working, and each customer moves by deploying its mode there and having its Zone admit it.
- **Size.** The router's runtime is 10.7 KiB and the factory's 14.0 KiB, under the 24 KiB limit.

Nobody can change a deployed router. Enabling a spender or op means deploying a new router through
the factory and having the Zone's Portal admin admit it as a gateway; the old router stays deployed
so callbacks already on their way finish or bounce. The only authority is the one Zones already
have: which gateways they admit.

## Deployment

A deployment profile's [`zoneRouter`](../../profiles/README.md#zone-routers) deploys one router
with `pnpm earn deploy` beside its Earn stack, through the release `ZoneRouterFactory`, which
[`pnpm release`](../deployment/deployment.md#releases) deploys and the release registry names; a
profile never deploys a factory, and a network without one in its registry fails. The lifecycle runs
the `script/zone/deploy/` scripts from the repository root, compiled with solar and source-verified
like Earn's contracts, and records the factory as `zoneRouterFactory`:

1. `deploy-zone-router`: `factory.deploy(mode)`, then a check of `isRouter`, `predict` and every
   immutable against the mode. When anyone, such as Bridge with its [router script](../spend/bridge/deploy.md#4-deploy-the-router-for-each-zone), already deployed the mode
   through the factory, the step adopts that router and records its `RouterDeployed` transaction,
   which is also what it records after its own run, so a router someone created in between keeps
   its real creation transaction;
2. activation, each verified onchain and otherwise handed off to its owner: `authorize-zone-router`
   (the PropAMM pool owner admits a converting Earn mode), `enable-zone-router-tokens` (the Zone
   enables EarnShare and the private asset for Earn ops), `register-zone-router-gateway` (the
   Portal administrator admits the router as a callback gateway when the Zone restricts gateways)
   and `admit-zone-router-account` (when the Zone enforces account access with open gateways, the
   router returns funds as an ordinary depositor, so the Portal administrator admits it with
   `setAllowedAccount`; the Portal holds one role per account, so a router needs only one of the
   two, and after the Zone changes gateway mode either step revokes the old role and grants the new
   one in one batch), then `seed-zone-router` (the deployer sends the router and each listed
   spender verified as the release `SendSpender` 1 base unit of each stack token they handle and
   calls `warm` for each token the router returns to its Zone, so no callback creates those slots;
   EarnShare units only when the vault restarts unbacked pools. Each call is simulated first; units a
   token's transfer policy refuses, or an unverified spender's, are noted rather than sent, see
   [balance residues](../deployment/deployment.md#gas-residue-after-deployment)).
   The lifecycle cannot authenticate a spender's implementation, so a router that lists spenders is
   always handed to the pool owner and the Portal administrator, who check every spender first.
   Before any automatic pool admission or Portal role grant, read-only constructor simulations of the reviewed local
   factory and router builds must match the deployed runtime exactly, including their immutable
   values. A matching getter or address alone is insufficient; missing evidence stops the grant.

The module also lists the router and its Zone's Portal, Messenger, Outbox and sequencers, and its
spenders when the route is intended to move EarnShare, as
[required members](../earn/modules/access.md#required-members) of EarnShare's access policy. This
includes Earn operations, a same-Zone sibling private Earn router, or a Portal that already enables
EarnShare; unrelated Spend-only modes do not require those memberships.
`pnpm earn verify` rechecks the factory provenance and mode and reports gateway, account,
token, seed and conversion readiness, and for each spender: that its `ROUTER_FACTORY()` is the router's
factory, that it is a `CardSpender` the release `CardFactory` for that factory deployed or the
release `SendSpender` for its settings (both predicted from this checkout's builds, the
`SendSpender` with the deployed one's compiler metadata so a comment-only source edit keeps its
address), and, on a
protected EarnShare the route is intended to move, that the policy admits it. A profile deploys no spender: it lists deployed ones in
`spenders`, such as a release's `SendSpender` or a card program's `CardSpender`.

[`pnpm release`](../deployment/deployment.md#releases) deploys and source-verifies the
`ZoneRouterFactory` and the `SendSpender` that never converts, through the CREATE2 deployer with
Earn's release salt, so each lands at an address its build fixes and whoever deploys the same one,
Tempo or an integrator, gets the same contract; a router lands at its factory's `predict(mode)`.
Admission and pool authorization stay with their owners, as above.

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
6. emits `Spent(spender, token, used, change, zoneDepositHash)`, with a zero hash when there is no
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

```text
interface ISpender {
    // Pays from the maxInput of token the router transferred to it before the call. Reverts
    // unless the caller is a listed router of its factory and the payment it makes is complete.
    // Transfers all unused input back to the router before returning and keeps none.
    function spendFrom(address token, uint256 maxInput, bytes calldata data) external;
}
```

### `SendSpender`

[`SendSpender`](../../src/zone/spenders/SendSpender.sol) pays a public address. A mode allows sends only if
it lists a `SendSpender`; a closed-loop mode, listing only its card program's spender, does not. It
has no owner or setters. Its settings, fixed at deployment, are the `ZoneRouterFactory` whose routers
may call it and an optional conversion binding:
a vault, a pool pairing that vault's asset with one other stablecoin of equal decimals (its par
stablecoin), and a customer ID, all set or all zero. Its `spenderData` is
`abi.encode(Send(to, token, amount, vault, ref))`, and `to` receives exactly `amount` of `token`:

| `vault`         | `token`                     | Input         | How it pays                                                                  |
| --------------- | --------------------------- | ------------- | ---------------------------------------------------------------------------- |
| Zero            | The withdrawn token         | That token    | Transfers `amount` (a stablecoin or EarnShare)                               |
| Any vault       | The vault asset             | Its EarnShare | An exact withdrawal of `amount` to `to` for at most `maxInput` (below)       |
| Its bound vault | That vault's par stablecoin | Its EarnShare | An exact withdrawal to itself, then the pool at the oracle's exact par price |

An exact withdrawal goes through the vault's callback when the vault reports it by ERC-165 detection:
it must affirm `IEarnVaultWithdrawCallback` and deny `0xffffffff` (so a fallback answering true to
everything fails), each probe capped at 30,000 gas and one return word. A vault that affirms the
interface without implementing it cannot settle: the callback must clear the spender's armed vault and
the payee must be paid. The spender then calls
`withdrawExactWithCallback(amount, receiver, maxInput)`, and the vault calls `earnWithdrawCallback` back
with its quote, which the spender pays by transfer, so no allowance slot is written. Only the vault
being redeemed may call back, once, for at most `maxInput` (`NotVault`, `InsufficientInput`), and a
vault that never calls back cannot settle (`NothingSpent`). That callback is the spender's one entry
point outside its lock, and `spendFrom` holds the lock around it. The callback path burns at most the
vault's own quote, so a burn above the quote but within `maxInput` reverts there with
`ExceedsMaxEarnShares`; on that error alone the spender retries with an exact `maxInput` approval and
`withdrawExact(amount, receiver, maxInput)`, which is how it redeems from any other vault. It clears
that approval afterward.

Conversion runs only from the bound vault's asset into its par stablecoin; any other vault, token
or direction reverts with `ConversionNotAllowed`, so a vault the caller makes up cannot trade through
the pool. The constructor checks the pair and the equal decimals. The spender checks that `to`'s
balance rose by exactly `amount`, so a vault or pool that reports success without paying cannot
settle. For a [virtual address](https://github.com/tempoxyz/tempo/blob/main/tips/tip-1022.md), which
a TIP-20 transfer credits to its registered master, it measures the master that Tempo's address
registry resolves, redeems to itself and transfers to `to` (Earn's engines measure the literal
receiver), and reverts for an unregistered one, as the transfer would. It refuses `to`, or the master
it resolves to, when that is itself or the calling router (`InvalidRecipient`): the router returns
only the input token, so an output paid to it would stay there. It hands every unused unit
back to the router and keeps no balance: the input is a token the router's Zone Portal withdrew, which
is a TIP-20 (a Portal enables only TIP-20s), so the transfer back leaves exactly the baseline. A redemption
to itself must leave its asset balance, and for a conversion its par stablecoin balance, where they were
before the spend (`ResidualBalance`); a redemption straight to a plain `to` never pays the spender, so only `to` is measured. With a conversion binding it keeps a standing maximum
`convertAsset` approval to its immutable pool, set once by its constructor, which Tempo would otherwise
charge as a new storage slot on a conversion; otherwise it keeps no allowance. Tokens sent to it outside a spend are not
rescued; only that pool could pull stranded `convertAsset`. Whoever builds the callback picks `to` and
`vault` and spends only their own input, capped at `maxInput`. Conversion needs the pool owner to
admit the spender as a taker and recipient.
It emits `Sent(ref, to, inputToken, outputToken, amount, inputConsumed, inputReturned)` and
no Zone account or `senderTag`. [`pnpm release`](../deployment/deployment.md#releases) deploys the
one that never converts, bound to the release `ZoneRouterFactory`; a converting one takes its vault,
pool and customer ID in `DeployRouterRelease`'s `sendSpender` entry point, run with
`forge script`. List either in a profile's `zoneRouter.spenders`.

### `CardSpender`

[`CardSpender`](../../src/spend/CardSpender.sol) is a card program's spender: `spendFrom` pays the
`CardSpend` in `spenderData` to a destination its provider authorizes for a private spend, directly or through
the provider's payout target (a Bridge program's spender clone and "TS" handler), and returns the unused
input. Its checks are in the [card spend design](../spend/design.md#what-the-program-checks).

## Invariants

The [Zone router threat model](../threat-models/zone-router.md) states these with the code that
enforces each, and the risks the design accepts.

1. No owner, setters or rescue; the mode is fixed at deployment.
2. Callbacks accept only the canonical Zone Messenger, the router's Zone and that Zone's
   Factory-registered Portal, which the constructor reads once: a Zone's Portal never changes, so a
   router cannot be deployed for a Zone that has none.
3. Every successful callback returns its output through the source Portal, except what a listed
   spender uses, at most the callback's `maxInput`.
4. Conversion happens only at the pool oracle's exact par price with measured 1:1 output.
5. No balance a callback brings stays with the router (a one-unit seed anyone sends it stays as it
   is), and no allowance except a standing approval to its own Zone's Portal and standing
   maximum approvals to its immutable EarnVault and pool, which Tempo would otherwise charge as a
   new storage slot on every op. The constructor sets the Earn ops' approvals (to the EarnVault, the
   pool, and the Portal for each op's return token), so Earn ops read no allowance; a TIP-20 never
   spends down a maximum allowance.
6. The router never emits or stores `senderTag`.
7. A spender pays only inside a spend from a router its factory deployed whose mode lists it.

## Not built yet

- **One shared router.** Once modes settle, each mode becomes an immutable route on one ownerless
  router, and each Zone's Portal admin approves the routes it accepts. `routeId` adds 32 bytes per
  callback (a `SendSpender` send becomes 800 bytes and a card spend 928).
