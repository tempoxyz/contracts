# Org router (proposal)

Not built. This page proposes how Zone withdrawal callbacks work once many orgs share one Zone under
[ZoneIdentity](https://github.com/tempoxyz/tempo/pull/9436) (TIP-1180, active from T15). It compares
two places to put the router core, **A: a contract** and **B: a protocol predeploy**, over one set of
interfaces, so the choice changes only where the core lives. Interfaces:
[`IOrgRouter` and `IZoneModule`](../../src/interfaces/zone/IOrgRouter.sol),
[`IEarnModule`](../../src/interfaces/zone/IEarnModule.sol) and
[`IZoneRewardRelay`](../../src/interfaces/zone/IZoneRewardRelay.sol).

## Problem

Today a router is fixed to one Zone and one mode ([`ZoneRouter`](zone-router.md),
`SingleZoneEarnRouter`), and the Zone's portal limits who can call it (`accessMode`,
`gatewayMode`). On a shared Zone TIP-1180 turns both modes off: any org with an open withdrawal policy,
and org 0, can reach any router. So a router must check the sender's org, and every router address is
listed in several places that change whenever the router does:

| Who lists the router                                     | Where                                               |
| -------------------------------------------------------- | --------------------------------------------------- |
| A token issuer (for a protected EarnShare or stablecoin) | Its TIP-403 policy                                  |
| Each org                                                 | ZoneIdentity `withdrawTo` and `depositFrom` targets |
| Each client                                              | The withdrawal it builds                            |
| Each spender                                             | Its router binding (`ROUTER_FACTORY` today)         |
| Tempo API                                                | Its Earn vault records                              |

The design goal is that new orgs, new vaults, new card programs and fixes to Earn or spend logic
change none of those lists.

## Shape

One **core** handles every callback; **modules** do the work. The core is the only address the lists
above name (plus the Earn module in one issuer policy, below).

```mermaid
flowchart LR
    subgraph Zone
        M[Member account] -->|requestWithdrawal with revealOrg and a callback| O[ZoneOutbox]
        I[ZoneIdentity: orgs, edges, L1 targets]
    end
    O -.batch.-> P[ZonePortal]
    P -->|relay| MS[ZoneMessenger]
    MS -->|onWithdrawalReceived| C[Org router core]
    C -->|callbackSenderOrg| P
    C -->|grant zoneId, orgId, module| C
    C -->|transfer maxInput, execute| EM[Earn module]
    C -->|transfer maxInput, execute| CS[CardSpender]
    C -->|transfer maxInput, execute| SS[SendSpender]
    EM --> V[EarnVault]
    EM --> PA[Par pool]
    CS --> D[Provider destination]
    SS --> X[Public address]
    C -->|depositEncrypted: output or change| P
    P -.next batch.-> Z2[Member account]
```

### Every callback

1. The core requires `msg.sender` to be the ZoneMessenger and `sourcePortal` to be the source Zone's
   Factory-registered Portal.
2. It reads `orgId = IZonePortal(sourcePortal).callbackSenderOrg()` and reverts `OrgNotRevealed` for 0.
   The sequencer commits the org to the withdrawal only for the `requestWithdrawal(..., revealOrg)`
   overload with enforcement on, so it cannot be forged; callback data never carries an org.
3. It decodes `Call` and requires `grant(zoneId, orgId, module)` (`NoGrant`).
4. It requires `0 < maxInput <= amount`, transfers exactly `maxInput` to the module and calls
   `execute(zoneId, orgId, token, maxInput, returnToken, moduleData)`.
5. The module transfers back either its output in `returnToken` (using all input) or the unused input
   (`returnToken == token`), and keeps nothing.
6. The core measures its balances: some input was used (`NothingUsed`), the `returnToken` increase is
   at least `minReturn` (`InsufficientReturn`), no other balance changed (`ResidualBalance`).
7. It returns the `returnToken` increase plus any withdrawn amount above `maxInput` to the source Portal
   as one encrypted deposit, under `maxDepositFee`, and emits `Executed`.

Any revert bounces the whole withdrawal to the sender's fallback recipient in the Zone.

One return deposit per callback is deliberate: each encrypted payload is about 384 bytes and the
outbox allows 1,024, so two returns would not fit a card spend. Every flow below needs only one.

### Grants

| Grant                        | Set by                             | Key                                    | Why that party                                                                                                                                                                                                      |
| ---------------------------- | ---------------------------------- | -------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Core: `setGrant`             | The source Zone's Portal `admin()` | `(zoneId, orgId, module)`              | A module acts for the Zone's members. The Portal admin appoints the ZoneIdentity registrar, so it gains no new power over orgs. Spenders cannot grant themselves: `CardFactory` deploys a program for any provider. |
| Earn module: `setVaultGrant` | The vault's `operator()`           | `(vault, privateAsset, zoneId, orgId)` | The operator already decides who enters the vault (deposit pause, managed-assets limit). Fixes the par pool and customer ID.                                                                                        |
| Card program                 | Its provider                       | Per spend                              | Unchanged: the provider authorizes destinations and vaults. A program may also refuse orgs it does not serve, since `execute` passes the org.                                                                       |

## Flows

### Earn deposit

```mermaid
sequenceDiagram
    participant Z as Member (Zone)
    participant C as Core
    participant E as Earn module
    participant P as Par pool
    participant V as EarnVault
    participant PT as ZonePortal
    Z->>C: withdraw privateAsset, Call{module=E, returnToken=EarnShare, minReturn=minShares}
    C->>C: org check, grant(zone, org, E)
    C->>E: transfer maxInput, execute(...)
    E->>E: vaultGrant(vault, privateAsset, zone, org)
    opt privateAsset is not the vault asset
        E->>P: swap at exact par, measured 1:1
    end
    E->>V: deposit(assets, receiver = core, minEarnShares = 0)
    V-->>C: mint EarnShare
    C->>C: EarnShare increase >= minReturn
    C->>PT: depositEncrypted(EarnShare)
```

The vault mints straight to the core, so the module never holds EarnShare on a deposit.

### Earn redeem

```mermaid
sequenceDiagram
    participant Z as Member (Zone)
    participant C as Core
    participant E as Earn module
    participant V as EarnVault
    participant P as Par pool
    participant PT as ZonePortal
    Z->>C: withdraw EarnShare, Call{module=E, returnToken=privateAsset, minReturn}
    C->>E: transfer maxInput EarnShare, execute(...)
    E->>V: redeem(shares, receiver = E, minVaultAssets)
    opt privateAsset is not the vault asset
        E->>P: swap at exact par
    end
    E->>C: transfer privateAsset
    C->>PT: depositEncrypted(privateAsset)
```

`EarnVault.redeem` burns from its caller, so the module holds EarnShare during a redemption. A
protected EarnShare's policy lists the Earn module as well as the core. The module is shared by every
vault and org, so it changes only with Earn logic. In design B the core could redeem itself, removing
that listing (see [Earn in the core](#earn-in-the-core)).

### Card spend, stablecoin

```mermaid
sequenceDiagram
    participant PB as Provider backend
    participant Z as Cardholder (Zone)
    participant C as Core
    participant CS as CardSpender
    participant T as Payout target (Bridge) or none
    participant D as Destination
    participant PT as ZonePortal
    PB->>Z: Zone tx with provider key: withdraw amount + change
    Z->>C: Call{module=CS, returnToken=stablecoin, minReturn=0, CardSpend}
    C->>CS: transfer maxInput, execute(zone, org, ...)
    CS->>CS: provider rules, org check if it serves one org
    CS->>D: pay amount, directly or through T
    CS->>C: return unused input
    C->>PT: depositEncrypted(change)
```

### Card spend, Earn

Same as above with EarnShare as the input. The program redeems exactly `amount` of the vault asset
for at most `maxInput` shares (`withdrawExact` or its callback form), pays the destination, and
returns the unused EarnShare. `returnToken` is EarnShare; `CardSpend.maxShares` bounds the burn.

### Send

`SendSpender` as a module: pays a public address in the withdrawn token, or redeems EarnShare for
the vault asset (and converts at par for its bound vault), and returns unused input. A send into another Zone would be its own module, depositing encrypted into
that Zone's Portal; none exists today.

### Rewards

```mermaid
sequenceDiagram
    participant API as Tempo API (org reader)
    participant CC as Contribution controller
    participant V as EarnVault
    participant MD as Merkle distributor
    participant RR as Zone reward relay
    participant PT as ZonePortal
    Note over API,V: Exchange-rate rewards: nothing per Zone account
    API->>CC: fund(...)
    CC->>V: contribute(assets), every EarnShare in the Zone gains value
    Note over API,PT: Boost rewards for Zone accounts
    API->>MD: publishRoot (Zone accounts' indexes have recipient = relay)
    API->>RR: deliver(distributor, zoneId, [index, proof, encrypted recipient])
    RR->>MD: claim(index, relay, cumulative, proof)
    RR->>PT: depositEncrypted(EarnShare delta)
```

Rewards do not use the core: they start on Tempo, not in a Zone. Exchange-rate rewards need no
change. Boost rewards owed to Zone accounts go to a relay that deposits each delta into the Zone.
Tempo API reads members' balances as the org's reader and builds the statement. The relay cannot check
the encrypted recipient on Tempo, so its deliverer is trusted for attribution within the root total,
as the root publisher already is; funds can only enter the named Zone. The relay must be a
`depositFrom` target for EarnShare of each org that earns boosts, and a member of a protected
EarnShare's policy. The same relay serves any stablecoin reward paid into a Zone.

### Flows that need no router

| Flow                                         | How it works under ZoneIdentity                                           |
| -------------------------------------------- | ------------------------------------------------------------------------- |
| Transfers between members                    | Zone TIP-20 transfer along an org edge                                    |
| Deposit from an on-ramp or a provider refund | `depositEncrypted` from an address that is the org's `depositFrom` target |
| Withdrawal to an off-ramp                    | Plain withdrawal to the org's `withdrawTo` target                         |
| Exchange-rate rewards                        | EarnShare held in the Zone gains value                                    |

## Where the core lives

|                   | A: contract                                                     | B: protocol predeploy                                                                       |
| ----------------- | --------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| Address           | Fixed by its build; a new version is a new address              | Fixed by the protocol, never changes                                                        |
| Code              | Solidity in this repository                                     | Solidity in the tempo repository, installed at a hardfork, like ZonePortal and ZoneIdentity |
| Changing the core | Deploy a new version; every list in [Problem](#problem) changes | A hardfork; nothing downstream changes                                                      |
| Changing a module | A new module and a grant; no list changes                       | Same                                                                                        |
| Who reviews       | Contracts audits                                                | Chain team and protocol audits                                                              |
| Approvals         | Standing approvals to each Portal and module, set on first use  | Could move tokens natively, with no allowances                                              |
| Available         | This repository's next release                                  | T15 if added to TIP-1180 before its freeze, otherwise T16                                   |

A third option, **B': the Portal is the core**, folds the steps of [Every callback](#every-callback)
into `ZonePortal.processWithdrawals`: the Portal checks the org grant, transfers to the module and
deposits the return itself. There is no router address at all; issuers list the Portal and modules,
and orgs list modules as targets. It changes the Portal's withdrawal processing, the most sensitive
code in the Zone, so it needs the most review.

### Earn in the core

In B the core could hold Earn itself (deposit, redeem and par conversion), so EarnShare never passes
through a module and issuers list only the core. Earn's par-conversion logic would then change only at
hardforks. A keeps Earn in a module either way.

### Recommendation

Build the interfaces once. Ship design A for the first migration, since T15's design freezes in early
December, and propose B for T16 with the same interfaces. Moving from A to B then changes one address
in each list, once, and no module or client logic.

## Migrating a closed org

An existing closed-loop Zone (one org's members, its issuer's protected EarnShare, a per-mode
`SingleZoneEarnRouter` and `ZoneRouter`) moves in place:

```mermaid
flowchart TD
    A[T15 active on Tempo and the Zone] --> B[Portal admin sets registrar, enforcement on]
    B --> C[Registrar creates the org; org admin adds members, edges, L1 targets incl. core]
    C --> D[Deploy core and modules or use the predeploy]
    D --> E[Portal admin grants org: Earn module, card programs; vault operator grants vault]
    E --> F[Issuer adds core and Earn module to EarnShare policy]
    F --> G[Clients switch to revealOrg withdrawals and Call data]
    G --> H[Issuer removes old routers from policy]
    H --> I[Portal admin turns accessMode and gatewayMode off]
```

- Nothing migrates on Tempo: routers keep no balance and EarnShare stays in members' Zone accounts.
- Until step H, the old routers keep working for clients that have not switched; after it, their
  callbacks revert and bounce to the sender.
- Step I comes last: until then the old portal restrictions still apply.
- Card programs need a new deployment bound to the core, so cardholders authorize new access keys.

## Invariants

1. No owner, rescue or upgrade path in the core or modules. Grants change only by the Portal admin
   (core) and the vault operator (Earn module).
2. Callbacks are accepted only from the ZoneMessenger and the source Zone's registered Portal, and only
   for a nonzero org that Portal reports for the running callback.
3. A module runs only under a grant for the sender's Zone and org, and receives at most `maxInput`.
4. Each callback returns at most one token to the source Portal, at least `minReturn`; everything else
   a module did not use comes back.
5. Conversion happens only through a granted pool at the oracle's exact par price with measured 1:1 output.
6. No balance a callback brings stays with the core or a module.
7. Nothing emits or stores `senderTag`. The org is public anyway through `WithdrawalSenderOrg`.

## Accepted risks

- The Portal admin can grant any org any module; it can already replace the registrar.
- A vault operator can grant any org its vault; an issuer that lists the core trusts those grants
  rather than a router address.
- A plain withdrawal to the core with no callback stays there with no rescue. ZoneIdentity cannot mark
  a target callback-only; TIP-1180 could add that flag.
- The reward relay's deliverer is trusted for attribution within the root total.

## Open questions

- Should an org's own admin grant its modules, once org authority is readable on Tempo?
- Should the core grant from the Portal admin stop when the Portal abdicates `AccessPolicy`?
- Does Earn need a per-org cap beside the vault's managed-assets limit?
- B or B', and does Earn belong in a predeploy core?
- Who is the reward relay's deliverer, and is one relay per Zone enough?
- Do we need a cross-Zone send module now, or only public sends?
