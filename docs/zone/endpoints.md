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

Why separate addresses? An org enables an L1 address per token and direction, not per operation.
An org can allow withdrawing shares to Earn for redemption without permitting the same withdrawal
to a card program. Within that address the org cannot filter by route ID. Its members rely on the
product operator to configure the right routes for their org, then choose the ID they sign. There
is no generic target or arbitrary call data.

Swaps are not part of this proposal. A venue that settles later needs its own design.

## Enabling a route

1. The Portal admin enables the TIP-20s and, where enforced, admits the endpoint as a callback
   gateway. The org admin uses `setL1Target` for the input (withdraw to) and output (deposit from).
   An open direction does not require a target. The policy covers future members too.
2. The product operator registers an immutable [route](../../src/interfaces/zone/IZoneEndpoint.sol).
   Its ID commits to the chain, endpoint, terms, product binding and version. There is no route
   setter or global pause. The operator can permanently retire individual IDs, including requests
   still in flight. Replacing any term needs a new ID and a new signed instruction.
3. Admit the actual token recipients and the pool taker separately. For cards, program governance
   must authorize the literal destination, clone, TS handler and any vault used. An org permission
   cannot replace these checks, account eligibility, or a wallet's authorization. Admit the
   recovery account for the output token and ensure someone can reconcile refunds to holders.
   A pool customer ID belongs to the first Portal and org that register it on an endpoint. Org
   numbers are local to a Zone, so the same number on another Portal is another org and needs its
   own customer ID. One org cannot use up another's pool credit. `CustomerBound` records each binding.
   Use a literal L1 recipient, not a TIP-1022 alias, TIP-1094 deposit address or system contract.
   Verify current Portal admission, token eligibility and the ability to claim each output token.

For example, for a vault with no conversion:

```solidity
Route memory r = Route(portal, org, asset, share, recovery, cap);
bytes32 entry = earn.registerVault(r, vault, IPropAMMVenue(address(0)), 0, true, version);
// The inverse route has its own input cap and can outlive entry.
Route memory back = Route(portal, org, share, asset, recovery, shareCap);
bytes32 exit = earn.registerVault(back, vault, IPropAMMVenue(address(0)), 0, false, version);
```

The operator role moves in two steps (`transferOperator`, then
`acceptOperator`); deploy with a multisig or transfer to one before registering production routes.
Disabling the last route does not erase a receiving org's deposit permissions.

## What the wallet signs

Approve the Outbox for input plus withdrawal fee. Request a callback to the selected endpoint
with a self fallback, `revealOrg = true` and `abi.encode(instruction)` (544 bytes with the normal
encrypted payload). The [encoder](../../e2e/endpoints/interface.ts) uses the org-revealing
overload; an existing grant for the older selector or a different token does not cover it.

- The withdrawal fixes the input amount. The instruction fixes the route, unique reference,
  expiry, minimum **net** return, maximum deposit fee, card payment and encrypted recipient.
  Encrypt for the holder's own account with the endpoint as the deposit sender. Use an opaque,
  unpredictable reference, not an account identifier: anyone in the route's org who knows a
  reference can consume it first.
- Every callback returns something to the source Zone, so `minNet` is always positive and must
  cover the bounce reserve.
- For Earn, subtract the current deposit fee from the gross preview **before** applying slippage.
  Reject an impossible instruction before withdrawal; never lower a signed minimum. Conversion is
  exactly at par, so a redemption's vault-asset floor is `minNet` plus the fee. `payment` is zero.
- For cards, `payment` is the exact amount the program pays. The input budget is
  `amount - minNet - feeCap`; the rest comes back as change.
- A share-funded TS payment settles in the vault asset. A converted route instead withdraws
  exactly, converts at par and submits a **stablecoin** TS payment. It still checks vault admission.
  The endpoint is the payer observed by the clone, not the original account or a CardSpender.
  Confirm program acceptance of the payer, currency and reporting before changing paths.

For example, on a closed Portal a stablecoin withdrawal of 12 can pay 10 with a fee cap of 0.01
and a minimum net return of 1.99. The endpoint returns 2 gross. At a live fee of 0.008 the wallet
gets 1.992, provided that covers the bounce reserve. The saving cannot increase the payment.

## Delivery and trust

[ZoneEndpoint](../../src/zone/endpoints/ZoneEndpoint.sol) authenticates the Messenger, Factory
registration, current identity enforcement, nonzero disclosed org and input token. It consumes the
reference, grants exact allowances and checks balance changes. Only the Messenger is admitted at
rest; the receive policy opens only while the product runs, and exact balance checks decide what
counts. An existing balance cannot stand in for the output. The operator controls new routes and availability, not a
sweep or an update to an existing ID. Trust the approved dependencies and their administrators:
checking the engine, pair, oracle, handler and beacon does not attest to arbitrary proxy internals.
Vault, pool, clone and Portal calls still use exact pulls. Approve those implementations and their
upgrade governance for the entire shared address, not just for the org requesting a route.

**Accepted risk: the return recipient is not authenticated.** L1 sees the org, instruction,
amounts and timing, not which wallet signed, and it cannot read the encrypted recipient. T15 checks
a return deposit from the endpoint to the recipient's org, never against the withdrawing org. So a
member can direct a return to any account whose org accepts deposits from this endpoint, bypassing
their own org's outbound rules. It moves only that member's own funds. `ZoneRouter` and
`SingleZoneEarnRouter` have the same property. Limit a shared endpoint to orgs that accept this, or
to Portals where every org that accepts the endpoint may receive from every other. The reference
makes an instruction single use.

**TIP-1167 switch.** TIP-1167 adds `ZonePortal.returnToZone(token, amount)`, which credits the
fallback recipient of the withdrawal being delivered, and requires a callback withdrawal to name
its sender as that recipient. Once a Portal has it, the operator calls `activateReturns(portal)` on
each endpoint, after withdrawals requested before the fork have drained: a return to one of those
credits whatever fallback recipient it named. It probes `returnToZone` outside a callback and sets
`returnsActive(portal)` only if the Portal rejects it with `NoActiveCallback`, so it cannot be set
on a Portal without the function. The switch is per Portal and endpoint and cannot be undone. From then on, returns and card change on that Portal go through
`returnToZone`: they credit the withdrawer, and the encrypted recipient, key index and recovery
account are ignored. A failed credit stays in the Zone's refund registry. Until then nothing
changes, and if TIP-1167 ships with a different interface the switch never sets. Wallets and card
keys should already set `zoneFallbackRecipient` to the sender so the switch needs no client change.

## Deployment

[DeployEndpointsScript](../../script/zone/deploy/DeployEndpoints.s.sol) deploys one `EarnEndpoint` and,
given Bridge's spender factory, one `BridgeCardEndpoint`. It registers the first routes as the deployer,
checks each stored route against its input, nominates the operator and writes the addresses and route
IDs to `.latestOutputs` of the output file. Encode its typed input with `deployEndpointsScriptAbi`
from `@tempoxyz/contracts`:

```sh
CALLDATA=0x... # encodeFunctionData({ abi: deployEndpointsScriptAbi, functionName: 'run', args: [input] })
DEPLOYER_PRIVATE_KEY=... forge script script/zone/deploy/DeployEndpoints.s.sol:DeployEndpointsScript \
  --sig "$CALLDATA" --rpc-url "$TEMPO_RPC_URL" --broadcast
```

Then, in order:

1. **Operator.** The multisig calls `acceptOperator()` on each endpoint. Read back `operator()` and
   `pendingOperator() == 0`. Later routes are registered by the multisig.
2. **Zone.** The Portal administrator admits each endpoint as a callback gateway. Each org admin sets
   the endpoints as L1 targets for the route's tokens, and allows deposits from the endpoints.
3. **Card program.** Bridge admits the card endpoint as the program's payer.
4. **Check.** Run one small Earn deposit, redemption and card payment per route, and reconcile each
   by `Settled` as in [Settlement and cutover](#settlement-and-cutover).
5. **T16.** Once the Portal runs T16 and withdrawals requested before the fork have settled, the
   multisig calls `activateReturns(portal)` on each endpoint for each Portal. Read back
   `returnsActive(portal)`.

## Settlement and cutover

- **Funding permissions.** T15 key scopes do not bind Outbox arguments. For unattended card
  funding use an isolated account and org: closed outbound policy, only the checked card target
  for each funding token, no outbound edges (including to the same org) or alternate fallback.
  Verify all reachable targets and grants, not just the card route. If ordinary sends or unrestricted
  Earn must coexist on that account, use holder authorization instead. Revoke and read back keys
  before expanding permissions or removing membership. Org zero is not a spending restriction.
- **One path per authorization.** Persist the program, reference, route, amount and payer before
  submission. Drain pending authorizations, callbacks and refunds on their original path. Verify
  the new payer, program admission and return path. Remove old card targets before
  enabling the new one; a router retained for sends should list only the send integration.
  A program reference is unique within this endpoint, not across deployments or legacy callers.
  Roll back by stopping new submissions and reconciling first, never by resubmitting elsewhere.
- **Execution.** A Zone receipt does not prove payment. Reconcile the withdrawal by Portal and sender tag. Within its log interval match
  `Settled` (input and change), the clone's execution, currency, amount, reference, destination
  and actual payer. Do not promise rapid approval before settlement
  without an accepted policy for late or failed settlement. An unknown result stays pending.
- **Credit and recovery.** A failed callback bounces the input to its Zone fallback. Verify the
  bounce before retrying. After a successful callback, follow the output deposit hash to private
  credit or public recovery; never repeat the payment on a failed credit. Every settlement emits
  `Settled` with the route ID, reference and deposit hash; the route gives the recovery account.
  A reference is single use per route for Earn and per program for cards, across its routes,
  versions and Portals. Query `isSettled(route, ref)` and key on the route ID too. Keep a per-holder
  ledger keyed by the source request and deposit hash, not amount or recovery address. A parked refund
  is not delivered: reconcile any partial claims against the wallet's token-wide balance.
- **Exit.** Keep redemption and an admitted, eligible public exit until balances and pending
  credits are reconciled. The local exit case withdraws shares to the holder and redeems there;
  that path is public and depends on Portal and token permissions.

## Run locally

Use the [normal setup](../../CONTRIBUTING.md). The default tests keep the original T14 fixture.
The additional lane pins [two stock images](../../localnet/fixtures/t15-runtime.json) and checks
both running fork schedules. No Zone code or system contract changes are needed.

```sh
# Second Portal, nonzero fees, two holders, private credit, parked refund, claim and redemption.
LOCALNET_T15=1 pnpm e2e:local -- --variant erc4626 --case zone-endpoint-shared
# All existing cases plus the endpoint-specific ones:
for engine in erc4626 propamm veda upshift; do
  LOCALNET_T15=1 pnpm e2e:local -- --variant "$engine" --all
done
# Use the Bridge T15 job’s toolchain for its fork-aware preflight.
LOCALNET_T15=1 pnpm e2e:bridge -- --earn
```

The [Bridge CI matrix](../../.github/workflows/spend.yml) pins the T15 preflight toolchain separately.
The [Zone cases](../../e2e/modules/zone/endpoints.ts) use test tokens, not proof of issuer approval.
The [card matrix](../spend/bridge/matrix.md) uses the same scenarios for the original rails and the
endpoints. Its vendored Portal predates T15, so the
[rail](../../test/spend/bridge/rails/EndpointRail.sol) supplies the two missing org reads and uses the
vendored verifier at a test address. Running it with T15 precompiles does not test native Zone policy.
The Docker tests use signed Zone transactions and the actual Portal, Outbox and org settings.
Public card spends, Rain, and sends through SendSpender stay on their existing integrations.
