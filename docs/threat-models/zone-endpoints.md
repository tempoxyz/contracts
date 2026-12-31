# Zone endpoints threat model

Who can attack the shared Zone endpoints, where their trust boundaries are, and the invariants that must
hold. The [endpoint guide](../endpoints/design.md) owns how routes, instructions, deployment and
settlement work. This page owns the trust boundaries, invariants and accepted risks of `EarnEndpoint`
and `BridgeCardEndpoint`. The [card spend model](card-spend.md) owns Bridge's "TS" handler and the
program behind a card route, and the [Zone router model](zone-router.md) owns the routers.

**Covers**

- `src/endpoints/**`, `src/interfaces/endpoints/IZoneEndpoint.sol`
- `script/endpoints/DeployEndpointRelease.s.sol`, `script/endpoints/DeployEndpoints.s.sol`

## Problem

One endpoint takes withdrawals from many Zones and orgs, so a break in one route could reach another's
funds. As with a router, nobody signs the callback on Tempo: whoever signs the Zone withdrawal writes
its instruction. Unlike a router, an endpoint has an operator, which registers the routes.

So the contracts must keep four properties on their own: a callback moves only the withdrawal it came
with; only the route's Portal and org can use it; the product pays or converts exactly what the
instruction asks for or reverts; and the operator cannot change a route or take a balance. A revert is
safe: the Portal bounces the whole withdrawal back into the Zone.

## Methodology

We follow the same method as the [Zone router model](zone-router.md#methodology). Every claim cites the
code as `path`: `symbol`, and where a doc disagrees with the code, the model follows the code.

We focus on seven risks:

1. A withdrawal's signer directs its return to another account
2. Another org consumes a program's reference
3. A callback uses a route or a balance that is not its own
4. The operator is careless or compromised
5. A dependency changes under a route
6. A settled callback's return is not credited
7. Returns are activated on a Portal that is not ready

## State of the model

This model describes contracts that are not deployed. Returns through `returnToZone` (TIP-1167) are
tested against a mock, because no released Portal has the function. Nothing in this repository detects or
alerts on endpoint events.

## Goals

- **Custody.** A callback moves only the tokens its withdrawal brought, and the endpoint keeps none.
- **Isolation.** Only the Portal and disclosed org a route names can use it.
- **Exactness.** A card destination receives exactly the payment, a conversion is one to one, and the
  net return meets the signed minimum after the Portal's fee.
- **Fixed terms.** No account can change a registered route. An unregistered ID can only come back with the same terms. The terms
  name the vault, pool and program, not the engine, oracle or handler behind them.
- **Single use.** A reference settles at most once in its scope.
- **Limited operator.** The operator decides which routes exist and whether they run. It cannot move funds.

### Non-goals

- Authenticating the encrypted return recipient before returns are activated.
- Isolating references between orgs on one card program.
- Attesting to a dependency's current code, or stopping a route when its owner replaces a part of it.
- Hiding the org, amounts, reference, route or recovery account of a callback, which are public on Tempo.
- The accounting of Tempo Earn, the pool, Bridge's contracts and the Zones runtime.

## Risks at a glance

| Threat                                                   | Scenario                                                           | Invariants at stake                                                                                                                              |
| :------------------------------------------------------- | :----------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------- |
| A signer directs its return to another account           | [1](#1-a-withdrawals-signer-directs-its-return-to-another-account) | `ZONEENDPOINT-RETURN-SOURCE-PORTAL`; none for the recipient until `ZONEENDPOINT-RETURN-SENDER` holds                                             |
| Another org consumes a program's reference               | [2](#2-another-org-consumes-a-programs-reference)                  | `ZONEENDPOINT-REF-SINGLE-USE`                                                                                                                    |
| A callback uses a route or a balance that is not its own | [3](#3-a-callback-uses-a-route-or-a-balance-that-is-not-its-own)   | `ZONEENDPOINT-CALLBACK-MESSENGER-ONLY`, `ZONEENDPOINT-CALLBACK-ROUTE-ORG`, `ZONEENDPOINT-CALLBACK-EMPTY`, `ZONEENDPOINT-CALLBACK-CLOSED-AT-REST` |
| The operator is careless or compromised                  | [4](#4-the-operator-is-careless-or-compromised)                    | `ZONEENDPOINT-ROUTE-IMMUTABLE`, `ZONEENDPOINT-ROUTE-OPERATOR-ONLY`, `ZONEENDPOINT-OPERATOR-TWO-STEP`, `ZONEENDPOINT-DEPLOY-MATCH`                |
| A dependency changes under a route                       | [5](#5-a-dependency-changes-under-a-route)                         | `ZONEENDPOINT-ROUTE-PINNED`, `ZONEENDPOINT-EARN-PAR`, `ZONEENDPOINT-CARD-EXACT-PAYMENT`                                                          |
| A settled callback's return is not credited              | [6](#6-a-settled-callbacks-return-is-not-credited)                 | `ZONEENDPOINT-RETURN-NET`, `ZONEENDPOINT-ROUTE-LITERAL-RECIPIENTS`                                                                               |
| Returns are activated on a Portal that is not ready      | [7](#7-returns-are-activated-on-a-portal-that-is-not-ready)        | `ZONEENDPOINT-RETURN-PROBED`                                                                                                                     |

## Components

| Component                     | Role in this model                                                                                                                        | Code                                                                                                             |
| :---------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------- |
| `ZoneEndpoint`                | Authenticates callbacks, consumes references, returns output, holds routes and the operator role. In both endpoints.                      | `src/endpoints/ZoneEndpoint.sol`: `onWithdrawalReceived`, `_settle`, `_install`, `unregister`, `activateReturns` |
| `EarnEndpoint`                | Deposits into or redeems from the route's vault.                                                                                          | `src/endpoints/EarnEndpoint.sol`: `_configure`, `_execute`                                                       |
| `BridgeCardEndpoint`          | Pays the route's settlement account through the program's clone, as its payer.                                                            | `src/endpoints/BridgeCardEndpoint.sol`: `_configure`, `cloneOf`, `_checkProgram`, `_execute`                     |
| `DeployEndpointReleaseScript` | Creates each hosted endpoint at its release address with the operator set, and checks its operator and factory.                           | `script/endpoints/DeployEndpointRelease.s.sol`: `zoneEarnEndpoint`, `zoneCardEndpoint`                           |
| `DeployEndpointsScript`       | Outputs the operator's registration calldata, and compares the chain with the input. Off the release, also deploys with the operator set. | `script/endpoints/DeployEndpoints.s.sol`: `plan`, `verify`, `run`                                                |

## Actors

| Actor                                       | Capabilities                                                                                                                                                  | Authority                                                                                               |
| :------------------------------------------ | :------------------------------------------------------------------------------------------------------------------------------------------------------------ | :------------------------------------------------------------------------------------------------------ |
| Org member                                  | Signs a withdrawal to an endpoint with any instruction: route, reference, minimums, payment and encrypted recipient.                                          | `src/endpoints/ZoneEndpoint.sol`: `onWithdrawalReceived`                                                |
| Delegated card key                          | Signs the same withdrawal for a holder, up to its limit. It chooses the payment and the encrypted recipient.                                                  | Tempo's access-key rules, outside this repository                                                       |
| Operator (a multisig)                       | Registers and unregisters routes, activates returns for a Portal, and nominates its successor. Cannot edit a route or move a balance.                         | `src/endpoints/ZoneEndpoint.sol`: `onlyOperator`, `register`                                            |
| Deployer                                    | Pays for the deployment. Holds no role unless it is also the operator.                                                                                        | `src/endpoints/ZoneEndpoint.sol`: `constructor`                                                         |
| Org admin                                   | Lists the endpoint as a target per token and direction. Cannot filter by route.                                                                               | Zone identity (TIP-1180), outside this repository                                                       |
| Zone admin and sequencers                   | Admit the endpoint, enforce identity, set fees, limit how fast each token leaves the Portal, pause, and process withdrawals. The admin receives deposit fees. | `ZonePortal`, outside this repository                                                                   |
| Recovery account                            | Until returns are activated, receives, or must claim, a return the Zone did not credit. Owes it to a holder that no contract names.                           | `src/interfaces/endpoints/IZoneEndpoint.sol`: `Route`                                                   |
| Vault operator, pool owner and policy admin | Replace the engine or oracle under live routes, pause, and decide who may hold or trade a token. Each can stop a route or change how it behaves.              | `src/earn/core/EarnVault.sol`: `migrateEngine`; the pool, outside this repository                       |
| Bridge admin and governance                 | Replace the "TS" handler or clone implementation under live routes, authorize destinations and vaults, pause.                                                 | `vendor/bridge/src/SpenderFactory.sol`: `setSpenderHandler`, `updateSpenderDestination`, `governorCall` |
| Any L1 account                              | Pays through the clone itself with any reference. Cannot send an endpoint tokens at rest.                                                                     | `vendor/bridge/src/SpenderDelegator.sol`: `publicCall`                                                  |

## Trust domains and boundaries

| Domain                                | Trusted to                                                                                                                               |
| :------------------------------------ | :--------------------------------------------------------------------------------------------------------------------------------------- |
| Endpoint contracts                    | Enforce the invariants that cite them                                                                                                    |
| Zones runtime                         | Deliver only real withdrawals, report the true disclosed org, and pull only what a deposit names                                         |
| Operator                              | Register the right terms for each org, unregister routes when asked, and activate returns only after a drain                             |
| Vault, pool, program and their owners | Behave as reviewed, and replace an engine, oracle, handler or implementation only with a reviewed one. The endpoint checks none of those |
| Zone and org admins                   | Admit only reviewed endpoints, keep fees and outflow limits reasonable, and accept deposits only from endpoints they trust               |
| Recovery account                      | Return what it receives to the right holder                                                                                              |
| Untrusted                             | Members, delegated keys, instructions, references, and any L1 account                                                                    |

```mermaid
flowchart LR
  SG["Member or card key"] -->|"instruction"| EP["Endpoint"]
  MS["Zone messenger"] -->|"onWithdrawalReceived"| EP
  OP["Operator"] -->|"register, unregister, activateReturns"| EP
  EP -->|"deposit, redeem, withdrawExact"| EV["Route's vault"]
  EP -->|"swapExactInput at par"| PL["Route's pool"]
  EP -->|"publicCall as payer"| CL["Program clone"]
  EP -->|"return"| PO["Source portal"]
  SG -.->|"encrypted recipient"| PO
```

A solid arrow is a crossing the covered code checks. Nothing on Tempo can check the dotted one.

| Boundary                  | What happens                                                               | Enforced by                                                                          | Consequences                                                             |
| :------------------------ | :------------------------------------------------------------------------- | :----------------------------------------------------------------------------------- | :----------------------------------------------------------------------- |
| Messenger to endpoint     | The messenger delivers a withdrawal and its instruction.                   | `ZONEENDPOINT-CALLBACK-MESSENGER-ONLY`, `ZONEENDPOINT-CALLBACK-ROUTE-ORG`            | A forged callback, or another org, uses a route.                         |
| Signer to endpoint        | The signer sets the payment, minimums, fee cap and recipient.              | `ZONEENDPOINT-CARD-BUDGET`, `ZONEENDPOINT-RETURN-NET`, `ZONEENDPOINT-REF-SINGLE-USE` | An instruction settles twice or spends the reserved return.              |
| Operator to endpoint      | The operator registers and unregisters routes.                             | `ZONEENDPOINT-ROUTE-IMMUTABLE`, `ZONEENDPOINT-ROUTE-LITERAL-RECIPIENTS`              | A signed instruction runs under terms the signer never saw.              |
| Endpoint to vault or pool | The endpoint approves at most the quoted amount and measures what returns. | `ZONEENDPOINT-CALLBACK-EXACT-APPROVALS`, `ZONEENDPOINT-EARN-PAR`                     | A dependency keeps part of the input.                                    |
| Endpoint to clone         | The endpoint pays as the program's payer.                                  | `ZONEENDPOINT-CARD-EXACT-PAYMENT`, `ZONEENDPOINT-CARD-FIXED-DESTINATION`             | A payment goes elsewhere or settles short.                               |
| Endpoint to portal        | The endpoint returns output or change to the source Zone.                  | `ZONEENDPOINT-RETURN-SOURCE-PORTAL`, `ZONEENDPOINT-RETURN-SENDER`                    | Output leaves the Zone, or reaches an account the holder did not choose. |

### Some dangerous assumptions

| This observation                                 | Does not guarantee                                                                                                                                   |
| :----------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------- |
| `isSettled(route, ref)` is true for a card route | That this route paid. Any route to the same program answers the same. `Settled` names the route that used it.                                        |
| A `TempoSpendExecuted` from the clone            | That an endpoint paid. Anyone can pay through the clone with any reference. Check `from`, and `Settled` in the same transaction.                     |
| `Settled`                                        | That the holder was credited, or how much. `output` is before the Portal's fee. Follow its deposit hash to the credit or the refund.                 |
| The org's outbound policy is closed              | That the org's funds stay in it. A return can reach any org that accepts deposits from the endpoint.                                                 |
| `verify` passes                                  | That the engine, oracle, handler or clone implementation is a reviewed one. It compares only the route's own terms and the program's authorizations. |
| `withdrawalLimit(token)` shows capacity          | That a callback will be delivered. A queued withdrawal of that token from any org bounces it.                                                        |
| `returnsActive(portal)`                          | That withdrawals requested before the Portal's upgrade credit their sender. They credit the fallback recipient they named.                           |

## Security invariants

_What must always be true?_

IDs follow the `<SYSTEM>-<AREA>-<NAME>` scheme as `ZONEENDPOINT-<AREA>-<NAME>`. IDs are stable,
so rename one only with every reference to it. **Enforced at** names the code that enforces each
invariant. It describes the control, not whether it works.

| Criticality | Meaning                                                                                   |
| :---------- | :---------------------------------------------------------------------------------------- |
| 🔴 **CRIT** | One break moves another org's withdrawal, pays an outsider, or changes a registered route |
| 🟡 **HIGH** | One callback's value is lost or stranded, or one holder's or org's funds are exposed      |
| 🟢 **MED**  | A callback fails or costs more, but no value moves to the wrong party                     |

### Callbacks

| ID                                      | Assertion                                                                                                                                       | Crit | Enforced at                                                                                                                   | Impact                                               |
| :-------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------- | :--- | :---------------------------------------------------------------------------------------------------------------------------- | :--------------------------------------------------- |
| `ZONEENDPOINT-CALLBACK-MESSENGER-ONLY`  | Only the Zone messenger starts a callback, for a Portal the factory registers under its Zone ID.                                                | 🔴   | `src/endpoints/ZoneEndpoint.sol`: `onWithdrawalReceived`                                                                      | Anyone forges a withdrawal.                          |
| `ZONEENDPOINT-CALLBACK-ROUTE-ORG`       | A callback uses a route only from its Portal, with identity enforced, its org disclosed and its input token.                                    | 🔴   | `src/endpoints/ZoneEndpoint.sol`: `onWithdrawalReceived`                                                                      | One org uses another's route.                        |
| `ZONEENDPOINT-CALLBACK-TERMS`           | A callback settles only at or before its expiry, with a nonzero reference and net minimum.                                                      | 🟡   | `src/endpoints/ZoneEndpoint.sol`: `onWithdrawalReceived` (`InvalidInstruction`)                                               | A stale instruction, or one with no minimum, runs.   |
| `ZONEENDPOINT-CALLBACK-EMPTY`           | A callback leaves every token balance it touched where it was before.                                                                           | 🟡   | `src/endpoints/ZoneEndpoint.sol`: `_settle`, and each `_execute`                                                              | Value stays in the endpoint, which has no sweep.     |
| `ZONEENDPOINT-CALLBACK-EXACT-APPROVALS` | After a callback each spender holds at most one standing unit. Each approval is the amount quoted plus that unit, any remainder cut back to it. | 🔴   | `src/endpoints/ZoneEndpoint.sol`: `_approve`, `_spent`                                                                        | A dependency pulls a later org's withdrawal.         |
| `ZONEENDPOINT-CALLBACK-CLOSED-AT-REST`  | Between callbacks only the messenger can send an endpoint tokens, apart from a one-unit seed of a token it holds none of.                       | 🟢   | `src/endpoints/ZoneEndpoint.sol`: `_close`, `_settle`, `seed`                                                                 | Stray tokens are stuck.                              |
| `ZONEENDPOINT-CALLBACK-NO-REENTRY`      | Neither a callback nor an operator call runs inside a callback.                                                                                 | 🟡   | `src/endpoints/ZoneEndpoint.sol`: `nonReentrant`, `onlyOperator`, `acceptOperator`                                            | A hook settles twice or changes routes mid-callback. |
| `ZONEENDPOINT-REF-SINGLE-USE`           | A reference settles once in its scope: the route for Earn, the program for cards.                                                               | 🔴   | `src/endpoints/ZoneEndpoint.sol`: `onWithdrawalReceived` (`AlreadySettled`), `src/endpoints/BridgeCardEndpoint.sol`: `_scope` | One card authorization pays twice.                   |

### Routes and operator

| ID                                      | Assertion                                                                                                                                                                                                                                                                                                      | Crit | Enforced at                                                                                                       | Impact                                                      |
| :-------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :--- | :---------------------------------------------------------------------------------------------------------------- | :---------------------------------------------------------- |
| `ZONEENDPOINT-ROUTE-IMMUTABLE`          | A route's ID commits to the chain, endpoint, route terms and product terms. No call changes it; registering again restores only those terms.                                                                                                                                                                   | 🔴   | `src/endpoints/ZoneEndpoint.sol`: `_install`, `unregister`                                                        | A signed instruction runs under other terms.                |
| `ZONEENDPOINT-ROUTE-OPERATOR-ONLY`      | Only the operator registers or unregisters a route.                                                                                                                                                                                                                                                            | 🔴   | `src/endpoints/ZoneEndpoint.sol`: `register`                                                                      | Anyone adds a route with their own recovery account.        |
| `ZONEENDPOINT-ROUTE-LITERAL-RECIPIENTS` | A recovery or settlement account is not a Portal, alias, deposit address, precompile, the endpoint, the messenger or any address under the reserved TIP-20 prefix.                                                                                                                                             | 🟡   | `src/endpoints/ZoneEndpoint.sol`: `_literalRecipient`                                                             | A refund or payment lands where nobody can claim it.        |
| `ZONEENDPOINT-ROUTE-PINNED`             | A callback settles only in the route's tokens and amounts: exact balance checks refuse a vault or pool that moves another token or amount. It also reverts when the factory is paused, gives the program another clone, or no longer authorizes the settlement account, or the clone does not allow the vault. | 🔴   | `src/endpoints/EarnEndpoint.sol`: `_execute`, `src/endpoints/BridgeCardEndpoint.sol`: `_checkProgram`, `_execute` | A callback runs on other tokens or an unauthorized program. |
| `ZONEENDPOINT-ROUTE-ENGINE`             | At registration, a redemption route's engine redeems at once, and a share-funded card route's engine withdraws exact amounts.                                                                                                                                                                                  | 🟢   | `src/endpoints/EarnEndpoint.sol`: `_configure`, `src/endpoints/BridgeCardEndpoint.sol`: `_configure`              | Every callback on the route bounces.                        |
| `ZONEENDPOINT-ROUTE-CUSTOMER-BOUND`     | The pool customer is the route ID, so it belongs to one Portal and org.                                                                                                                                                                                                                                        | 🟡   | `src/endpoints/EarnEndpoint.sol`: `_execute`, `src/endpoints/BridgeCardEndpoint.sol`: `_convertAndPay`            | Two orgs share a rounding credit in the pool.               |
| `ZONEENDPOINT-OPERATOR-TWO-STEP`        | The role moves only when the nominated account accepts it.                                                                                                                                                                                                                                                     | 🟡   | `src/endpoints/ZoneEndpoint.sol`: `transferOperator`, `acceptOperator`                                            | A mistyped address ends all route management.               |
| `ZONEENDPOINT-OPERATOR-NO-CUSTODY`      | No operator call moves a balance, sets an allowance or names a payee for a queued callback.                                                                                                                                                                                                                    | 🔴   | `src/endpoints/ZoneEndpoint.sol`: `onlyOperator` and its users, pinned by `deployments/boundaries.test.ts`        | The operator takes withdrawals.                             |
| `ZONEENDPOINT-DEPLOY-MATCH`             | Before launch, the operator and every route and its terms on chain equal the approved input.                                                                                                                                                                                                                   | 🟡   | `script/endpoints/DeployEndpoints.s.sol`: `verify`, run against the chain                                         | A wrong recovery or settlement account goes live for good.  |

### Products

| ID                                    | Assertion                                                                                                                                                                                                  | Crit | Enforced at                                                                                | Impact                                        |
| :------------------------------------ | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :--- | :----------------------------------------------------------------------------------------- | :-------------------------------------------- |
| `ZONEENDPOINT-EARN-PAR`               | A conversion runs only through the route's pool, at exactly par in the current oracle's decimals, with measured one-to-one output.                                                                         | 🔴   | `src/endpoints/EarnEndpoint.sol`: `_swap`, `src/endpoints/BridgeCardEndpoint.sol`: `_swap` | The pool takes part of each conversion.       |
| `ZONEENDPOINT-CARD-FIXED-DESTINATION` | A payment goes only to the route's settlement account, which the program authorizes when it settles.                                                                                                       | 🔴   | `src/endpoints/BridgeCardEndpoint.sol`: `_checkProgram`, `_pay`                            | An instruction pays an outsider.              |
| `ZONEENDPOINT-CARD-EXACT-PAYMENT`     | The settlement account receives exactly `payment`, and the clone keeps none of the input. A share-funded payment uses at most the quoted shares and leaves the endpoint's payment-token balance unchanged. | 🔴   | `src/endpoints/BridgeCardEndpoint.sol`: `_execute`                                         | A short payment looks settled.                |
| `ZONEENDPOINT-CARD-BUDGET`            | A payment costs at most `amount - minNet - feeCap`, whatever the live fee.                                                                                                                                 | 🟡   | `src/endpoints/BridgeCardEndpoint.sol`: `_execute`                                         | A cheaper fee raises the card's buying power. |

### Returns

| ID                                  | Assertion                                                                                           | Crit | Enforced at                                                                                 | Impact                                                   |
| :---------------------------------- | :-------------------------------------------------------------------------------------------------- | :--- | :------------------------------------------------------------------------------------------ | :------------------------------------------------------- |
| `ZONEENDPOINT-RETURN-SOURCE-PORTAL` | All output and change returns through the route's Portal.                                           | 🔴   | `src/endpoints/ZoneEndpoint.sol`: `_settle`                                                 | Output leaves the Zone.                                  |
| `ZONEENDPOINT-RETURN-NET`           | The Portal's fee is at most `feeCap`, and the return less that fee is at least `minNet`.            | 🟡   | `src/endpoints/ZoneEndpoint.sol`: `_settle`                                                 | A raised fee or a bad price takes the return.            |
| `ZONEENDPOINT-RETURN-SENDER`        | Once a Portal's returns are active and drained, every return on it credits the withdrawing account. | 🟡   | `src/endpoints/ZoneEndpoint.sol`: `_settle`; the Portal and Outbox, outside this repository | A signer sends the return to another account.            |
| `ZONEENDPOINT-RETURN-PROBED`        | Returns activate only on a registered Portal that has `returnToZone`.                               | 🟢   | `src/endpoints/ZoneEndpoint.sol`: `activateReturns`                                         | Every callback on that Portal bounces, with no way back. |

## Accepted risks

The design accepts these risks. They are decisions, not gaps.

- **The return recipient is not authenticated before activation.** The encrypted recipient cannot be read
  on Tempo, and the Zone checks a return against the recipient's org, not the withdrawing one. A member
  can move their own funds past their org's outbound rules this way. **A delegated card key can move the
  holder's**: a card instruction needs only a one-unit `payment` and `minNet`
  (`src/endpoints/BridgeCardEndpoint.sol`: `_execute`), so a leaked or misused key can
  withdraw up to its limit, pay one unit and return the rest to any account whose org accepts deposits
  from the card endpoint. Every org with a card route on that Portal does, for its own change. The
  key's limit and expiry bound the loss, and activating returns removes it. The routers and a
  [leaked Zone key](card-spend.md#accepted-risks) share this risk. No contract term caps the change.
- **Card references are shared across a program.** Every org and Portal with a route to a program uses one
  reference space, so that one authorization cannot settle twice through different routes
  (`src/endpoints/BridgeCardEndpoint.sol`: `_scope`). A member of another org who learns a
  reference, for example from a bounced callback's calldata, can consume it with a one-unit payment of
  their own. No funds are lost, but the original payment then bounces, and `isSettled` is true for a
  route that never paid. Integrators use unpredictable references, a fresh one after any bounce, and
  `Settled` with the route ID plus the clone's event as proof.
- **The operator controls availability.** It can unregister any route at once, including for queued
  callbacks, which then bounce, and register it again under the same ID. A bad registration stays live until
  unregistered, and members rely on the
  operator to register the right terms for their org.
- **Dependency owners can change live routes.** The Earn vault's owner can replace its engine, the pool's
  owner its oracle, and Bridge its "TS" handler or clone implementation. Nothing is registered again, and
  callbacks already queued run the new code. A proxy can change the same way at its own address. Each
  callback bounds this: it approves at most the amount quoted plus one standing unit, measures balances exactly, converts only at
  par, applies the signed minimum, and checks the factory, clone, destination and vault
  (`src/endpoints/EarnEndpoint.sol`: `_execute`, `_swap`, `src/endpoints/BridgeCardEndpoint.sol`:
  `_checkProgram`, `_execute`). Those checks do not show that a new engine keeps a vault's assets safe. An
  engine without the needed capability, or an oracle not at par, bounces every callback, redemptions
  included, until it is fixed. In exchange, a routine upgrade stops no route
  ([upgrade steps](../endpoints/design.md#upgrading-a-dependency)).
- **All orgs on an endpoint are one taker to a pool.** The pool keeps rounding credit per taker and
  customer ID. The customer is the route ID, so no two orgs share a credit, and a conversion at par leaves
  none.
- **An outflow limit can stop every callback for a token.** The Portal admin can limit how fast each token
  leaves the Portal (TIP-1150). A callback over the available capacity bounces, and so does every callback
  for a token that has a queued withdrawal. On a shared Portal, one org's queued plain withdrawal therefore
  bounces every org's callbacks for that token until the backlog clears. No funds are lost, because each
  input returns to its Zone fallback, but an approved card payment does not settle. The operator agrees with
  the Portal admin whether limits are used. A route sets no cap of its own, so wallets and card services keep
  each withdrawal within the limit, and card services check it and the queue before approving
  ([prerequisites](../endpoints/design.md#before-the-script)).
- **Recovery is custodial until returns are activated.** Until then, a return the Zone does not credit goes
  to the route's recovery account, or waits for it to call `claimRefund`. No contract links it to the holder.
  The operator checks that the account can receive or claim each output token. Under an outflow limit the
  return can first wait in the token's queue on the Portal, and `claimRefund` pays nothing until that queue is
  empty, then at most the available capacity. After activation the recovery account is not used: a failed
  credit waits in the Zone's refund registry for the withdrawing account.
- **Payer acceptance is off chain.** `publicCall` accepts any payer, so nothing on chain shows that Bridge
  credits a payment from the endpoint.
- **Activation is one-way, and its probe is narrow.** It proves that `returnToZone` exists, not that its fee
  or result matches the settlement check. A mismatch bounces every callback on that Portal. The
  [canary](../endpoints/design.md#activating-returns) covers this before production.
- **Spenders keep a standing unit.** Every vault, pool, clone and Portal an endpoint has paid keeps a
  one-unit allowance, and the endpoint keeps one unit of each token it moves, so callbacks reuse those slots
  (`src/endpoints/ZoneEndpoint.sol`: `_approve`, `_spent`, `seed`). Unregistering a route does not revoke
  its spenders' units, and there is no revoke call. A spender can take its token's seed at rest. That spends its
  own unit, which `seed` does not restore, so its next approval and the balance slot cost extra gas until
  someone seeds the token and a callback restores the unit. A clone that still holds an
  EarnShare unit from this endpoint, left by any route that paid it in EarnShare, including a direct EarnShare
  route and one since unregistered, can take one share during a converted payment on the same program
  when the vault debits less than quoted, because that payment checks the share debit only against the quote
  (`src/endpoints/BridgeCardEndpoint.sol`: `_execute`). Each case costs at most one unit and needs a
  dependency the route already trusts to misbehave.
- **Callbacks cost more than a prepared router's**, and one that runs out of gas bounces after the card was
  approved ([callback gas](../endpoints/design.md#callback-gas)).

## Threat scenarios

### 1. A withdrawal's signer directs its return to another account

**What it means.** Someone who can sign a holder's withdrawal, including with a card key scoped to the card
endpoint, sends its change to an account in another org.

**How it can happen**

```
Card key withdraws up to its limit to the card endpoint
    → payment = 1 unit, minNet = 1 unit, recipient encrypted to another cardholder
    → the program's settlement account receives 1 unit
    → the Portal credits the rest to the other cardholder, whose org accepts the endpoint
```

**What limits it today.** The payment can go only to the route's settlement account. The change goes to the
source Portal, for an account whose org accepts deposits from the endpoint. If the Zone rejects it, it goes
to the route's fixed recovery account on L1, or becomes a Portal refund that only that account can claim. The
signer cannot choose that account. The key's limit and expiry bound the total. Once returns are active, the change
credits the withdrawal's fallback recipient, which the Zone then requires to be the withdrawing account. A
failed credit stays in the Zone's refund registry for that account.

**Key insight.** Isolating the funding account restricts where its withdrawals go, not where their returns
go.

### 2. Another org consumes a program's reference

**What it means.** A payment that was approved cannot settle under its reference, or an integrator reads
another org's payment as its own.

**How it can happen**

- A callback bounces. Its reference stays unused but is now public in the L1 calldata.
- A member of another org with a route to the same program settles a one-unit payment with it.
- A retry under that reference reverts with `AlreadySettled`, and `isSettled` returns true for the
  original route.

**What limits it today.** Only an org with a registered route to the program can consume its references,
at the cost of a payment to that program. The original input is bounced, not lost.

**Key insight.** A shared scope stops one authorization from paying twice. It cannot also say which
route paid; only `Settled` does.

### 3. A callback uses a route or a balance that is not its own

**What it means.** A user names another org's route, forges a callback, or counts tokens already in the
endpoint as output.

**How it can happen**

- A user signs an instruction with another org's route, or does not disclose their org.
- A contract calls the endpoint directly, or a token hook reenters it.
- While the product runs, someone sends the endpoint tokens to replace output a vault did not pay.

**What limits it today.** The endpoint accepts only the messenger, checks the Portal's reported org and
input token against the route, consumes the reference before it runs the product, and measures every balance
against the one before the withdrawal arrived. Its receive policy admits only the messenger at rest.

**Key insight.** Every route shares one address, so isolation rests on the disclosed org and on nothing
remaining between callbacks.

### 4. The operator is careless or compromised

**What it means.** The operator registers a wrong or hostile recovery account, settlement account or vault,
or unregisters routes that are in use.

**How it can happen**

- A route goes live with a mistyped recovery account, and failed credits go there.
- A compromised operator registers a route with its own recovery account and persuades wallets to sign
  for it.
- It unregisters every route, and queued callbacks bounce. Or it registers again a route that was
  unregistered for a reason, and wallets that still pin that ID resume using it.

**What limits it today.** Registered routes never change, and a route registered again has exactly its
old terms. A signed instruction names one route ID, and
the operator holds no path to a balance. A card destination must also be authorized by the program. The
role is a multisig from construction. Its registrations are compared with the approved input before
launch.

**Key insight.** A new route harms only those who sign for it. Wallets pin reviewed route IDs and never
take one from an untrusted source.

### 5. A dependency changes under a route

**What it means.** A vault engine, pool oracle or Bridge handler is replaced, and instructions signed
before the change run on the new one.

**How it can happen**

- The vault operator calls `migrateEngine`, the pool owner sets a new oracle, or Bridge's admin replaces
  "TS" or the clone implementation.
- A contract behind an unchanged address is upgraded.

**What limits it today.** The route's vault, pool, program and settlement account cannot change, and a
callback settles only if the route's tokens move by exactly the right amounts, and reverts if the program's clone
changes. Whatever code
runs can pull only the approved amount. It must convert one to one, pay the settlement account exactly, and
leave the signed minimum, or the input bounces. The operator can unregister the route, and holders can stop
signing for it.

**Key insight.** A route approves the owners of its dependencies, not one version of their code. Upgrades
need notice and review, because the endpoint does not stop for them.

### 6. A settled callback's return is not credited

**What it means.** The card was paid or the vault moved, but the Zone cannot credit the return.

**How it can happen**

- Before activation, the recipient left the org, the org stopped accepting deposits from the endpoint, or the
  payload cannot be decrypted. The return goes to the recovery account.
- The recovery account cannot receive the token, so the refund waits on the Portal. Under an outflow limit it
  can also wait for capacity, or behind other queued withdrawals of the token.
- After activation, the token's policy refuses the withdrawing account.

**What limits it today.** `Settled` links the route, reference and deposit hash, and the route fixes the
recovery account. The Portal keeps an undelivered refund for that account to claim, and after activation the
Zone keeps one for the withdrawing account. Registration refuses only addresses that are not literal
accounts: Portals, aliases, deposit addresses, precompiles, the TIP-20 prefix, the endpoint and the
messenger. It cannot tell whether an account can call `claimRefund`, so the operator confirms that before
registering. A vault, an engine, a program clone or the other endpoint cannot.

**Key insight.** The payment stands. Retrying it pays twice under a new reference, so a failed credit is
always reconciled, never repeated.

### 7. Returns are activated on a Portal that is not ready

**What it means.** The one-way switch is set while old withdrawals are queued, or on a Portal whose
`returnToZone` does not match the endpoint's checks.

**How it can happen**

- A withdrawal requested before the Portal's upgrade named another fallback recipient, and its return credits that
  account.
- The live function charges a different fee, so the balance check reverts every callback.

**What limits it today.** Only the operator can activate, and only where the function exists. The guide
requires a canary, and the queue reads that prove the drain.

**Key insight.** A premature switch redirects only withdrawals whose own signer named another recipient. A
mismatched one is an outage, not a loss, because each input bounces.

## Outside this repository

Check these. This model assumes them and does not verify them.

- The Portal reports the disclosed org of the withdrawal being delivered, and zero otherwise.
- The Zone checks each return against the recipient org's deposit rules.
- `returnToZone` credits the fallback recipient of the active withdrawal, and from the same upgrade the
  Outbox requires that recipient to be the sender.
- The Portal bounces, and never queues or drops, a callback that its outflow limit or queue holds back.
- The pool enforces its oracle's freshness, and its owner admits only reviewed endpoints.
- Bridge accepts the endpoint as payer, and its governance controls the program's destinations and vaults.
- The operator's own signers and threshold.
- Each card key's scope, limit and expiry.

## Keeping this model current

Update this model in the same pull request as the change when you:

- add an endpoint, a product or a field to a route or instruction,
- change what the operator can call, or who can use a route,
- change a reference's scope, or how a return is made,
- add an approval or balance that stays between callbacks,
- change a control an **Enforced by** or **Enforced at** column cites.

Follow the same steps as the [Zone router model](zone-router.md#keeping-this-model-current).
