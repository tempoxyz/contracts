# Card spend threat model

Who can attack card spend on Tempo, where its trust boundaries are, and the invariants that must hold.
[Design](../spend/design.md) owns how card spend works, and [Bridge](../spend/bridge/design.md) and
[Rain](../spend/rain/README.md) own each provider. This page owns card spend's trust boundaries,
invariants and accepted risks, and the design pages link here for them. The
[Zone endpoints model](zone-endpoints.md) owns payments through the shared card endpoint, which reach the
same "TS" handler without a `CardSpender` or router.

**Covers**

- `src/spend/**` except `src/spend/providers/bridge/BridgeCardEndpoint.sol`, `src/interfaces/spend/**`
- `script/spend/**`
- `src/zone/ZoneRouter.sol` (Spend op), `src/zone/ZoneRouterFactory.sol`,
  `src/zone/spenders/SpenderAuth.sol`, `src/interfaces/zone/**`
- `vendor/**`, as code the covered contracts trust, not as code this model checks

## Problem

A card spend moves a cardholder's money to a provider's destination with no signature from the
cardholder. The provider holds an access key for each cardholder and sends every spend. A private spend
reaches the L1 as a Zone withdrawal whose callback data any Zone user can write. On the direct path the program moves funds
itself and asks the provider about destinations, vaults and pause. On the payout path the program calls
a target that checks those rules (`src/spend/CardSpender.sol`: `_check`, `_payout`,
`src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`,
`vendor/bridge/src/SpenderDelegator.sol`: `publicCall`).

So the contracts must keep three properties on their own: money goes only where the provider allows,
only from the payer's own funds, and only up to what the payer allowed. The provider approves the card
before the L1 settles, so a break pays the wrong party with the card already approved.

## Methodology

We follow Trail of Bits' TRAIL method
([Threat modeling the TRAIL of Bits way](https://blog.trailofbits.com/2025/02/28/threat-modeling-the-trail-of-bits-way/)):
goals, components, actors, trust domains, trust boundaries, the consequences of crossing each boundary,
and threat scenarios. From the boundaries we state [security invariants](#security-invariants), each
with the code that enforces it.

Every claim cites the code as `path`: `symbol`. Where a doc disagrees with the code, the model
follows the code. [Outside this repository](#outside-this-repository) lists the controls this model
assumes but cannot check, such as access-key limits and who holds each provider's roles.

We focus on seven risks:

1. A Zone user abuses the Spend path
2. A leaked provider key spends cardholders' funds
3. A provider's own contracts turn hostile
4. A hostile or broken Earn vault
5. The Zone operator withholds or bounces settlement
6. A rogue program or router reaches a Zone
7. A private spend reveals the cardholder

The first is the root risk. Callback data is untrusted, and risks 2, 5 and 6 reach the contracts
through the same path.

## State of the model

This model describes the code on `main`. Nothing in this repository detects or alerts on card spend
events.

## Goals

- **Custody.** Funds move only when a spend pays a destination its provider authorizes, from the
  payer's own funds.
- **Bounded input.** A private spend uses at most the `maxInput` the cardholder's Zone transaction
  set, and the rest goes back to that Zone.
- **Exact payment.** The destination receives exactly the spend's amount, or the spend reverts.
- **Immutability.** A program fixes its provider and router factory at deployment. Each router fixes
  its spender list at deployment (`src/spend/CardSpender.sol`: `constructor`,
  `src/zone/ZoneRouter.sol`: `constructor`).
- **Provider control.** The provider's contracts alone decide destinations, vaults and pause.
- **Privacy.** The L1 settlement of a private spend does not name the cardholder.

### Non-goals

- Duplicate protection. The provider removes duplicate spends off chain.
- Safety of a leaked access key, which spends up to its protocol limit.
- Settlement before approval. The provider's reserve covers a private spend that bounces.
- The providers' and the Zones runtime's own contracts, vendored unmodified. This model states what card
  spend assumes from them.
- Tempo Earn's accounting, which has its own [security model](../earn/architecture/security-and-privacy.md).

## Risks at a glance

| Threat                                            | Scenario                                                  | Invariants at stake                                                                                                                                                                                   |
| :------------------------------------------------ | :-------------------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| A Zone user abuses the Spend path                 | [1](#1-a-zone-user-abuses-the-spend-path)                 | `CARDSPEND-ROUTER-MESSENGER-ONLY`, `CARDSPEND-ROUTER-LISTED-SPENDER`, `CARDSPEND-PRIVATE-ROUTER-ONLY`, `CARDSPEND-PRIVATE-MAX-INPUT`, `CARDSPEND-PROGRAM-DESTINATION`, `CARDSPEND-PRIVATE-BASELINE`   |
| A leaked provider key spends cardholders' funds   | [2](#2-a-leaked-provider-key-spends-cardholders-funds)    | `CARDSPEND-PROGRAM-DESTINATION`, `CARDSPEND-PAY-PAYER-FUNDS`, `CARDSPEND-PROGRAM-PAUSE`                                                                                                               |
| A provider's own contracts turn hostile           | [3](#3-a-providers-own-contracts-turn-hostile)            | `CARDSPEND-PAYOUT-EXACT-INPUT`, `CARDSPEND-PAY-EXACT-AMOUNT`, `CARDSPEND-PRIVATE-MAX-INPUT`, `CARDSPEND-BRIDGE-CANONICAL-ID`, `CARDSPEND-BRIDGE-STORAGE-ISOLATED`, `CARDSPEND-PROGRAM-FIXED-PROVIDER` |
| A hostile or broken Earn vault                    | [4](#4-a-hostile-or-broken-earn-vault)                    | `CARDSPEND-PROGRAM-VAULT`, `CARDSPEND-EARN-MAX-SHARES`, `CARDSPEND-EARN-UNUSED-SHARES`, `CARDSPEND-PAY-EXACT-AMOUNT`                                                                                  |
| The Zone operator withholds or bounces settlement | [5](#5-the-zone-operator-withholds-or-bounces-settlement) | `CARDSPEND-ROUTER-SOURCE-ZONE`, `CARDSPEND-ROUTER-FEE-CAP`, `CARDSPEND-ROUTER-CHANGE-TO-ZONE`                                                                                                         |
| A rogue program or router reaches a Zone          | [6](#6-a-rogue-program-or-router-reaches-a-zone)          | `CARDSPEND-PROGRAM-NO-OWNER`, `CARDSPEND-PROGRAM-ADDRESS-COMMITS`, `CARDSPEND-PRIVATE-ROUTER-ONLY`, `CARDSPEND-ROUTER-LISTED-SPENDER`                                                                 |
| A private spend reveals the cardholder            | [7](#7-a-private-spend-reveals-the-cardholder)            | `CARDSPEND-PRIVACY-NO-HOLDER`, `CARDSPEND-PRIVACY-POOLED-DESTINATION`, `CARDSPEND-RAIN-PRIVATE-POOLED`                                                                                                |

## Components

[Design](../spend/design.md#components) lists the components. This model adds the parts they trust:

| Component                     | Role in this model                                                                                    | Code                                                                                                                                                                                                                                     |
| :---------------------------- | :---------------------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Program (`CardSpender`)       | Checks spends and input balances. Can retain a seed or stray tokens.                                  | `src/spend/CardSpender.sol`: `spend`, `spendFrom`, `_check`, `warm`                                                                                                                                                                      |
| `CardFactory`                 | Deploys programs at addresses fixed by ID, provider and router factory. Anyone can call it.           | `src/spend/CardFactory.sol`: `deploy`, `predict`                                                                                                                                                                                         |
| Provider contract             | Answers destination, vault and pause questions. Bridge also supplies the payout target and call data. | `src/spend/providers/bridge/BridgeProvider.sol`: `isAuthorizedDestination`, `isAllowedVault`, `paused`, `payoutTarget`, `payoutData`, `src/spend/providers/rain/RainProvider.sol`: `isAuthorizedDestination`, `isAllowedVault`, `paused` |
| Bridge clone and "TS" handler | The payout target for Bridge programs. Enforces Bridge's destinations, vaults and pause.              | `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`, `vendor/bridge/src/SpenderDelegator.sol`: `publicCall`                                                                                                                     |
| `ZoneRouter`                  | Takes one Zone's withdrawals, sends `maxInput` to a listed spender and returns any change.            | `src/zone/ZoneRouter.sol`: `onWithdrawalReceived`, `_handleSpend`                                                                                                                                                                        |
| `ZoneRouterFactory`           | Deploys routers at addresses fixed by mode and records their provenance.                              | `src/zone/ZoneRouterFactory.sol`: `deploy`, `predict`, `isRouter`                                                                                                                                                                        |
| Zone portal and messenger     | Process withdrawals, deliver callbacks from the source portal and accept encrypted change.            | `vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `processWithdrawals`, `deliverWithdrawal`, `depositEncrypted`, `vendor/tempo-zones/src/runtime/tempo/ZoneMessenger.sol`: `relayMessage`                                           |
| Vendored provider contracts   | Bridge's factory controls clone logic. Rain's beacon owner controls collateral logic.                 | `vendor/bridge/src/SpenderFactory.sol`: `implementation`, `_authorizeUpgrade`, `vendor/rain/contracts/RainCollateralBeacon.sol`: `updateImplementation`                                                                                  |

## Actors

| Actor                 | Capabilities                                                                                                              | Authority                                                                                                                                                                                                                                      |
| :-------------------- | :------------------------------------------------------------------------------------------------------------------------ | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Cardholder            | Owns the funds. Grants the provider access keys and can revoke them.                                                      | Tempo's access-key rules, outside this repository                                                                                                                                                                                              |
| Provider backend      | Holds the keys, sends every spend, pays gas, removes duplicates, sizes the change.                                        | Each key's scope and limit, outside this repository                                                                                                                                                                                            |
| Bridge admin          | Sets handler implementations by prefix, upgrades the factory and grants governance and pauser roles.                      | `vendor/bridge/src/SpenderFactory.sol`: `setSpenderHandler`, `_authorizeUpgrade`, `initialize`                                                                                                                                                 |
| Bridge governance     | Manages destinations, vaults, handler status and per-clone permissions. Unpauses the factory and grants the manager role. | `vendor/bridge/src/SpenderFactory.sol`: `updateSpenderDestination`, `governorCall`, `updateSpenderHandlerStatus`, `updateSpenderHandlerAllowlist`, `unpause`, `initialize`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `governorCall` |
| Bridge pauser         | Pauses the factory.                                                                                                       | `vendor/bridge/src/SpenderFactory.sol`: `pause`                                                                                                                                                                                                |
| Bridge manager        | Registers spender IDs on new or existing contracts and grants the debitor role.                                           | `vendor/bridge/src/SpenderFactory.sol`: `createSpender`, `createSpenderWithExistingContract`, `initialize`                                                                                                                                     |
| Bridge debitor        | Runs the pull pipeline through a handler that supports it, with a `from` it names. TS refuses it.                         | `vendor/bridge/src/SpenderFactory.sol`: `transferToDestination`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `transferToDestination`                                                                                                   |
| Rain factory owner    | Creates collateral and changes its controller.                                                                            | `vendor/rain/contracts/RainCollateralFactory.sol`: `createCollateralContract`, `updateController`                                                                                                                                              |
| Rain beacon owner     | Upgrades every collateral contract using that beacon.                                                                     | `vendor/rain/contracts/RainCollateralBeacon.sol`: `updateImplementation`                                                                                                                                                                       |
| Rain controller admin | Liquidates Rain collateral into the treasury.                                                                             | `vendor/rain/contracts/RainCollateralController.sol`: `liquidateAsset`, `_transferToTreasury`                                                                                                                                                  |
| Earn vault            | Prices and redeems shares for a spend. The provider must allow it.                                                        | `src/spend/CardSpender.sol`: `_redeem`, `_payDirectWithCallback`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_withdrawFromEarn`                                                                                                      |
| Zone operator         | Posts batches, processes queued withdrawals and pauses the portal.                                                        | `vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `submitBatch`, `processWithdrawals`, `pause`                                                                                                                                            |
| Zone admin            | Admits gateways and accounts, sets fees, pauses token deposits, manages pause guardians, pauses and resumes the portal.   | `vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `setGateway`, `setAllowedAccount`, `setZoneGasRate`, `setBouncebackGas`, `pauseDeposits`, `setPauseGuardian`, `pause`, `resume`                                                         |
| Zone pause guardian   | Pauses the portal while its pause capability remains active.                                                              | `vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `pause`, `_requireCapabilityActive`                                                                                                                                                     |
| Any Zone user         | Supplies the callback data for a withdrawal to a router the Zone permits.                                                 | `vendor/tempo-zones/src/runtime/interfaces/IZone.sol`: `requestWithdrawal`, `vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `deliverWithdrawal`, `vendor/tempo-zones/src/runtime/tempo/ZoneMessenger.sol`: `relayMessage`               |
| Any L1 account        | Calls `spend`, `warm` and `warmVault` on a program, `deploy` on both factories, and `warm` on a router.                   | `src/spend/CardSpender.sol`: `spend`, `warm`, `warmVault`, `src/spend/CardFactory.sol`: `deploy`, `src/zone/ZoneRouterFactory.sol`: `deploy`, `src/zone/ZoneRouter.sol`: `warm`                                                                |

## Trust domains and boundaries

### Trust domains

```mermaid
flowchart LR
  subgraph T1["Trusted to enforce checks"]
    CS["Program and provider adapters"]
    RT["ZoneRouter"]
    FA["CardFactory and ZoneRouterFactory"]
    RN["Zones runtime and access-key limits"]
  end
  subgraph T2["Trusted for some things"]
    PV["External provider contracts and roles"]
    PB["Provider backend"]
    EV["Allowed Earn vaults"]
    ZO["Zone operator, admin and pause guardians"]
  end
  subgraph T3["Trusted for nothing"]
    ZU["Any Zone user"]
    LA["Any L1 account"]
    CD["CardSpend and callback data"]
  end
  T3 --> T1
  T2 --> T1
```

| Domain                                   | Components                                                                        | Trusted to                                                                                            |
| :--------------------------------------- | :-------------------------------------------------------------------------------- | :---------------------------------------------------------------------------------------------------- |
| Covered contracts                        | Program, `CardFactory`, `ZoneRouter`, `ZoneRouterFactory`, provider contracts     | Enforce the invariants that cite them                                                                 |
| Tempo and Zones runtime                  | Access-key limits, Zone messenger, Zone portal, TIP-1022 registry                 | Deliver only real withdrawals from their Zone's portal, enforce key limits, resolve virtual addresses |
| Provider                                 | Bridge's factory and roles, Rain's factories, the provider backend                | Authorize only the provider's own destinations and vaults, and send only authorized spends            |
| Allowed Earn vaults                      | Vaults a provider allows                                                          | Burn no more than the shares asked and send exactly the assets asked                                  |
| Zone operator, admin and pause guardians | Sequencer, pause guardians, fees, admissions                                      | Post batches, keep the portal available, and admit only routers whose spenders are released programs  |
| Untrusted                                | Any Zone user or L1 account, `CardSpend`, callback data, `ref`, `destinationHint` | Nothing                                                                                               |

### Trust boundaries

```mermaid
flowchart LR
  ZU["Zone user"] -->|"callback data"| RT["ZoneRouter"]
  MS["Zone messenger"] -->|"onWithdrawalReceived"| RT
  RT -->|"maxInput, spendFrom"| CS["Program"]
  CA["Cardholder account"] -->|"approve, spend"| CS
  CS -->|"direct authorization, vault, pause"| PV["Provider contract"]
  CS -->|"payout"| PT["Bridge clone"]
  CS -->|"withdrawExact or public direct callback"| EV["Earn vault"]
  PT -->|"withdrawExact"| EV
  CS -->|"amount"| DS["Destination"]
  RT -->|"encrypted change"| PO["Zone portal"]
  PB["Provider backend"] -.->|"change size, dedupe"| RT
```

A solid arrow is a crossing the covered code checks. The dotted one only the provider's backend checks.

| Boundary                     | What happens                                                                                                                                                                                                                        | Enforced by                                                                                  | Consequences                                                                           |
| :--------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------- |
| Messenger to router          | The messenger delivers a withdrawal and its callback.                                                                                                                                                                               | `CARDSPEND-ROUTER-MESSENGER-ONLY`, `CARDSPEND-ROUTER-SOURCE-ZONE`                            | A forged callback pays out tokens no Zone sent.                                        |
| Zone user to router          | Any Zone user picks the spender, `maxInput`, the spend and the change return.                                                                                                                                                       | `CARDSPEND-ROUTER-LISTED-SPENDER`, `CARDSPEND-PRIVATE-MAX-INPUT`                             | An unlisted spender or uncapped input takes the whole withdrawal.                      |
| Router to program            | The router transfers `maxInput` and calls `spendFrom`.                                                                                                                                                                              | `CARDSPEND-PRIVATE-ROUTER-ONLY`, `CARDSPEND-PRIVATE-BASELINE`, `CARDSPEND-PRIVATE-ONE-INPUT` | A caller that is not a router spends the program's seed or claims input it never sent. |
| Cardholder to program        | The cardholder's account approves and calls `spend`.                                                                                                                                                                                | `CARDSPEND-PAY-PAYER-FUNDS`, `CARDSPEND-PROGRAM-OWN-SPEND`                                   | A spend draws on funds that are not the caller's.                                      |
| Program to provider contract | Direct spends ask about destination, vault and pause. Payout spends leave these checks to the target (`src/spend/CardSpender.sol`: `_check`).                                                                                       | `CARDSPEND-PROGRAM-DESTINATION`, `CARDSPEND-PROGRAM-VAULT`, `CARDSPEND-PROGRAM-PAUSE`        | A wrong answer pays a destination the provider never meant.                            |
| Program to payout target     | The program approves the clone and calls it as the payer.                                                                                                                                                                           | `CARDSPEND-PAYOUT-EXACT-INPUT`, `CARDSPEND-PAY-EXACT-AMOUNT`                                 | A replaced target keeps input or pays short.                                           |
| Program to vault             | The program uses `withdrawExact` except on a direct public spend from a vault that advertises `withdrawExactWithCallback` (`src/spend/CardSpender.sol`: `_payDirect`, `_hasWithdrawCallback`, `_payDirectWithCallback`, `_redeem`). | `CARDSPEND-EARN-MAX-SHARES`, `CARDSPEND-EARN-UNUSED-SHARES`                                  | The payer loses more shares than they allowed.                                         |
| Payout target to vault       | The TS handler redeems through `withdrawExact` (`src/spend/providers/bridge/SpenderTempoSpend.sol`: `_withdrawFromEarn`).                                                                                                           | `CARDSPEND-PROGRAM-VAULT`, `CARDSPEND-EARN-MAX-SHARES`                                       | The payout can use an unauthorized vault or take too many shares.                      |
| Router to portal             | The router returns the change as an encrypted deposit.                                                                                                                                                                              | `CARDSPEND-ROUTER-CHANGE-TO-ZONE`, `CARDSPEND-ROUTER-FEE-CAP`                                | Change leaves the Zone or a raised fee eats it.                                        |
| Vault to balance view        | The program and TS handler add the vault's `previewRedeem` quote to the balance view (`src/spend/CardSpender.sol`: `availableBalance`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `availableBalance`, `_vaultValue`).      | No independent price check                                                                   | An overstated value makes the provider approve spends the funds cannot cover.          |

### Some dangerous assumptions

| This observation                             | Does not guarantee                                                                                                                                                                                                              |
| :------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| A `CardSpent`, `InputSpent` or `Spent` event | That a spend was authorized or is not a duplicate. Anyone can emit one with any `ref`.                                                                                                                                          |
| The Zone receipt for a withdrawal            | That the spend settles on the L1. It can still bounce.                                                                                                                                                                          |
| A program at a `CardFactory` address         | That its provider is legitimate. Anyone can deploy a program over any provider.                                                                                                                                                 |
| `BridgeProvider` authorizes a destination    | That it is pooled. The TS handler checks the same destination list for public and private spends (`src/spend/providers/bridge/BridgeProvider.sol`: `payoutData`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`). |
| The provider's contracts today               | Their behavior tomorrow. Bridge's factory and Rain's collateral beacon are upgradeable.                                                                                                                                         |
| The factory is paused                        | That Bridge governance can remove a destination or disallow a vault. Those calls revert while paused (`vendor/bridge/src/SpenderFactory.sol`: `updateSpenderDestination`, `governorCall`).                                      |

## Security invariants

_What must always be true?_

IDs follow the `<SYSTEM>-<AREA>-<NAME>` scheme as `CARDSPEND-<AREA>-<NAME>`. Keep them stable.
**Enforced at** names the code that enforces each invariant, or where it must. It describes the
control, not whether it works.

| Criticality | Meaning                                                                                            |
| :---------- | :------------------------------------------------------------------------------------------------- |
| 🔴 **CRIT** | One break pays an outsider from any cardholder's funds, or changes a program's provider or callers |
| 🟡 **HIGH** | One spend's value or change is lost, or one cardholder's funds or privacy are exposed              |
| 🟢 **MED**  | A spend fails or costs more, but no value moves to the wrong party                                 |

### Program

| ID                                  | Assertion                                                                                                                                  | Crit | Enforced at                                                                                                                                                                                                                                                                                                               | Impact                                                                      |
| :---------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------- | :--- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | :-------------------------------------------------------------------------- |
| `CARDSPEND-PROGRAM-OWN-SPEND`       | A program pays only a spend that names it.                                                                                                 | 🟡   | `src/spend/CardSpender.sol`: `_check`                                                                                                                                                                                                                                                                                     | A spend for one program pays through another.                               |
| `CARDSPEND-PROGRAM-FIXED-PROVIDER`  | A program's provider and router factory never change.                                                                                      | 🔴   | `src/spend/CardSpender.sol`: `constructor`                                                                                                                                                                                                                                                                                | Someone swaps the rules under live cardholder keys.                         |
| `CARDSPEND-PROGRAM-ADDRESS-COMMITS` | A program's address commits to its ID, provider and router factory.                                                                        | 🟡   | `src/spend/CardFactory.sol`: `predict`, `deploy`                                                                                                                                                                                                                                                                          | A program with another provider takes a known address.                      |
| `CARDSPEND-PROGRAM-DESTINATION`     | A spend pays only a destination its provider authorizes for that payer, token and path.                                                    | 🔴   | `src/spend/CardSpender.sol`: `_check`, `_payout`, `src/spend/providers/rain/RainProvider.sol`: `isAuthorizedDestination`, `src/spend/providers/bridge/BridgeProvider.sol`: `payoutData`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`                                                                     | Any caller pays any address.                                                |
| `CARDSPEND-PROGRAM-PAUSE`           | A spend pays nothing while the provider reports paused.                                                                                    | 🟡   | `src/spend/CardSpender.sol`: `_check`, `paused`, `src/spend/providers/bridge/BridgeProvider.sol`: `paused`, `vendor/bridge/src/SpenderDelegator.sol`: `publicCall`, `vendor/bridge/src/spenders/SpenderBase.sol`: `_getSpenderHandler`, `vendor/bridge/src/SpenderFactory.sol`: `getSpenderHandlerWithCheckedPermissions` | The provider cannot stop spends in an incident.                             |
| `CARDSPEND-PROGRAM-VAULT`           | A spend redeems only from a vault the provider allows, and only into that vault's asset.                                                   | 🔴   | `src/spend/CardSpender.sol`: `_check`, `_redeem`, `_revertNotCredited`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`                                                                                                                                                                                      | A vault of the caller's choice decides where value goes.                    |
| `CARDSPEND-PROGRAM-NOT-SELF`        | A program never pays itself.                                                                                                               | 🟢   | `src/spend/CardSpender.sol`: `_check`, `_payee`                                                                                                                                                                                                                                                                           | A spend inflates the baseline it measures input against.                    |
| `CARDSPEND-PRIVATE-NOT-ROUTER`      | A private spend never pays its calling router, including through a virtual alias.                                                          | 🟡   | `src/spend/CardSpender.sol`: `_check`, `_payee`                                                                                                                                                                                                                                                                           | Redeemed assets stay outside the router's input-token cleanup.              |
| `CARDSPEND-PROGRAM-NO-OWNER`        | The program, its provider adapter, the `CardFactory` and a router have no administrative entry points to reconfigure, pause or sweep them. | 🔴   | `src/spend/CardSpender.sol`: `constructor`, `src/spend/CardFactory.sol`: `constructor`, `deploy`, `src/spend/providers/rain/RainProvider.sol`: `constructor`, `src/spend/providers/bridge/BridgeProvider.sol`: `constructor`, `src/zone/ZoneRouter.sol`: `constructor`                                                    | One key changes the rules or takes the balance of every program it reaches. |

### Providers

| ID                                  | Assertion                                                                                           | Crit | Enforced at                                                                                                                                                                             | Impact                                                                  |
| :---------------------------------- | :-------------------------------------------------------------------------------------------------- | :--- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :---------------------------------------------------------------------- |
| `CARDSPEND-BRIDGE-CANONICAL-ID`     | The TS handler pays only for the spender ID its clone was created with.                             | 🔴   | `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_isCanonical`, `_spend`                                                                                                            | A manager adds destinations to a live program with a second ID.         |
| `CARDSPEND-BRIDGE-VAULT-GOVERNANCE` | Only Bridge governance allows a vault for TS.                                                       | 🔴   | `src/spend/providers/bridge/SpenderTempoSpend.sol`: `governorCall`, `vendor/bridge/src/spenders/SpenderBase.sol`: `managerCall`, `vendor/bridge/src/SpenderFactory.sol`: `governorCall` | A manager routes redeemed value through any vault.                      |
| `CARDSPEND-BRIDGE-PIPELINE-OFF`     | TS moves nothing through Bridge's pull pipeline.                                                    | 🟡   | `src/spend/providers/bridge/SpenderTempoSpend.sol`: `transferToDestination`, `transferToDestinationStrict`                                                                              | A debitor pulls without a per-spend approval.                           |
| `CARDSPEND-BRIDGE-STORAGE-ISOLATED` | The TS handler's storage cannot collide with the clone's storage.                                   | 🟡   | `src/spend/providers/bridge/SpenderTempoSpend.sol`: `SpenderTempoSpendStorageLib`                                                                                                       | A handler write corrupts the clone's beacon or another handler's state. |
| `CARDSPEND-RAIN-COLLATERAL`         | A Rain spend pays only a collateral contract Rain's factory created.                                | 🔴   | `src/spend/providers/rain/RainProvider.sol`: `constructor`, `isAuthorizedDestination`, `isRainCollateral`                                                                               | A spend pays a contract that only looks like collateral.                |
| `CARDSPEND-RAIN-OWN-COLLATERAL`     | A public Rain spend to a non-pooled collateral pays only one the payer owns and solely administers. | 🟡   | `src/spend/providers/rain/RainProvider.sol`: `isAuthorizedDestination`, `_owner`, `_isSoleAdmin`                                                                                        | A cardholder funds collateral someone else can withdraw.                |
| `CARDSPEND-RAIN-PRIVATE-POOLED`     | A private Rain spend pays only collateral in the program's pooled set.                              | 🟡   | `src/spend/providers/rain/RainProvider.sol`: `constructor`, `isAuthorizedDestination`, `isProgramCollateral`                                                                            | A private spend funds, and names, one cardholder's collateral.          |

### Payment

| ID                             | Assertion                                                                                                                                                                                  | Crit | Enforced at                                                                                                                                                                                                                                       | Impact                                                                            |
| :----------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :--- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | :-------------------------------------------------------------------------------- |
| `CARDSPEND-PAY-EXACT-AMOUNT`   | A settled spend increases the payee's balance of the payment token by exactly the spend amount.                                                                                            | 🔴   | `src/spend/CardSpender.sol`: `spend`, `spendFrom`, `_payee`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`, `_payee`                                                                                                               | A short payment looks settled.                                                    |
| `CARDSPEND-PAY-PAYER-FUNDS`    | A public spend pays only from its caller's tokens and shares.                                                                                                                              | 🔴   | `src/spend/CardSpender.sol`: `_payDirect`, `earnWithdrawCallback`, `_payThroughPublic`                                                                                                                                                            | One cardholder's spend draws on another's funds.                                  |
| `CARDSPEND-PAYOUT-EXACT-INPUT` | A payout target uses exactly the stablecoin part and at most the share cost the program quoted.                                                                                            | 🔴   | `src/spend/CardSpender.sol`: `_payThroughPublic`, `spendFrom`                                                                                                                                                                                     | A replaced target keeps the rest of the input.                                    |
| `CARDSPEND-EARN-MAX-SHARES`    | A spend from Earn takes no more than `maxShares` from the payer when it is set.                                                                                                            | 🟡   | `src/spend/CardSpender.sol`: `_payDirect`, `earnWithdrawCallback`, `_payThroughPublic`, `_spendDirect`, `spendFrom`, `src/earn/core/EarnVault.sol`: `_withdrawExactFrom`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_withdrawFromEarn` | A price move costs more shares than allowed.                                      |
| `CARDSPEND-EARN-UNUSED-SHARES` | Public spends return unused shares to the payer and revert unless the payer receives the exact refund. Private spends return unused shares to the router for its encrypted change deposit. | 🟡   | `src/spend/CardSpender.sol`: `_payDirect`, `_payDirectWithCallback`, `_payThroughPublic`, `_refund`, `spendFrom`, `src/zone/ZoneRouter.sol`: `_handleSpend`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_withdrawFromEarn`, `_refund`   | A receive policy diverts a public refund into custody the program cannot recover. |
| `CARDSPEND-NO-REENTRY`         | Neither spend entry point can be called again during a spend. Only the vault of a direct public spend can call `earnWithdrawCallback`, once.                                               | 🟡   | `src/spend/CardSpender.sol`: `spend`, `spendFrom`, `nonReentrant`, `_payDirectWithCallback`, `earnWithdrawCallback`                                                                                                                               | A token or vault callback pays twice from one input.                              |

### Private spend

| ID                              | Assertion                                                                                              | Crit | Enforced at                                                                                                                                                                                                    | Impact                                       |
| :------------------------------ | :----------------------------------------------------------------------------------------------------- | :--- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------- |
| `CARDSPEND-PRIVATE-ROUTER-ONLY` | Only a router the program's router factory deployed, whose mode lists the program, calls `spendFrom`.  | 🔴   | `src/spend/CardSpender.sol`: `spendFrom`, `src/zone/spenders/SpenderAuth.sol`: `isListedRouter`, `src/zone/ZoneRouterFactory.sol`: `deploy`, `isRouter`, `src/zone/ZoneRouter.sol`: `constructor`, `isSpender` | Anyone claims input they never sent.         |
| `CARDSPEND-PRIVATE-MAX-INPUT`   | A private spend uses at most `maxInput`.                                                               | 🔴   | `src/zone/ZoneRouter.sol`: `_handleSpend`, `src/spend/CardSpender.sol`: `spendFrom`                                                                                                                            | The spender takes the cardholder's change.   |
| `CARDSPEND-PRIVATE-BASELINE`    | A program ends a private spend at its pre-transfer balance of the input token.                         | 🟡   | `src/spend/CardSpender.sol`: `spendFrom`                                                                                                                                                                       | Input stays behind, or the seed is spent.    |
| `CARDSPEND-PRIVATE-ONE-INPUT`   | `spendFrom` takes one input token: the stablecoin, or the EarnShare of the vault that funds all of it. | 🟢   | `src/spend/CardSpender.sol`: `spendFrom`                                                                                                                                                                       | A mismatched token passes through unchecked. |
| `CARDSPEND-PRIVATE-MUST-SPEND`  | A private spend whose spender consumes nothing, or hands back more than it was sent, does not settle.  | 🟢   | `src/spend/CardSpender.sol`: `spendFrom`, `src/zone/ZoneRouter.sol`: `_handleSpend`                                                                                                                            | A spend looks settled when nothing paid.     |

### Router

| ID                                | Assertion                                                                                           | Crit | Enforced at                                                                                                                                  | Impact                                            |
| :-------------------------------- | :-------------------------------------------------------------------------------------------------- | :--- | :------------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------ |
| `CARDSPEND-ROUTER-MESSENGER-ONLY` | Only the Zone messenger starts a callback.                                                          | 🔴   | `src/zone/ZoneRouter.sol`: `_validateWithdrawal`                                                                                             | Anyone forges a withdrawal.                       |
| `CARDSPEND-ROUTER-SOURCE-ZONE`    | A callback settles only from the router's Zone, through that Zone's portal.                         | 🔴   | `src/zone/ZoneRouter.sol`: `constructor`, `onWithdrawalReceived`, `_validateWithdrawal`                                                      | Another Zone's users spend through this router.   |
| `CARDSPEND-ROUTER-LISTED-SPENDER` | A Spend reaches only a spender fixed when the router was deployed.                                  | 🔴   | `src/zone/ZoneRouter.sol`: `constructor`, `isSpender`, `_handleSpend`                                                                        | A Zone user names a spender that keeps the input. |
| `CARDSPEND-ROUTER-CHANGE-TO-ZONE` | The change goes back only through the source Zone's portal, as an encrypted deposit.                | 🔴   | `src/zone/ZoneRouter.sol`: `_handleSpend`                                                                                                    | The change leaves the Zone.                       |
| `CARDSPEND-ROUTER-FEE-CAP`        | The deposit fee on change is at most `maxDepositFee`.                                               | 🟢   | `src/zone/ZoneRouter.sol`: `_handleSpend`, `_checkDepositFee`, `vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `_collectDepositFunds` | A raised fee eats the change.                     |
| `CARDSPEND-ROUTER-EMPTY`          | After a callback, the router holds exactly the input balance it held before the withdrawal arrived. | 🟡   | `src/zone/ZoneRouter.sol`: `onWithdrawalReceived`, `_handleSpend`, `_requireBalance`                                                         | Input left in the router is lost.                 |

### Privacy

| ID                                     | Assertion                                                                                                                    | Crit | Enforced at                                                                                                                                                                                                                         | Impact                                        |
| :------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------- | :--- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :-------------------------------------------- |
| `CARDSPEND-PRIVACY-NO-HOLDER`          | The program, TS handler and router do not record the cardholder as payer or record the Zone `senderTag` for a private spend. | 🟡   | `src/spend/CardSpender.sol`: `spendFrom`, `CardSpent`, `InputSpent`, `src/zone/ZoneRouter.sol`: `onWithdrawalReceived`, `_handleSpend`, `Spent`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`, `TempoSpendExecuted` | Private spends link to cardholders on the L1. |
| `CARDSPEND-PRIVACY-POOLED-DESTINATION` | A private spend pays only a destination the program shares across cardholders.                                               | 🟡   | `src/spend/providers/rain/RainProvider.sol`: `constructor`, `isAuthorizedDestination`, `isProgramCollateral`. Bridge governance and Rain deployment configuration are outside this repository.                                      | The destination names the cardholder.         |

## Accepted risks

The design accepts these risks. They are decisions, not gaps.

- **A leaked Zone key.** It can withdraw a cardholder's Zone balance, up to the key's limit, to any
  address in an open Zone or any admitted account in a closed-loop Zone, and it chooses where the change
  goes. Bridge uses one key per program, so one leak reaches every cardholder of that program.
- **Standing outbox approvals.** A Zone key's `approve` and `requestWithdrawal` scopes are separate, and
  only `approve` counts against its limit. A key that approves in one period and withdraws in the next
  can take up to twice its periodic limit, and another key with `requestWithdrawal` on the same account
  can use an approval it did not make. Bridge sends both calls in one transaction for the exact amount;
  removing the need for the approval needs an outbox or scope change outside this repository.
- **One base unit left approved.** A public spend sets the cardholder's allowance to the program back to
  1 base unit of each token it approved, never 0, so the allowance slot is not created again on the next
  spend ([design](../spend/design.md#flows)). `spend` pulls only from its caller
  (`src/spend/CardSpender.sol`: `_payDirect`, `_payThroughPublic`), so only a transaction from the
  cardholder's own account can use that unit, and the key's limit counted it when it was approved.
- **Seed units held between spends.** Deployment sends 1 base unit of each token a router, its
  SendSpenders and a program handle, so a callback does not create their balance slots again
  ([deployment](../deployment/deployment.md)). A program measures a private spend against its balance
  before the router's transfer (`CARDSPEND-PRIVATE-BASELINE`) and the router a callback against its
  balance before it (`CARDSPEND-ROUTER-EMPTY`), so the seed never pays a spend and no spend can leave
  input behind. At worst a seed is lost, and later callbacks pay to create the slot again.
- **A leaked public key.** It can spend a cardholder's funds, up to the key's limit, only to the
  program's destinations: its scope names the program's `spend`.
- **No on-chain idempotency.** The provider removes duplicate spends off chain, by its own reference.
- **Approval before settlement.** [Bridge's integration design](../spend/bridge/bridge-integration.md#after-approval-private-settlement)
  assumes approval on the Zone receipt and a reserve for failed settlement. If the L1 callback fails,
  the portal queues the full withdrawal for return to the Zone
  (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `_processWithdrawal`, `_enqueueBounceBack`).
  Known ways an approved spend can fail to settle:
  - **Liquidity.** `availableBalance` values shares and reserves nothing. A spend can exceed the vault's
    withdrawable liquidity, or lose it to a redemption the cardholder queues ahead of it in the same Zone,
    makes on the L1 before it settles, or to another spend against the same buffer, by the same
    cardholder or another.
  - **Ordering.** On a Zone that permits arbitrary callback targets, an earlier withdrawal in the same
    `processWithdrawals` can run an L1 operation first. On a Veda engine, an earlier operation in the same
    transaction can pin and then move the Accountant rate (`RateChangedWithinTransaction`).
  - **Fees and gas.** A higher L1 base fee raises the bounce-back fee above the change's margin
    (the portal's `DepositTooSmall`), and a venue's gas can rise past the callback's budget.
  - **Provider governance in flight.** The pauser pauses the factory. Governance disables the "TS"
    handler, removes the destination or disallows the vault. The admin replaces the handler
    (`vendor/bridge/src/SpenderFactory.sol`: `pause`, `updateSpenderHandlerStatus`,
    `updateSpenderDestination`, `setSpenderHandler`, `src/spend/providers/bridge/SpenderTempoSpend.sol`:
    `governorCall`).
  - **Zone administration in flight.** The admin pauses deposits for the return token, raises the
    deposit fee or `bouncebackGas`, or removes an admission the router or refund recipient needs
    (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `pauseDeposits`, `setZoneGasRate`,
    `setBouncebackGas`, `setGateway`, `setAllowedAccount`, `_deposit`). The return's encryption key
    can also expire (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `isEncryptionKeyValid`).
  - **Policies and venues.** A TIP-403 administrator blocks a participant in the settlement; an Earn venue
    stops servicing withdrawals; the value per share falls past `maxShares` or the input; or the vault's
    engine or fees change between approval and settlement.
- **A reference does not prove authorization.** The caller chooses the public `ref`
  (`src/spend/CardSpender.sol`: `spend`, `spendFrom`). A single portal transaction can process
  multiple callbacks and emits `WithdrawalProcessed` after each one
  (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `processWithdrawals`, `_processWithdrawal`).
  Bridge's [reconciliation design](../spend/bridge/bridge-integration.md#after-approval-private-settlement)
  matches events within a callback's log segment, not by transaction or reference alone.
- **Stray tokens.** Tokens sent to a router outside a callback cannot be recovered. Tokens sent to a
  program outside a spend stay there as its baseline, which no spend touches.
- **Immutable programs.** A program has no pause of its own. Its provider, router factory and any payout
  target are fixed at deployment (`src/spend/CardSpender.sol`: `constructor`, `paused`). Bridge
  governance can change the vault allowlist without replacing the program
  (`src/spend/providers/bridge/SpenderTempoSpend.sol`: `governorCall`).
- **Provider decisions.** The program relies on provider destination policy (`CARDSPEND-PROGRAM-DESTINATION`).
  Bridge can upgrade its spender factory and Rain can upgrade its collateral logic
  (`vendor/bridge/src/SpenderFactory.sol`: `_authorizeUpgrade`,
  `vendor/rain/contracts/RainCollateralBeacon.sol`: `updateImplementation`). Rain's controller admin
  can liquidate collateral (`vendor/rain/contracts/RainCollateralController.sol`: `liquidateAsset`).
- **Bridge privacy rests on governance.** Public and private spends share the same destination list
  (`CARDSPEND-PRIVACY-POOLED-DESTINATION`).
- **Rain public spends.** A public spend into a cardholder's own collateral names the cardholder, as any
  public spend does. With `POOLED_ACCEPTS_PUBLIC` set, anyone may fund pooled collateral, which costs
  them and credits nobody until Rain or the partner attributes it off chain.
- **No Rain pause.** Rain reports no pause (`src/spend/providers/rain/RainProvider.sol`: `paused`).
  Its key-revocation process is outside this repository.
- **Unreadable vaults.** A vault that cannot report its asset, shares or redemption value makes
  `availableBalance` report the stablecoin alone.

## Threat scenarios

### 1. A Zone user abuses the Spend path

**What it means.** Any Zone user sends a withdrawal to a router with callback data they wrote, trying to
pay an address the provider never authorized, take more than they put in, or spend the program's seed.

**How it can happen**

```
Zone user writes callback data
    → the messenger delivers it to the router
    → the router sends maxInput to a listed spender
    → the program asks its provider and pays a destination
```

- The user names any listed spender and any `CardSpend`: another program, an unauthorized destination,
  a vault the provider does not allow, or `maxInput` above the amount (`src/zone/ZoneRouter.sol`: `_handleSpend`).
- The user names `SendSpender` where a router lists it. It uses the withdrawal to pay a recipient
  the user chooses, subject to its own recipient checks
  (`src/zone/spenders/SendSpender.sol`: `spendFrom`, `_spendFrom`).
- The user chooses a nonzero `refundRecipient`. Before accepting change, the portal checks whether that
  address passes the Zone's admission and token recipient rules. If the Zone later rejects the queued
  change deposit, the portal refunds that address after any collected bounce-back fee or records a pending
  refund if delivery fails (`src/zone/ZoneRouter.sol`: `_handleSpend`,
  `vendor/tempo-zones/src/runtime/interfaces/IZone.sol`: `enqueueDepositBounceBack`,
  `vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `_deposit`, `_processDepositBounceBack`).

```mermaid
sequenceDiagram
  participant Eve as Eve (Zone user)
  participant M as Zone messenger
  participant R as ZoneRouter
  participant C as Program
  participant P as Provider contract
  Eve->>M: withdrawal with crafted callback
  M->>R: onWithdrawalReceived
  R->>R: listed spender, maxInput within amount
  R->>C: transfer maxInput, spendFrom
  C->>C: listed router, own program, one input token
  C->>P: direct authorization, or payout through target
  C-->>R: revert, or pay exactly amount and return the rest
```

The direct path checks the provider's destination view. Bridge checks authorization in its TS handler
(`src/spend/CardSpender.sol`: `_check`, `_payout`,
`src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`).

**What limits it today.** The router takes callbacks only from the messenger for its own Zone and only to
listed spenders, and caps input by balance. The program accepts only its own routers, pays only what its
provider authorizes, and ends at its baseline.

**Key insight.** The callback data is attacker-controlled, so every check that matters sits in code. Through
a program, a Zone user's own withdrawal can pay only a provider destination, from their own funds. The
leaked-key and rogue-router scenarios inherit these limits and nothing more.

### 2. A leaked provider key spends cardholders' funds

**What it means.** Someone gets a provider's access key or Zone key for a program and spends from every
cardholder who granted it.

**How it can happen**

- The Zone key's scope names the outbox, which cannot pin a recipient, so it withdraws to any L1 address
  in an open Zone, or any admitted account in a closed-loop Zone. It never touches the program.
- Tempo enforces the public key's `program.spend` scope and limit outside this repository. The spend
  still checks destination policy (`CARDSPEND-PROGRAM-DESTINATION`).
- Bridge uses one key per program, so one leak reaches every cardholder of that program.

**What limits it today.** Tempo enforces key limits, expiry and revocation outside this repository.
Public spends draw from the caller and check destination policy (`CARDSPEND-PAY-PAYER-FUNDS`,
`CARDSPEND-PROGRAM-DESTINATION`). Bridge can pause its programs (`CARDSPEND-PROGRAM-PAUSE`).
Rain reports no pause (`src/spend/providers/rain/RainProvider.sol`: `paused`).

**Key insight.** A leaked Zone key can bypass the program by requesting a plain withdrawal. The portal
still checks its pause and recipient policy (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`:
`processWithdrawals`, `whenNotPaused`, `_processWithdrawal`, `_isAllowed`, `_tryTransfer`). A leaked
public key remains subject to
provider-authorized destinations (`src/spend/CardSpender.sol`: `_check`,
`src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`).

### 3. A provider's own contracts turn hostile

**What it means.** A provider's roles, upgradeable contracts or payout target change what a program pays,
or where.

**How it can happen**

- **Bridge admin.** Sets the implementation behind a handler prefix. Governance sets its status and
  which clones can use a gated handler (`vendor/bridge/src/SpenderFactory.sol`: `setSpenderHandler`,
  `updateSpenderHandlerStatus`, `updateSpenderHandlerAllowlist`). A handler runs in the clone, which
  holds standing approvals from the program (`vendor/bridge/src/SpenderDelegator.sol`: `_delegate`,
  `src/spend/CardSpender.sol`: `warm`, `_payout`).
- **Bridge governance.** Authorizes a destination it controls, or allows a vault whose `withdrawExact`
  sends value elsewhere (`vendor/bridge/src/SpenderFactory.sol`: `updateSpenderDestination`,
  `governorCall`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `governorCall`).
- **Bridge manager.** Registers a second spender ID on a live clone or grants the debitor role.
  A debitor can use the pull pipeline through a handler that supports it
  (`vendor/bridge/src/SpenderFactory.sol`: `initialize`, `createSpenderWithExistingContract`,
  `transferToDestination`, `vendor/bridge/src/spenders/SpenderTempoEarnWithFallback.sol`: `transferToDestination`).
- **Rain beacon owner.** Replaces collateral logic, including its admin and owner answers
  (`vendor/rain/contracts/RainCollateralBeacon.sol`: `updateImplementation`).
- **Rain factory owner.** Replaces the controller authorized to withdraw from collateral
  (`vendor/rain/contracts/RainCollateralFactory.sol`: `updateController`,
  `vendor/rain/contracts/RainCollateral.sol`: `_getController`, `withdrawAsset`).

**What limits it today.** The program checks the outcome of every payout: the destination got exactly
the amount, and the target used exactly the stablecoin and at most the quoted share cost
(`CARDSPEND-PAY-EXACT-AMOUNT`, `CARDSPEND-PAYOUT-EXACT-INPUT`). TS pays only its clone's own ID,
and only Bridge governance allows vaults (`CARDSPEND-BRIDGE-CANONICAL-ID`,
`CARDSPEND-BRIDGE-VAULT-GOVERNANCE`). The program's provider never changes
(`CARDSPEND-PROGRAM-FIXED-PROVIDER`). Role assignments and timelocks are outside this repository.

**Key insight.** The program bounds what a provider can take, not where the provider sends it. Bridge
governance controls its destination list. Rain's factory owner controls which collateral
contracts the factory creates, and the beacon owner controls their logic
(`vendor/bridge/src/SpenderFactory.sol`: `updateSpenderDestination`,
`vendor/rain/contracts/RainCollateralFactory.sol`: `createCollateralContract`,
`vendor/rain/contracts/RainCollateralBeacon.sol`: `updateImplementation`).

### 4. A hostile or broken Earn vault

**What it means.** A vault the provider allows misprices shares, misreports what it burned, or overstates
a balance.

**How it can happen**

- The vault quotes a high `previewWithdraw`, so a spend takes more shares (`src/spend/CardSpender.sol`: `_payDirect`).
- The vault misreports what it burned. Direct public spends and the TS handler measure unspent shares
  by balance instead of reading the vault's report (`src/spend/CardSpender.sol`: `_payDirect`,
  `_payDirectWithCallback`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_withdrawFromEarn`).
- The vault overstates `previewRedeem`, so `availableBalance` overstates what a cardholder can spend
  (`src/spend/CardSpender.sol`: `availableBalance`).

**What limits it today.** Public spends check the share quote or callback request against a nonzero
`maxShares` (`src/spend/CardSpender.sol`: `_payDirect`, `_payThroughPublic`, `earnWithdrawCallback`).
Direct private spends pass the lower of `maxInput` and a nonzero `maxShares` to the vault
(`src/spend/CardSpender.sol`: `_spendDirect`, `_redeem`). The `EarnVault` implementation enforces
that cap (`src/earn/core/EarnVault.sol`: `_withdrawExactFrom`). The destination balance check requires
exact payment. Private spends measure input consumed by balance (`src/spend/CardSpender.sol`: `spend`,
`spendFrom`). Bridge's deploy script checks that the vault's engine advertises exact withdrawals and redeem previews
(`script/spend/bridge/deploy/ProgramCalls.s.sol`: `calls`,
`script/spend/bridge/deploy/ProgramChecks.sol`: `supportsEarnSpend`).

**Key insight.** The program checks the destination's balance, not the vault's report. On the public
path it bounds what the payer loses by the quote or callback request and measures the refund by balance
(`src/spend/CardSpender.sol`: `spend`, `_payDirect`, `_payDirectWithCallback`,
`earnWithdrawCallback`, `_payThroughPublic`).

### 5. The Zone operator withholds or bounces settlement

**What it means.** After the provider approves cards on Zone receipts, an off-chain assumption, the
operator delays batches or withdrawal processing, or the admin raises fees or pauses deposits
(`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `submitBatch`, `processWithdrawals`,
`setZoneGasRate`, `setBouncebackGas`, `pauseDeposits`).

**How it can happen**

- The admin, a sequencer or a pause guardian pauses the portal. This stops deposits and withdrawal
  processing, including zero-change spends and queued deposit bounce-backs
  (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `pause`, `whenNotPaused`, `depositEncrypted`,
  `processWithdrawals`, `_processDepositBounceBack`). The pause expires after 30 days unless the admin resumes earlier. Effective
  abdication of the pause capability prevents new pauses
  (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `PAUSE_DURATION`, `pause`, `paused`,
  `resume`, `abdicate`, `_requireCapabilityActive`).
- When a spend leaves nonzero change, a deposit fee above `maxDepositFee` reverts the callback in the
  router, and deposits turned off, a paused portal, or change below the fee plus the bounce-back
  reserve revert it in the portal (`src/zone/ZoneRouter.sol`: `_handleSpend`, `_checkDepositFee`,
  `vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `depositEncrypted`, `_deposit`,
  `_validateDepositsActive`, `_collectDepositFunds`).
- With account allowlist enforcement on, a callback must append a deposit to the source portal's
  queue. The portal rejects a Spend with zero change because it appends none
  (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `deliverWithdrawal`,
  `src/zone/ZoneRouter.sol`: `_handleSpend`).

**What limits it today.** The router accepts only its Zone's portal, caps the deposit fee on nonzero
change and returns change through that portal (`src/zone/ZoneRouter.sol`:
`onWithdrawalReceived`, `_validateWithdrawal`, `_handleSpend`, `_checkDepositFee`). A failed callback
rolls back payment, and the portal queues the full withdrawal amount for the Zone recipient identified
by `fallbackNonce` (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `deliverWithdrawal`,
`_processWithdrawal`, `_enqueueBounceBack`). The provider's change margin and reserve, and continued
Zone processing, are outside this repository.

**Key insight.** Approval on the Zone receipt makes the operator part of the provider's credit risk. The
portal queues a refund after a failed callback, but cannot make the spend settle or ensure the Zone processes
the refund (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `_processWithdrawal`,
`_enqueueBounceBack`, `submitBatch`).

### 6. A rogue program or router reaches a Zone

**What it means.** Someone deploys a program over a hostile provider, or a router listing a hostile
spender, and gets a Zone to admit it.

**How it can happen**

- `CardFactory.deploy` and `ZoneRouterFactory.deploy` are permissionless (`src/spend/CardFactory.sol`: `deploy`,
  `src/zone/ZoneRouterFactory.sol`: `deploy`).
- A direct-pay program over a provider that authorizes arbitrary destinations can pay an attacker
  (`src/spend/CardSpender.sol`: `_check`, `_spendDirect`).

**What limits it today.** A program's address commits to its ID, provider and router factory
(`src/spend/CardFactory.sol`: `predict`, `deploy`). A program accepts `spendFrom` only from its
router factory's routers that list it (`src/spend/CardSpender.sol`: `spendFrom`,
`src/zone/spenders/SpenderAuth.sol`: `isListedRouter`). A router serves only its configured Zone
and portal (`src/zone/ZoneRouter.sol`: `constructor`,
`onWithdrawalReceived`, `_validateWithdrawal`). Bridge's deploy scripts check the router factory's
runtime against the expected build (`script/spend/bridge/deploy/RouterFactoryChecks.sol`: `check`,
`matches`, `script/spend/bridge/deploy/DeployBridgeProgram.s.sol`: `deploy`,
`script/spend/bridge/deploy/DeployZoneRouter.s.sol`: `deploy`,
`script/spend/bridge/lifecycle/DeployBridgeCards.s.sol`: `run`). Which routers a Zone admits is
outside this repository.

**Key insight.** The factories prove provenance, not legitimacy. A Zone checks callback target
registration only when gateway enforcement is on (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`:
`setGatewayMode`, `deliverWithdrawal`). The admin chooses which targets to admit on a gated Zone
(`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `setGateway`).

### 7. A private spend reveals the cardholder

**What it means.** L1 data from a private spend links a card payment to a cardholder.

**How it can happen**

- A provider authorizes a cardholder-specific destination for a private spend. The TS handler checks
  the same Bridge destination list for both paths (`src/spend/providers/bridge/BridgeProvider.sol`:
  `payoutData`, `src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`).
- The callback's `refundRecipient` and the spend's `ref` are public on the L1
  (`src/zone/ZoneRouter.sol`: `SpendReturn`, `_handleSpend`,
  `src/spend/CardSpender.sol`: `spendFrom`).
- The portal's `WithdrawalProcessed` event carries the `senderTag` (`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `_processWithdrawal`).

**What limits it today.** The router ignores its `senderTag` argument (`src/zone/ZoneRouter.sol`:
`onWithdrawalReceived`). The program records the router as `payer` and passes zero as the direct
provider's payer (`src/spend/CardSpender.sol`: `spendFrom`). The TS handler records the program as
`from` (`src/spend/providers/bridge/SpenderTempoSpend.sol`: `_spend`, `TempoSpendExecuted`).
Rain allows only factory-created
destinations in its fixed pooled-collateral set for private spends (`src/spend/providers/rain/RainProvider.sol`:
`constructor`, `isAuthorizedDestination`, `isProgramCollateral`, `isRainCollateral`). Change returns
through `depositEncrypted`
(`src/zone/ZoneRouter.sol`: `_handleSpend`).

**Key insight.** Privacy concerns L1 observers, not the sequencer that decrypts change recipients
(`vendor/tempo-zones/src/runtime/interfaces/IZone.sol`: `DepositPayload`). Payment amounts and
settlement timing remain public on the L1 (`src/spend/CardSpender.sol`: `CardSpent`,
`vendor/tempo-zones/src/runtime/tempo/ZonePortal.sol`: `_processWithdrawal`). Privacy also assumes
the provider chooses shared destinations, unlinkable references and its own refund recipient, as listed
in [Outside this repository](#outside-this-repository).

## Outside this repository

Check these. This model assumes them and does not verify them.

- Tempo enforces each access key's scope, limit and expiry.
- Bridge's admin sits behind a timelock, and the right parties hold governance, manager, pauser and
  debitor.
- Bridge governance authorizes only settlement wallets every cardholder shares.
- Rain's factory and beacon owners are who Rain says they are.
- Rain's deployer configures only shared collateral as pooled
  (`src/spend/providers/rain/RainProvider.sol`: `constructor`).
- A Zone admits only routers from the released `ZoneRouterFactory` whose spenders are programs from the
  released `CardFactory`, over the expected provider.
- The provider removes duplicates, sizes change for portal fees, uses unlinkable references and its own
  refund recipient for private spends, and keeps a reserve.
- The Zone messenger is the only caller of `onWithdrawalReceived` and passes the true source Zone and
  portal.
- An allowed vault's `withdrawExact` respects the share cap and sends exactly the assets requested.
  `withdrawExactWithCallback` sends the requested assets and returns any unburned shares
  (`src/spend/CardSpender.sol`: `_redeem`, `_payDirectWithCallback`, `earnWithdrawCallback`).
- Bridge's spender factory authorizes destinations per program, pauses every clone, and routes
  `publicCall` to a handler by its 2-byte prefix.
- TIP-20 tokens revert on failure, and a transfer debits the sender exactly.
- A Zone Portal enables only TIP-20s: `enableToken` checks, and the Zone factory checks the initial token.
  A private spend's input is therefore a TIP-20, which `CARDSPEND-PRIVATE-BASELINE` and the program's
  token check for private stablecoin spends rely on.
- The vendored contracts match the provenance in [`VENDORED.md`](../../vendor/VENDORED.md).

## Keeping this model current

Update this model in the same pull request as the change when you:

- add a provider, a payout path, a spender or a Zone op card spend uses,
- change who can call a covered function, or what a provider's answer controls,
- add a standing approval, or a balance that stays between spends,
- change a control an **Enforced by** or **Enforced at** column cites.

When you update it:

1. Walk the seven steps for the part you changed: goals, components, actors, domains, boundaries,
   consequences, scenarios.
2. Cite the code for every new claim.
3. Add an invariant for each new property the change must keep, and update **Enforced at** for every
   invariant whose control moved.
4. Check that every citation you touch still names code that holds the claim.
