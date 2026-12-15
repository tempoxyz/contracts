# Shared Zone endpoints

An endpoint is one L1 withdrawal receiver for one integration. A route is one version of the
terms it will accept from one Portal and org. Another Zone or org adds configuration, not another
deployment. A new vault, issuer token, market or program still needs to exist.

This is a proposal, not a deployed replacement for [ZoneRouter](zone-router.md). It uses the
existing T15 callback and encrypted deposit. Direct deposits, cash-outs, fees and merchant refunds
do not pass through these contracts.

## What runs on L1

| Receiver                                                                      | Configure once per route                                              | One successful callback                                                                                        |
| ----------------------------------------------------------------------------- | --------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| [EarnEndpoint](../../src/zone/endpoints/EarnEndpoint.sol)                     | Vault, direction, optional DirectPropAMM pool and customer ID         | Deposit cash and return shares, or redeem shares and return cash. Conversion, if configured, must fill at par. |
| [BridgeCardEndpoint](../../src/spend/providers/bridge/BridgeCardEndpoint.sol) | Program, literal settlement account, payment token and optional vault | Pay via the existing program clone's TS handler. Return change in the input token.                             |
| [SwapEndpoint](../../src/zone/endpoints/SwapEndpoint.sol)                     | Token pair and exact-input market                                     | Pull the input and return the output now. Buy and sell are separate routes. No pending orders.                 |

Why three addresses? An org enables an L1 address per token and direction, not per operation.
An org can allow withdrawing shares to Earn for redemption without permitting the same withdrawal
to a card program. Within that address the org cannot filter by route ID. Its members rely on the
product operator to configure the right routes for their org, then choose the ID they sign. There
is no generic target or arbitrary call data.

## Enabling a route

1. The Portal admin enables the TIP-20s and, where enforced, admits the endpoint as a callback
   gateway. The org admin uses `setL1Target` for the input (withdraw to) and output (deposit from).
   An open direction does not require a target. The policy covers future members too.
2. The product operator registers an immutable [route](../../src/interfaces/zone/IZoneEndpoint.sol).
   Its ID commits to the chain, endpoint, terms, product binding and version. There is no setter
   or global pause. The operator can permanently retire individual IDs, including requests still
   in flight. Replacing any term needs a new ID and a new signed order.
3. Admit the actual token recipients and the pool taker separately. For cards, program governance
   must authorize the literal destination, clone, TS handler and any vault used. An org permission
   cannot replace these checks, account eligibility, or a wallet's authorization. Admit the
   recovery account for the output token and ensure someone can reconcile refunds to holders.

For example, for a vault with no conversion:

```solidity
Route memory r = Route(portal, org, asset, share, recovery, checker, cap);
bytes32 entry = earn.registerVault(r, vault, IPropAMMVenue(address(0)), 0, true, version);
// The inverse route has its own input cap and can outlive entry.
Route memory back = Route(portal, org, share, asset, recovery, checker, shareCap);
bytes32 exit = earn.registerVault(back, vault, IPropAMMVenue(address(0)), 0, false, version);
```

**Share only compatible return policies.** The destination org sees an endpoint and token, not the
originating route. All active routes returning that token to the same Portal through this endpoint
must agree on one checker (including zero). This keeps an unrestricted route from writing to a
checked deposit path. The checker must enforce the same recipient rule across those routes. To
rotate it, drain and disable the group first. Revisit all receiving orgs' deposit permissions before
opening that path to unrestricted returns. Products needing mutually independent authorities
on that same path need separate addresses.

## What the wallet signs

Approve the Outbox for input plus withdrawal fee. Request a callback to the selected endpoint
with a self fallback, `revealOrg = true` and `abi.encode(Order)` (544 bytes with the normal
encrypted payload). The [encoder](../../e2e/endpoints/interface.ts) uses the org-revealing overload;
an existing grant for the older selector or a different token does not cover it.

- The withdrawal fixes the input amount. The order fixes the route, unique reference, expiry,
  minimum **net** return, maximum deposit fee and encrypted recipient. Encrypt with the endpoint
  as the deposit sender. Use an opaque reference, not an account identifier.
- `quote` is the minimum vault-asset amount for Earn, exact payment for a card, or zero for a swap.
  For cards the input budget is `amount - minNet - feeCap`. Leave enough change for the fee and
  bounce reserve. Only an exact stablecoin payment on an open Portal can omit change
  (`minNet = feeCap = 0`).
- A share-funded TS payment settles in the vault asset. A converted route instead withdraws
  exactly, swaps at par and submits a **stablecoin** TS payment. It still checks vault admission.
  The endpoint is the payer observed by the clone, not the original account or a CardSpender.
  Confirm program acceptance of the payer, currency and reporting before changing paths.

For example, on a closed Portal a stablecoin withdrawal of 12 can pay 10 with a fee cap of 0.01
and a minimum net return of 1.99. The endpoint returns 2 gross. At a live fee of 0.008 the wallet
gets 1.992, provided that covers the bounce reserve. The saving cannot increase the payment.

## Delivery and trust

[ZoneEndpoint](../../src/zone/endpoints/ZoneEndpoint.sol) authenticates the Messenger, Factory
registration, current identity enforcement, nonzero disclosed org and input token. It consumes the
reference, grants exact allowances and checks balance changes. Only the Messenger is admitted at
rest; during the typed operation the receive policy accepts the route's payout tokens. An existing
balance cannot stand in for the output. The operator controls new routes and availability, not a
sweep or an update to an existing ID. Trust the approved dependencies and their administrators:
checking the engine, pair, oracle, handler and beacon does not attest to arbitrary proxy internals.

**Org is not identity.** L1 sees the org, order, amounts and timing, not which wallet or key signed.
It cannot tell who receives an encrypted deposit. A zero checker explicitly permits another
recipient, even in a different org that accepts this endpoint. For payer-only returns the checker
must construct the ciphertext, verify the signed Zone transaction, fallback and receipt, and call
`confirm(id, digestFor(keccak256(callback)))` on L1 before relay. Hash the complete ABI-encoded
`onWithdrawalReceived` call including the selector, not just the order. The endpoint hashes its
actual calldata and never extracts, emits or stores a sender identifier. The confirmation transaction
can be matched to that L1 callback. This trusted write is mandatory for cards. A late check bounces
the withdrawal, so card authorization timing must be validated separately. The [local checker](../../e2e/spend/bridge/src/endpoints.ts)
models an authorizer, not a live service. A key allowed to call the Outbox may still choose another
permitted destination.

**Failure has two stages.** A missing check, failed call, stale route or insufficient return reverts
the L1 operation; the Portal bounces the input to the Zone fallback. After the Portal accepts a
return, a later failed private credit instead refunds the output to the route's fixed L1 recovery
account. That account is public; use an org recovery wallet, not each holder's address. Track
the actual deposit hash through private credit or refund. Do not repeat the payment.
The same program reference cannot settle twice through this endpoint, even on another route.
Deduplication across endpoint deployments and the original integration remains the program's job.

Keep existing authorizations on their original path until reconciled. Retire entry independently
of redemption. A removed member cannot receive private deposits in org zero. They need an admitted,
eligible public exit; the local test withdraws shares to the holder's own L1 account and redeems
there. That path is public and depends on Portal and token permissions. Do not remove the old
exit until this works for the actual holders.

## Run locally

Use the [normal setup](../../CONTRIBUTING.md). The default tests keep the original T14 fixture.
The additional lane pins [two stock images](../../localnet/fixtures/t15-runtime.json) and checks
both running fork schedules. No Zone code or system contract changes are needed.

```sh
# For one walkthrough: same endpoint, second Portal, deposit and redeem.
LOCALNET_T15=1 pnpm e2e:local -- --variant erc4626 --case zone-endpoint-shared
# All existing cases plus the endpoint-specific ones:
for engine in erc4626 propamm veda upshift; do
  LOCALNET_T15=1 pnpm e2e:local -- --variant "$engine" --all
done
# Use the Bridge T15 job’s toolchain for its fork-aware preflight.
LOCALNET_T15=1 pnpm e2e:bridge -- --earn
```

The [Bridge CI matrix](../../.github/workflows/spend.yml) pins the T15 preflight toolchain separately.
The [Zone cases](../../e2e/modules/zone/endpoints.ts) use a funded inventory market and test tokens,
not a broker or proof of issuer approval. The [card matrix](../spend/bridge/matrix.md) uses the
same scenarios for the original rails and the endpoints. Its vendored Portal predates T15, so the
[rail](../../test/spend/bridge/rails/EndpointRail.sol) supplies the two missing org reads.
The Docker tests submit actual signed Zone transactions and check settlement and receipt evidence.
Public card spends, Rain, and sends through SendSpender stay on their existing integrations.
