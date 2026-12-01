# Org router

Not built yet. This page specifies [`IOrgRouter`](../../src/interfaces/zone/IOrgRouter.sol): one
ownerless router for every Zone's withdrawal callbacks on Tempo, scoped by the sender's
[ZoneIdentity](https://github.com/tempoxyz/tempo/pull/9436) org (TIP-1180, active from T15). It
covers the same ops as [`ZoneRouter`](zone-router.md), but where `ZoneRouter` fixes one Zone's
routes in a mode and deploys a router per mode, the org router is deployed once and learns who may
use what from grants by authorities that already exist.

## Why one router

On a Zone that many orgs share, TIP-1180 turns the portal's `accessMode` and `gatewayMode` off,
and an org's `withdrawTo` targets list the routers its members may call. Any org whose policy
opens withdrawals, and org 0, which may withdraw anywhere, can then reach any router. A router per
mode would need a router per org to stay scoped, and a new org would mean a new deploy, a new
token-policy entry with each issuer, and new targets. One router that reads the sender's org keeps
each org scoped while a new org joins as configuration, as TIP-1180 intends.

## Authentication and the sender's org

Every callback:

1. requires `msg.sender` to be the canonical Zone Messenger;
2. requires `sourcePortal` to be `sourceZoneId`'s Portal as the Zone factory records it, and a
   Factory-registered Portal;
3. reads `orgId = IZonePortal(sourcePortal).callbackSenderOrg()` and reverts `OrgNotRevealed`
   when it is 0. The sequencer commits the org to the withdrawal queue only when the sender uses the
   `requestWithdrawal(..., revealOrg)` overload with enforcement on; every other withdrawal, and any
   sender in org 0, reads 0. Callback data never carries an org.

The router keys every grant by `(zoneId, orgId)`, since org IDs are unique only within a Zone.

## Grants

The router has no owner. Each side of a route is granted by the party that already controls it.

| Grant           | Set by                             | Why that party                                                                                                                                                                                                                                                                                                                  | Key                                    |
| --------------- | ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------- |
| `setEarnGrant`  | The vault's `operator()`           | It already decides who may enter the vault (deposit pause, managed-assets limit). Earn ops return every output to the sender's own Zone account, so only the vault side needs to consent.                                                                                                                                       | `(vault, privateAsset, zoneId, orgId)` |
| `setSpendGrant` | The source Zone's Portal `admin()` | Spend sends value out of the Zone, so the Zone side must consent. The Portal admin appoints the ZoneIdentity registrar, which creates orgs and can replace their admins, so this adds no authority over an org it does not already have. A spender cannot consent for an org: `CardFactory` deploys a program for any provider. | `(zoneId, orgId, spender)`             |

An Earn grant also fixes the conversion: a zero pool and customer ID when the private asset is the
vault asset, otherwise a DirectPropAMM pool pairing the private asset with the vault asset at equal
decimals and the customer ID its trades carry, checked by `setEarnGrant`. The pool's owner must
still admit the router as a taker and recipient. Revoking a grant makes later callbacks for it
revert, so their withdrawals bounce to the sender's fallback recipient in the Zone.

## Ops

The router reads the first callback word as the op, as `ZoneRouter` does. Callback data is
`abi.encode`d and must end the call's calldata (`BadFlow` otherwise).

| Op        | Callback data | Input                               | Back to the Zone      |
| --------- | ------------- | ----------------------------------- | --------------------- |
| 0 Deposit | `EarnData`    | `privateAsset`                      | The vault's EarnShare |
| 1 Redeem  | `EarnData`    | The vault's EarnShare               | `privateAsset`        |
| 2 Spend   | `SpendData`   | Any token the source Portal enables | Unused input          |

`EarnData` is `SingleZoneEarnRouter`'s callback data with `vault` and `privateAsset` added after
`op`, 64 bytes more; it is not byte-compatible, so clients build it anew. Deposit and Redeem
require an enabled grant for `(vault, privateAsset, zoneId, orgId)` (`NoEarnGrant`) and the
withdrawn token to be the op's input (`WrongInputToken`), then run as `ZoneRouter` ops 0 and 1:
conversion only at the pool oracle's exact par price with measured 1:1 output, the caller's minimums,
and one encrypted deposit of the output to the source Portal.

Spend requires a grant for `(zoneId, orgId, spender)` (`NoSpendGrant`) and otherwise runs as
`ZoneRouter`'s Spend: `0 < maxInput <= amount`, a transfer of exactly `maxInput`, a call to
`IOrgSpender.spendFrom(zoneId, orgId, token, maxInput, spenderData)`, `0 < used <= maxInput`
measured from the router's balance, and the change returned under `maxDepositFee`.

Events keep `ZoneRouter`'s signatures (`EarnDeposit`, `EarnRedeem`, `Spent`), so indexers and Tempo
API decode them unchanged; none carries a `senderTag`, Zone account or org. The org is already
public on Tempo through the outbox's `WithdrawalSenderOrg` event, so one router address hides
nothing a router per org would show.

## Spenders

A spender implements [`IOrgSpender`](../../src/interfaces/zone/IOrgRouter.sol), binds the release
`IOrgRouter` address at deployment and accepts `spendFrom` only from it. It receives the Zone and
org, so a spender built for one org, such as a card program, can also refuse any other. The router
trusts a granted spender up to the callback's `maxInput`, as `ZoneRouter` trusts a listed one.
`CardSpender` and `SendSpender` move to this interface by binding the router instead of a
`ZoneRouterFactory`.

## Approvals and gas

With no route fixed at deployment, the router cannot set its standing approvals in a constructor.
It sets a standing maximum approval the first time an op needs one (a vault, a grant's pool, the
source Portal for a return token) and keeps it, since Tempo charges a new allowance slot on every
op otherwise; the counterparties are the same ones `ZoneRouter` approves, and each pulls only
inside a call the router makes. `warm(token, spender)` lets anyone pay that slot ahead of the first
callback, only for a pair some grant or Portal would approve. A grant write costs a new slot once;
each callback reads one grant slot.

## Deployment

One router per release, deployed through the CREATE2 deployer with the release salt, so its
address is fixed by its build. A Zone's org lists that one address as a `withdrawTo` target for
the tokens it withdraws to it, and as a `depositFrom` target for the tokens it returns, or the
returns bounce. A protected EarnShare's TIP-403 policy lists it once as a
[required member](../earn/modules/access.md#required-members) for every org its vault operator
grants.

Moving an org from a per-mode router: deploy the org router, grant the org's vault and spenders,
add the router to each token policy, move clients to the `revealOrg` withdrawal and `EarnData`,
then remove the old router from the policies. The old router keeps no balance, so nothing migrates,
and a late callback to it bounces once its policy entry is gone.

## Invariants

1. No owner, rescue or upgrade path. Only a vault's operator changes that vault's grants, and only a
   Zone's Portal admin changes that Zone's spend grants.
2. Callbacks accept only the canonical Messenger and the source Zone's Factory-registered Portal,
   and act only for a nonzero org that Portal reports for the running callback.
3. An op runs only under a grant for the sender's Zone and org.
4. Every successful callback returns its output through the source Portal, except what a granted
   spender uses, at most `maxInput`.
5. Conversion happens only through a grant's pool at the oracle's exact par price with measured
   1:1 output.
6. No balance a callback brings stays with the router, and its only allowances are standing
   maximums to Zone Portals, granted vaults and grants' pools.
7. The router never emits or stores `senderTag`.

## Accepted risks

- A vault operator can grant any org its vault; an issuer that lists the router in its policy
  trusts the operator's grants instead of a router address.
- A Portal admin can grant any org any spender. It can already replace the registrar and so take
  over any org.
- A plain withdrawal (no callback) to the router leaves funds there with no rescue: ZoneIdentity
  cannot mark a target callback-only.

## Open questions

- Whether spend grants should stop once the Portal abdicates `AccessPolicy`, as registrar powers do.
- Whether an org's own admin, rather than the Portal admin, should grant its spenders once orgs can
  bind an L1 account.
- Whether Earn grants need a per-org cap beside the vault's managed-assets limit.
