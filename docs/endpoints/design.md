# Shared Zone endpoints

An endpoint is one L1 withdrawal receiver for one integration. A route is one set of the
terms it will accept from one Portal and org. Another Zone or org adds configuration, not another
deployment. A new vault, issuer token, market or program still needs to exist.

This is a proposal, not a deployed replacement for [ZoneRouter](../zone/zone-router.md). It uses the
existing T15 callback and encrypted deposit. Direct deposits, cash-outs, fees and merchant refunds
do not pass through these contracts. The [threat model](../threat-models/zone-endpoints.md) records
the actors, invariants and accepted risks.

## What runs on L1

| Receiver                                                         | Configure once per route                                                             | One successful callback                                                                                        |
| ---------------------------------------------------------------- | ------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------- |
| [EarnEndpoint](../../src/endpoints/EarnEndpoint.sol)             | Vault and optional DirectPropAMM pool                                                | Deposit cash and return shares, or redeem shares and return cash. Conversion, if configured, must fill at par. |
| [BridgeCardEndpoint](../../src/endpoints/BridgeCardEndpoint.sol) | Program, literal settlement account, optional vault and, with a vault, optional pool | Pay via the existing program clone's TS handler. Return change in the input token.                             |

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
2. The product operator registers an immutable [route](../../src/interfaces/endpoints/IZoneEndpoint.sol)
   with `register(route, terms)`, the same call on every endpoint. `terms` is the endpoint's
   terms struct, abi-encoded exactly: `EarnTerms(vault, pool)` for Earn, and
   `CardTerms(program, destination, vault, pool)` for cards. The ID is
   `keccak256(abi.encode(chainid, endpoint, route, keccak256(terms)))`, so an SDK can compute it
   before registration, and `terms(id)` reads the terms back. The vault's engine, the pool's oracle, and Bridge's TS
   handler and clone implementation are not terms: each callback uses the current ones
   ([Upgrading a dependency](#upgrading-a-dependency)). There is no route setter or global pause. The
   operator can `unregister` an individual ID, which stops it at once, including requests still in flight.
   Registering the same terms again restores the same ID, and its used references stay used. Replacing any
   term needs a new ID and a new signed instruction. Registration refuses a route that could not settle now: a
   redemption route needs an engine that redeems at once (`IEarnEngineRedeem`), and a share-funded card
   route one that withdraws an exact amount (`IEarnEngineExactWithdraw`). It also refuses program ID zero,
   and a TS handler whose `FACTORY()` is another factory.
3. Admit the actual token recipients and the pool taker separately. For cards, program governance
   must authorize the literal destination, clone, TS handler and any vault used. An org permission
   cannot replace these checks, account eligibility, or a wallet's authorization. Admit the
   recovery account for the output token and ensure someone can reconcile refunds to holders.
   Registration refuses a recovery or settlement account that is not a literal L1 recipient: a
   Portal, a TIP-1022 alias, a TIP-1094 deposit address, a system contract, the endpoint, the
   Messenger or any address under the reserved TIP-20 prefix. It cannot tell whether an account is
   able to claim, so do not use a vault, engine, program clone or the other endpoint for recovery.
   Verify current Portal admission, token eligibility and the ability to claim each output token.
   [Deployment](#deployment) names each call and its readback.

The contracts derive the rest. An Earn route whose output is the vault's share deposits, and one whose input
is the share redeems. A card route's payment token follows from how it is funded:

| Vault | Pool | The program is paid in                                     |
| ----- | ---- | ---------------------------------------------------------- |
| None  | None | The input token                                            |
| Set   | None | The vault asset, from an exact withdrawal of shares        |
| Set   | Set  | The pool's other token, after converting that asset at par |

A pool keeps rounding credit per taker and customer ID. The endpoint is the taker for every org and passes
the route ID as the customer ID, so no two orgs share a credit. A conversion at par leaves none.

For example, for a vault with no conversion:

```solidity
bytes memory terms = abi.encode(EarnTerms(address(vault), address(0)));
Route memory r = Route(portal, org, asset, share, recovery);
bytes32 entry = earn.register(r, terms);
// The inverse route is separate and can outlive entry.
Route memory back = Route(portal, org, share, asset, recovery);
bytes32 exit = earn.register(back, terms);
```

`position(id)` and `program(id)` show what the terms resolved to at registration: the vault's asset and the
direction for Earn, and the payment token for cards.

The operator is a multisig from construction and registers every route. Its role moves in two steps:
`transferOperator`, then `acceptOperator` by the nominee. The operator cancels a handover by nominating
itself, which leaves no nominee. Unregistering the last route does not erase a receiving org's deposit
permissions.

## What the wallet signs

Approve the Outbox for input plus withdrawal fee. Request a callback to the selected endpoint
with a self fallback, `revealOrg = true` and `abi.encode(instruction)` (544 bytes with the normal
encrypted payload). The [encoder](../../e2e/endpoints/interface.ts) uses the org-revealing
overload; an existing grant for the older selector or a different token does not cover it.

- The withdrawal fixes the input amount. The instruction fixes the route, unique reference,
  expiry, minimum **net** return, maximum deposit fee, card payment and encrypted recipient.
  Encrypt for the holder's own account with the endpoint as the deposit sender. Use an opaque,
  unpredictable reference, not an account identifier: anyone who can use its
  [scope](#references) and knows it can consume it first.
- Every callback returns something to the source Zone, so `minNet` is always positive and must
  cover the bounce reserve, `ceil(bouncebackGas * basefee / 1e12)` at the delivery block. Do not quote
  it by calling `calculateBouncebackFee()`: an `eth_call` runs with a zero base fee and returns 0.
  Compute it from `bouncebackGas()` and the latest block's base fee, with room for that fee to rise, as
  `bounceReserve` in the encoder's file does.
- For Earn, subtract the current deposit fee from the gross preview **before** applying slippage.
  Reject an impossible instruction before withdrawal; never lower a signed minimum. Conversion is
  exactly at par, so a redemption's vault-asset floor is `minNet` plus the fee. `payment` is zero.
- For cards, `payment` is the exact amount the program pays. The input budget is
  `amount - minNet - feeCap`; the rest comes back as change.
- A share-funded payment uses at most the shares the vault quotes for it, and reverts if it changes
  the endpoint's balance of the payment token.
- A share-funded TS payment settles in the vault asset. A converted route instead withdraws
  exactly, converts at par and submits a **stablecoin** TS payment. It still checks vault admission.
  The endpoint is the payer observed by the clone, not the original account or a CardSpender.
  Confirm program acceptance of the payer, currency and reporting before changing paths.
- A Portal can limit how fast each token leaves it (TIP-1150). A callback bounces when its amount is
  above the `available` that `withdrawalLimit(token)` returns, unless `maxAmount` is zero, which means
  no limit. It also bounces, whatever its amount, while `queuedWithdrawals(token)` returns a `head`
  below its `tail`: any org's queued withdrawal of that token blocks every callback for it. **Card
  services read both for the input token before approving a card.** The answer can change before
  delivery, so an approved payment can still bounce.

The Portal's deposit fee is 100,000 gas times its whole-number `zoneGasRate`, so for a six-decimal
token it is a multiple of 0.1. For example, a stablecoin withdrawal of 12 can pay 10 with a fee cap of
0.1 and a minimum net return of 1.9. The endpoint returns 2 gross. At a live fee of 0.1 the wallet gets
1.9, and at a fee of zero it gets 2, provided that covers the bounce reserve. The saving cannot
increase the payment. A fee cap below 0.1 settles only while the Portal charges nothing.

### References

A reference is single use within its scope:

- **Earn:** the route. Only members of the route's org can consume it.
- **Cards:** the whole program. Every route to a program shares its references, across orgs, Portals,
  registrations and funding modes, so a member of any org with a route to it can consume one.

A callback that reverts leaves its reference unused but publishes it in the L1 calldata. Another org
on the program can then settle its own one-unit payment with it, and a retry under that reference
bounces with `AlreadySettled`. No funds are lost, but the approved payment cannot settle under it.
**Use a fresh reference after every bounce**, and record both against the same card authorization.

`isSettled(route, ref)` reads the scope, so for a card it is true for every route to the program,
including one that never paid. Never treat it alone as proof of payment. Prove a payment from the
endpoint's `Settled` with the expected route ID and reference, together with the clone's
`TempoSpendExecuted` in the same transaction ([Execution](#settlement-and-cutover)).

### Callback gas

Request `gasLimit` for the flow. A callback that runs out of gas bounces after the card was approved,
and the withdrawal fee is charged on the gas requested. Gas used by a repeat callback on
[seeded](#after-the-script) endpoints in the T15 benchmark
([EndpointTip20Gas](../../test/spend/gas/EndpointTip20Gas.t.sol)), and a limit with margin:

| Flow                       | Used  | Request | Fit in a 10M batch |
| -------------------------- | ----- | ------- | ------------------ |
| Card, stablecoin           | 0.47M | 1.0M    | 3                  |
| Card, from Earn            | 0.85M | 1.4M    | 3                  |
| Card, from Earn converted  | 0.68M | 1.2M    | 3                  |
| Earn deposit, converted    | 0.84M | 1.4M    | 3                  |
| Earn redemption, converted | 0.58M | 1.1M    | 3                  |

The last column follows the [batch packing](../spend/bridge/design.md#callback-gas) of the Zone
sequencer: 0.5M per transaction, then 1.75M plus the requested gas per callback. Above 3M only one
callback fits, so requesting the outbox's maximum delays every withdrawal behind it. Without
conversion both Earn flows use about 0.08M less.

Each request leaves room for a deposit-queue checkpoint (TIP-1171) and for one balance slot created
again. The Portal writes a checkpoint every 230 entries, so any return can be the one that pays for it:
about 260k when the Portal has no storage credits. A slot costs about 250k: a settlement account that
holds none of the payment token, or an endpoint whose seed a dependency took. The first entry after the Portal upgrade that adds checkpoints creates up to three slots, which these
limits do not cover, so make that entry an ordinary deposit, not an endpoint callback.

A seeded callback keeps its balance slots and its standing allowance units, and creates only its
reference slot (about 250k), so these figures stay about 0.3M above a
[prepared router's](../spend/bridge/deploy.md#6-prepare-the-program-for-low-callback-gas). An
unseeded endpoint creates each balance slot it empties again on every callback, about 250k each:
roughly 0.5M more for a converted Earn flow. Vault and pool gas varies by venue: measure each route on its own vault before
launch, and again after an upgrade.

Seeding creates no allowance. The first callback that approves a new token and spender pair creates
that pair's standing unit, about 250k each, and every callback approves its output to the Portal. A
first converted card payment can create four (share to vault, asset to pool, token to clone, output to
Portal) and a first converted Earn flow three. **Request 1.0M more for the first callback on each new
route**, for example the small test payment, then use the limits above.

## Delivery and trust

[ZoneEndpoint](../../src/endpoints/ZoneEndpoint.sol) authenticates the Messenger, Factory
registration, current identity enforcement, nonzero disclosed org and input token. It consumes the
reference, approves the amount quoted plus one standing unit, cuts any remainder back to that unit and
checks balance changes. Only the Messenger is admitted at rest, apart from a one-unit `seed` of a token
the endpoint holds none of; the receive policy opens only while the product runs, and exact balance
checks decide what counts. An existing balance cannot stand in for the output. The operator
controls new routes and availability, not a sweep or an update to an existing ID. Trust the approved
dependencies and their administrators, who can replace an engine, oracle, handler or implementation under
a live route. Each callback checks exact balances in the route's tokens, the program's clone and its
authorizations, not the code behind them or the vault's and pool's own reports. Vault, pool, clone and Portal calls can pull only what was
approved. Outside its own call a dependency can take only its standing unit: a seed, or a unit in
flight, which fails that callback's balance checks. Approve those implementations and their upgrade governance for the entire shared address,
not just for the org requesting a route.

**Accepted risk: the return recipient is not authenticated.** L1 sees the org, instruction,
amounts and timing, not which wallet or key signed, and it cannot read the encrypted recipient. T15
checks a return deposit from the endpoint to the recipient's org, never against the withdrawing org.
So until returns are activated, whoever signs the withdrawal can direct its return to any account on
that Zone whose org accepts deposits of the token from this endpoint, bypassing the withdrawing org's
outbound rules:

- **A member signs.** Only that member's own funds move.
- **A delegated card key signs.** The holder's funds move. A card instruction needs only a one-unit
  `payment` and a one-unit `minNet`, so a misused key can withdraw up to its limit, pay one unit to
  the settlement account and send the rest, as change, to another account. Every org with a card
  route on the Portal accepts deposits from the card endpoint, because its own change needs them. A
  closed outbound policy, a single allowed target and no edges do not prevent this. Only the key's own
  limit and expiry bound it ([how far a limit reaches](../threat-models/card-spend.md#accepted-risks)).

`ZoneRouter` and `SingleZoneEarnRouter` have the same property. Limit a shared endpoint to orgs that
accept this, or to Portals where every org that accepts the endpoint may receive from every other.
Give a card key the smallest limit and shortest expiry the program allows. The reference makes an
instruction single use, but does not constrain its recipient. [Activating returns](#activating-returns)
removes the choice of recipient on that Portal.

**TIP-1167 switch.** TIP-1167 adds `ZonePortal.returnToZone(token, amount)`, which credits the
fallback recipient of the withdrawal being delivered, and requires a callback withdrawal to name
its sender as that recipient. The operator turns it on with `activateReturns(portal)`, which probes
`returnToZone` outside a callback and sets `returnsActive(portal)` only if the Portal rejects it with
`NoActiveCallback`, so it cannot be set on a Portal without the function. The switch is per Portal and
endpoint and cannot be undone. From then on, returns and card change on that Portal go through
`returnToZone`: they credit the withdrawer, and the encrypted recipient, key index and recovery
account are ignored. A failed credit stays in the Zone's refund registry for the withdrawer. Until
then nothing changes, and if TIP-1167 ships with a different interface the switch never sets. Wallets
and card keys should already set `zoneFallbackRecipient` to the sender so the switch needs no client
change.

## Deployment

On a hosted network the [Deploy workflow](../deployment/deployment.md#deploying-the-hosted-stack-from-ci)
creates one `EarnEndpoint` and one `BridgeCardEndpoint` at their
[release](../deployment/deployment.md#releases) addresses, once the network's operator is declared in
`zoneEndpointOperators` ([`releases.ts`](../../deployments/core/releases.ts)). The card endpoint also needs
the network's `bridgeSpenderFactories` entry. The operator multisig is the constructor operator of both,
so the deployer never holds the role, and the workflow registers no route. That takes three steps, after
the [prerequisites](#before-the-script): [`plan`](#plan-the-routes) outputs the calldata, the multisig
submits it, and [`verify`](#after-the-script) checks the chain. `plan`, `verify` and `run`, which
[deploys another pair](#deploy-another-pair), are the entry points of
[DeployEndpointsScript](../../script/endpoints/DeployEndpoints.s.sol).

The operator is part of a release address. Changing the declaration, or an endpoint's build, releases a new
endpoint without routes, and the old one keeps its own. So after a [handover](#enabling-a-route), change the
declaration only together with a new build.

### Before the script

Registration, which the script tries and the multisig repeats, refuses a card route unless the last
three items below are true. A route registers without the others and its callbacks bounce.
[`plan`](#plan-the-routes) reads back identity, the tokens and every [admission](#admissions) except the
org's targets, and reverts with `NotReady(endpoint, id, item, subject)` on the first one missing. **Read
the rest back yourself.**

| Item                                       | Call, and who makes it                                                                                                                                                   | Readback                                                                                                                                                                          |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The chain runs T15                         | None                                                                                                                                                                     | `tempo_forkSchedule` reports T15 or later as `active`                                                                                                                             |
| The tested runtime is the live one, on T15 | Run [Zones Compatibility](../../.github/workflows/zones-compatibility.yml) on `main`                                                                                     | Its `T15 runtime pins` job compares this network and passes; a "nothing to compare" notice is not a pass                                                                          |
| The same, on a later fork                  | Re-pin both [images](#run-locally) to that network's release, and move the lane's fork check with them. The T15 job no longer applies                                    | The endpoint E2E lane passes on the new pins. The small flows of [Try each route](#after-the-script) are the live evidence                                                        |
| Identity is enforced                       | Portal admin: `setIdentityConfig(registrar, true)`                                                                                                                       | `portal.isIdentityEnforced()`                                                                                                                                                     |
| The org exists, with its members           | Registrar: `createOrg(admin)`. Org admin: `addMembers(org, accounts)`                                                                                                    | `OrgCreated` gives the ID for the route; `orgOf(account)` for each holder                                                                                                         |
| Input and output tokens are enabled        | Portal admin: `enableToken(token)`                                                                                                                                       | `isTokenEnabled(token)` and `areDepositsActive(token)`                                                                                                                            |
| Outflow limits are agreed (TIP-1150)       | Portal admin: says whether it uses `setWithdrawalLimit(token, maxAmount, period)`. Wallets and card services: with a limit, keep each withdrawal at or below `maxAmount` | For each input token, `withdrawalLimit(token)` returns `(maxAmount, period, available)`, all zero without a limit, and `queuedWithdrawals(token)` returns equal `head` and `tail` |
| TS runs for the program                    | Bridge admin: `setSpenderHandler("TS", handler)`. Governance, while TS is gated: `updateSpenderHandlerAllowlist("TS", spenderId, true)`                                  | `factory.getSpenderHandlerWithCheckedPermissions("TS", clone)` returns the handler, whose `FACTORY()` is the factory; `paused()` is false                                         |
| Settlement account is authorized           | Bridge governance: `updateSpenderDestination(spenderId, destination, true)`                                                                                              | `factory.isAuthorizedDestination(spenderId, destination)`                                                                                                                         |
| Vault is allowed, for share funding        | Bridge governance: `governorCall(spenderId, "TS" "UV" 0x01 vault)`                                                                                                       | `clone.publicGetCall("TS" "GV" vault)` decodes to true. The engine must support exact withdrawals                                                                                 |

The Bridge calls are those of steps [1](../spend/bridge/deploy.md#1-deploy-the-handler-once) and
[3](../spend/bridge/deploy.md#3-turn-it-on-for-a-program) of its deployment, which write their calldata.

#### Admissions

Grant each endpoint, and each recovery account, only what its Zone and tokens require. None of these
depends on a registered route, so grant them before `plan`. An address holds one Portal role at a time
(2 is `Account`, 3 is `CallbackGateway`), so clear the other first. A Zone with both modes off, as a
shared Zone normally runs, needs neither role.

| Item                                                          | Call, and who makes it                                                                                                                                              | Readback                                                                                             |
| ------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| Gateway role, if `isGatewayOpen()` is false                   | Portal admin: `setGateway(endpoint, true)`                                                                                                                          | `hasRole(endpoint, 3)`                                                                               |
| Account role, if the gateway is open and `isAccessEnforced()` | Portal admin: `setAllowedAccount(endpoint, true)`                                                                                                                   | `hasRole(endpoint, 2)`                                                                               |
| Recovery account, if `isAccessEnforced()`                     | Portal admin: `setAllowedAccount(recovery, true)`. The Portal refuses every return without it                                                                       | `hasRole(recovery, 2)`                                                                               |
| Org targets                                                   | Org admin: `setL1Target(org, endpoint, tokens, depositFrom, withdrawTo)`, with `withdrawTo` for the input and `depositFrom` for the output                          | `l1Target(org, endpoint, token)` on the Zone, as the org admin or a reader. `plan` cannot read it    |
| Pool admission, for a converted route                         | Pool owner: `setTakerAllowed(endpoint, true)` and `setRecipientAllowed(endpoint, true)`                                                                             | `takerAllowed(endpoint)`, `recipientAllowed(endpoint)`, `resolveRecipient(endpoint)` is the endpoint |
| EarnShare eligibility, under a whitelist                      | Policy admin: `modifyPolicyWhitelist(policyId, account, true)` for the endpoint, recovery account, vault, Portal, Messenger and, for a share-funded card, the clone | `isAuthorized(policyId, account)` with `policyId = share.transferPolicyId()`                         |
| Fee recipient, if the Portal charges fees                     | The same, for `portal.admin()`: the Portal pays it the deposit fee in the output token                                                                              | `isAuthorized(policyId, admin)` for each output token                                                |

Check every other token's transfer policy the same way: the settlement account must be able to
receive the payment token, and the pool both sides of a conversion. `plan` does not.

### Plan the routes

Encode the typed input with `deployEndpointsScriptAbi` from `@tempoxyz/contracts/abis`: the endpoints'
operator and spender factory, and the first routes. `plan` takes it with the network's `zoneEarnEndpoint` and
`zoneCardEndpoint` from the release registry (zero without a card endpoint) and does not use its
`outputPath`. It tries each registration as the operator against the live state, sends nothing and needs no
key. Use Forge 1.10.1, which CI uses for T15: the version this repository pins cannot select `tempo:T15`.
Set `FOUNDRY_HARDFORK` to the chain's active fork.

```sh
export FOUNDRY_PROFILE=deploy FOUNDRY_HARDFORK=tempo:T15
CALLDATA=0x... # encodeFunctionData({ abi: deployEndpointsScriptAbi, functionName: 'plan', args: [input, earn, cards] })
forge script script/endpoints/DeployEndpoints.s.sol:DeployEndpointsScript \
  --sig "$CALLDATA" --network tempo --rpc-url "$TEMPO_RPC_URL"
```

It returns `out`, the endpoints and the route IDs in input order, which `verify` takes, and `pending`, the
multisig's calldata for each endpoint. Keep both, then go to [After the script](#after-the-script).

### Deploy another pair

`run` deploys a new pair away from the release addresses and plans its routes in the same step. Use it
on a local chain or for a [canary](#activating-returns), not for the pair the workflow releases. Only a
deployer that is also the operator, as on a local chain, registers the routes directly. Its
`outputPath` must be in an existing directory that `foundry.toml` lets scripts write, such as
`reports/`. Dry-run without `--broadcast` first, which writes no file.

```sh
CALLDATA=0x... # encodeFunctionData({ abi: deployEndpointsScriptAbi, functionName: 'run', args: [input] })
DEPLOYER_PRIVATE_KEY=... forge script script/endpoints/DeployEndpoints.s.sol:DeployEndpointsScript \
  --sig "$CALLDATA" --network tempo --rpc-url "$TEMPO_RPC_URL" --broadcast --slow
```

`.latestOutputs` then holds `zoneEarnEndpoint`, `zoneCardEndpoint`, the route IDs in input order
(`zoneEarnEndpointRoutes`, `zoneCardEndpointRoutes`) and the multisig's calldata
(`zoneEarnEndpointRegistrations`, `zoneCardEndpointRegistrations`). Card keys are absent without a card
endpoint, and registration keys when no call is left to submit.

The script writes this file before anything confirms, so **keep a copy of it before you run anything
else**. The source of truth for the addresses is Forge's broadcast record, at the path it prints after
`Transactions saved to`: `broadcast/DeployEndpoints.s.sol/<chain>/<selector>-latest.json`, named after
`run`'s selector. Before the multisig gets any calldata, check that:

- both receipts have status 1;
- the endpoints in the output file are the ones Forge prints under `Deployed contracts`, and
  `eth_getCode` returns code at each;
- both are [source-verified](../deployment/deployment.md#releases). An address and its `operator()` do not
  prove which code runs there.

If the broadcast does not finish, do not repeat the command as it is. Forge refuses it, but only after
the script has overwritten the output file with addresses that may never exist. What to do depends on
the transaction that stopped it:

- **Not sent, or not confirmed.** Repeat the command with `--resume` in place of `--broadcast`, not
  beside it. That finishes the recorded transactions and leaves the output file alone. With both flags
  the script writes the file again. Send nothing else from the deployer until it finishes. If `--resume`
  reports a nonce error, another transaction used a recorded nonce: treat it as the next case.
- **Mined with status 0.** `--resume` does not send it again. Read each receipt, and `eth_getCode` at each
  recorded address, to see what is live. Fix the cause, then deploy a new pair with
  `--broadcast --start-fresh` and a new `outputPath`. Leave an endpoint from the failed attempt unused.

After a finished broadcast, the same command deploys another pair. Give an intentional second deployment
its own `outputPath`.

### After the script

1. **Register.** The multisig sends each Earn registration to the Earn endpoint and each card
   registration to the card endpoint, in order. How the Safe builds the transactions is up to its signers;
   each one is a plain call with no value. Signers see `terms` as bytes. Before signing, decode the call and
   compare it with the approved input. The ID the call returns must be the one `plan` recorded:

   ```sh
   cast calldata-decode "register((address,uint64,address,address,address),bytes)" "$REGISTRATION"
   cast abi-decode --input "f(address,address)" "$TERMS"                 # Earn: vault, pool
   cast abi-decode --input "f(bytes32,address,address,address)" "$TERMS" # Card: program, destination, vault, pool
   ```

   The route tuple is `(portal, org, input, output, recovery)`. The other operator calls take one argument:
   `unregister(bytes32 id)`, `activateReturns(address portal)` and `transferOperator(address next)`.

2. **Verify.** Run the script's `verify` with the same input and the recorded output. It sends nothing
   and needs no key. It reads the operator, each route with its vault, pool and program, each vault's
   share token from the chain, and reverts on the first difference. For each card route it
   also makes the checks that every callback repeats: Bridge's factory is not paused and still gives the
   program the same clone, the settlement account is authorized, and the vault, if the route has one, is
   allowed. It also requires TS to be on for the program.

   ```sh
   CALLDATA=0x... # encodeFunctionData({ abi: deployEndpointsScriptAbi, functionName: 'verify', args: [input, output] })
   forge script script/endpoints/DeployEndpoints.s.sol:DeployEndpointsScript \
     --sig "$CALLDATA" --network tempo --rpc-url "$TEMPO_RPC_URL"
   ```

   `verify` covers only the routes in the input. Confirm that `Configured` events name no others.

   `RouteMismatch` means that a route is missing, unregistered or different from the input, or that its vault
   no longer has the same asset or share. Confirm that the multisig submitted that call unchanged, and
   compare the recorded ID with the one in `Configured`. `verify` does not compare the vault's engine, the
   pool's oracle, or Bridge's handler and clone implementation, which can change under a route. Review the
   live ones before launch.

   `NotSettling` means that one of those card checks fails now, so callbacks on that route bounce. Use the
   readbacks in [Before the script](#before-the-script) to find which. The route needs no replacement: run
   `verify` again once Bridge restores the setting. If TS is off for the program, `verify` reverts with the
   factory's own `SpenderHandlerDisabled` or `SpenderHandlerNotAllowed`.

   `verify` passes only for the block it reads, and does not repeat `plan`'s readbacks of the
   [admissions](#admissions).

3. **Seed.** Call `seed(token)` on each endpoint for every token its routes move: each route's input and
   output, the pool's other token for a converted route, and the vault's asset for a card route funded from
   Earn. Anyone can do it, once per token while the endpoint holds none, after approving the endpoint for one
   unit; the unit stays for good. The [callback gas](#callback-gas) limits assume it. Check that
   `balanceOf(endpoint)` is 1 for each.
4. **Recovery.** Confirm the recovery account can call `claimRefund(token)` on the Portal for each
   output token, and who reconciles `refunds(token, recovery)` to holders. Registration does not check
   this. A vault, engine, program clone or the other endpoint can never make that call.
5. **Program acceptance, off chain.** Bridge confirms that it accepts the card endpoint's address as
   the program's payer, with the payment currency and reporting of each route. No contract records
   this: `publicCall` takes any payer, so a payment that settles on chain does not prove that Bridge
   credits it. Keep the confirmation with the deployment record.
6. **Try each route.** Run one small Earn deposit, redemption and card payment per route. Reconcile
   each by `Settled` as in [Settlement and cutover](#settlement-and-cutover), confirm the private
   credit, and have Bridge confirm that it credited the card payment.

### Adding a later route

A later route on the same endpoints follows the same order: its prerequisites and admissions, `plan`,
the multisig's registration, `verify`, [seed](#after-the-script) each token the endpoints do not
hold yet, then a small payment with the [first-callback](#callback-gas) margin. `verify` does not
read seeds, so check `balanceOf(endpoint)` is 1 for each token before routing traffic. Do not use
`run`, which deploys a new pair.

Run [`plan`](#plan-the-routes) first, with an input that lists only the routes to add and the existing
endpoints. A route still registered under the same ID reverts, so leave those out. One that was unregistered
registers again under its old ID.

Give `verify` that same input and the output `plan` returned, which names the existing endpoints and
the IDs the multisig approved. An ID depends only on the input, the vault's asset and the pool's pair, so
an upgrade between `plan` and execution does not change it. If `Configured` shows another ID, the
registered terms are not the approved ones: `unregister` that route and plan again.

### Activating returns

Do this once the Portal has `returnToZone` (TIP-1167). `activateReturns` cannot be undone, and its
probe proves only that `returnToZone` exists: if the live function charged another fee or returned no
hash, every callback on that Portal would bounce until the routes moved to new endpoints. So prove it on
a canary first.

1. **Canary.** [Deploy another pair](#deploy-another-pair) of endpoints with the same operator, with
   its own output file. Register routes on the same Portal and org, withdraw only small amounts, and repeat
   the prerequisites, admissions and Bridge's acceptance above. The `T15 runtime pins` do not cover the
   upgraded Portal. No withdrawal to the canary predates the upgrade. The multisig calls
   `activateReturns(portal)` on the canary endpoints only. Then run a deposit, a redemption and a card
   payment, each with a nonzero deposit fee where the Portal charges one. For each, confirm
   `Settled`, and that the withdrawing account, not the encrypted recipient, was credited the output
   less the fee. Use an encrypted recipient other than the sender in one of them.
2. **Drain.** A return to a withdrawal requested before the upgrade credits whatever fallback recipient
   it named, so wait until none is left:
   1. On the Zone, take the first block at or after the upgrade's activation time, and wait for the next
      `BatchFinalized` from the `ZoneOutbox` in a later block. A batch takes every pending withdrawal,
      so its `withdrawalBatchIndex`, also in `lastBatch()`, is the last one that can hold an earlier
      request.
   2. On the Portal, wait until `withdrawalBatchIndex()` reaches that index. Then read
      `withdrawalQueueTail()`.
   3. Wait until `withdrawalQueueHead()` reaches that tail. Every earlier withdrawal has then been
      delivered or has bounced.
3. **Activate.** The multisig calls `activateReturns(portal)` on each production endpoint. Read back
   `returnsActive(portal)`, and run one small flow per endpoint.
4. **Retire the canary.** `unregister` its routes, and remove its org targets, pool admission and
   Portal roles.

Repeat for each Portal.

## Upgrading a dependency

A route names its vault, pool and program, not their replaceable parts. When an owner replaces one of
those parts, every route that uses it continues under the same ID, on every Portal and org, and its next
callback runs the new one. **That includes instructions signed before the change.**

| Change                                                                                                       | Effect on routes                               |
| ------------------------------------------------------------------------------------------------------------ | ---------------------------------------------- |
| Vault engine (`migrateEngine`), pool oracle, TS handler (`setSpenderHandler`), Bridge's clone implementation | None stop, and no ID changes                   |
| A pause, TS turned off, a removed destination or a disallowed vault                                          | Callbacks bounce until the setting is restored |
| Another vault, pool, program, settlement account, recovery account, Portal or org                            | Needs a new route                              |

A replacement that cannot settle a route makes its callbacks bounce, redemptions included, until its owner
fixes it. No new route is needed then either. Causes are:

- **Engine:** it does not redeem at once (`IEarnEngineRedeem`), or, for share-funded cards, does not withdraw an
  exact amount (`IEarnEngineExactWithdraw`). Registration checks this only once.
- **Oracle:** it does not report exactly par, `10 ** decimals()`, or its report is stale. A DirectPropAMM pool
  accepts a new oracle only while it is paused, so its conversions also bounce for that time.
- **TS handler:** it was built for another factory, or does not allow the route's vault.
- **Any of them:** it uses more gas than the callback requested.

A replacement that does settle is held to the same checks: the route's own terms, exact balances, a
one-to-one conversion, the signed minimum return and, for a card, the exact payment within its budget. They
do not show that the new code is safe, so review each change as for a new route. Agree advance notice with
whoever controls each dependency. Then:

1. **Review.** Before the change, check the replacement against the list above, and its
   [callback gas](#callback-gas). To keep queued callbacks off it, stop submissions and drain first, with the
   reads in [Activating returns](#activating-returns) and the last submission in place of the Portal's upgrade.
2. **Upgrade.** The dependency's owner makes the change. Read back the new engine, oracle, handler or
   implementation.
3. **Check.** Run one small flow on each kind of route that uses it. For cards, run `verify` too. It does not
   compare the replaced part, only that the program still accepts the route.

If a replacement is not acceptable, stop submissions and `unregister` the routes that use it. Once it is fixed,
register the same terms again: they come back under the same IDs, so wallets and card services change nothing.
To replace a route's own term, register the new route as [a later one](#adding-a-later-route), publish its ID,
then unregister the old route once it has drained.

References stay used across unregister and registration. A program's card references span all its routes, so one
used before a change stays used.

## Settlement and cutover

- **Funding permissions.** T15 key scopes do not bind Outbox arguments. For unattended card
  funding use an isolated account and org: closed outbound policy, only the checked card target
  for each funding token, no outbound edges (including to the same org) or alternate fallback.
  This limits where the key can withdraw, not who receives the change
  ([accepted risk](#delivery-and-trust)).
  Verify all reachable targets and grants, not just the card route. If ordinary sends or unrestricted
  Earn must coexist on that account, use holder authorization instead. Revoke and read back keys
  before expanding permissions or removing membership. Org zero is not a spending restriction.
- **One path per authorization.** Persist the program, reference, route, amount and payer before
  submission. Drain pending authorizations, callbacks and refunds on their original path. Verify
  the new payer, program admission and return path. Remove old card targets before
  enabling the new one; a router retained for sends should list only the send integration.
  A program reference is unique within this endpoint, not across deployments or legacy callers.
  Roll back by stopping new submissions and reconciling first, never by resubmitting elsewhere.
- **Execution.** A Zone receipt does not prove payment, and neither does `isSettled`. Reconcile the
  withdrawal by Portal and sender tag. Within its log interval match `Settled` with the expected route
  ID (input and change), and for a card the clone's `TempoSpendExecuted`: currency, amount, reference,
  destination and, as `from`, the endpoint. `Settled.output` is what the endpoint returned to the
  Portal, before the deposit fee, and so are the outputs in `EarnDeposit` and `EarnRedeem`. Take the net
  amount to credit from the Portal's deposit event with the same queue hash as `zoneDepositHash`:
  `netAmount` in `DepositMade`, or in the return event that TIP-1167 adds. Do not promise rapid approval
  before settlement without an accepted policy for late or failed settlement. An unknown result stays
  pending.
- **Credit and recovery.** A failed callback bounces the input to its Zone fallback. Verify the
  bounce before retrying, and retry with a [fresh reference](#references). After a successful
  callback, follow the output deposit hash to private credit or a refund; never repeat the payment on a
  failed credit. Every settlement emits `Settled` with the route ID, reference and deposit hash; the
  route gives the recovery account. Key records on the route ID as well as the reference. Keep a
  per-holder ledger keyed by the source request and deposit hash, not amount or recovery address. Where
  a failed credit goes depends on `returnsActive(portal)`:
  - **Before activation**, the Portal sends the output or change to the route's fixed recovery account
    on L1, less a bounce-back fee. If it cannot, it holds a refund that the account claims with
    `claimRefund(token)`. Under an outflow limit both can wait: the return joins
    `queuedWithdrawals(token)`, which anyone can pay with `processQueuedWithdrawals` as capacity
    refills, and `claimRefund` pays nothing until that queue is empty, then at most `available`. A
    queued or parked refund is not delivered: reconcile partial claims against `refunds(token, recovery)`,
    which adds up every holder's.
  - **After activation**, `returnToZone` credits the withdrawal's sender. A failed credit stays in the
    Zone's refund registry for that account to claim, and the recovery account receives nothing.
- **Exit.** Keep redemption and an admitted, eligible public exit until balances and pending
  credits are reconciled. The local exit case withdraws shares to the holder and redeems there;
  that path is public and depends on Portal and token permissions.

## Run locally

Use the [normal setup](../../CONTRIBUTING.md). The default tests keep the original T14 fixture.
The additional lane pins [two stock images](../../localnet/fixtures/t15-runtime.json) and checks
both running fork schedules. No Zone code or system contract changes are needed. Once a network runs
T15, [Zones Compatibility](../../.github/workflows/zones-compatibility.yml) fails if its Portal, Messenger
or Verifier differs from those pins; then re-pin both images and rerun this lane. It compares nothing on
a network past T15: re-pin to that network's release, move the lane's fork check with it, and rerun.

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
