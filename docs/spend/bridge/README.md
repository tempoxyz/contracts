# Bridge

Card spend on Tempo with Bridge as the card provider, from balances cardholders keep in their own
accounts: public or private (in a Zone), in stablecoin or in Tempo Earn shares, built on Bridge's
existing card contracts. It is one provider of [card spend](../README.md):

- Bridge's own contracts are in [`vendor/bridge/`](../../../vendor/bridge/);
- ours for Bridge are in [`src/spend/providers/bridge/`](../../../src/spend/providers/bridge/), with
  their tests in `test/spend/bridge/` and scripts in `script/spend/bridge/`.

## What is here

- **The card spender contracts as they are today.** `SpenderFactory`, its per-program clones and the
  EA (ERC-20), P2 (Permit2) and TF handlers, plus the EV handler from Bridge's unmerged PR #14,
  vendored with only import paths changed ([`vendor/VENDORED.md`](../../../vendor/VENDORED.md)). They are
  the baseline.
- **Tempo's contracts for Bridge's system.** `SpenderTempoSpend` ("TS"), a spender handler
  Bridge registers like any other, and [`BridgeProvider`](../../../src/spend/providers/bridge/BridgeProvider.sol),
  the `ICardProvider` of the program's [`CardSpender`](../../../src/spend/CardSpender.sol): the
  stable address cardholders' access keys and the Zone router point at, which pays through the
  program's clone and "TS". The core is provider-agnostic ([card design](../design.md)). See
  [`docs/spend/bridge/design.md`](design.md).
- **A card E2E harness** that runs every card scenario against any contract setup,
  so Bridge's handlers today and the Tempo handler are tested side by side. See
  [`docs/spend/bridge/harness.md`](harness.md).
- **Deploy scripts for Bridge**: the handler, a program (`CardFactory`, `BridgeProvider` and its
  `CardSpender`) and its Spend-mode router, the role-gated factory calls, and a preflight.

## How it works

- Bridge spends from the cardholder's account with a Tempo access key the cardholder authorized,
  publicly and in a Zone. Public and private spend are the same `CardSpend`, paid by the same
  `CardSpender` through the same handler code in the program's clone.
- Public: one transaction from the cardholder's account approves the amount plus 1 base unit to the
  program, calls `program.spend` and sets the approval back to 1 base unit, leaving the allowance
  nonzero.
- Private: Bridge's Zone key withdraws to the Zone's `ZoneRouter`, which transfers the
  cardholder's `maxInput` to the program, its spender. The program settles the spend through
  the clone and hands back what it did not use, and the router returns the change to the Zone, so
  the settlement names no cardholder. Bridge approves the card on the Zone receipt, and the platform
  reserve covers a settlement that fails after approval.
- A spend pays from stablecoin, Earn shares, or both, and settles in the stablecoin the funds
  are held in. Bridge accepts any stablecoin, so nothing is converted.
- The spender factory governs everything: settlement destinations, pause, handler routing and the
  vault allowlist. The integration adds no key: the program has no owner and no pause of its own.

## Results

608 card spend tests pass, 524 of them Bridge's. The card matrix runs 35 scenarios against 11 setups, with no
failures: 5 Bridge setups and 6 Tempo setups. The full table is in [`docs/spend/bridge/matrix.md`](matrix.md).

|                                                                    | Bridge (EA, P2, TF, and EV from PR #14) | TS, public | TS, private |
| ------------------------------------------------------------------ | --------------------------------------- | ---------- | ----------- |
| Purchases, tips, holds, incremental auth, fees, ATM, force capture | pass                                    | pass       | pass        |
| Refunds, disputes, declines, pause, reserve on failed pulls        | pass                                    | pass       | pass        |
| Spend from Earn shares                                             | TF, EV                                  | pass       | pass        |
| Share cost bounded against a quote                                 | no                                      | pass       | pass        |
| Periodic spend limit on chain                                      | no (lifetime allowance)                 | pass       | pass        |
| No standing allowance beyond 1 base unit                           | no                                      | pass       | pass        |
| Settlement names no cardholder                                     | n/a                                     | n/a        | pass        |

Three behaviors are decisions, not defects, and the matrix lists them so they stay visible:

- Bridge dedupes retried spends off chain.
- Refunds arrive as stablecoin, as Bridge returns funds today.
- A leaked Zone key can withdraw outside the program. Bridge accepts this risk.

## Running it

```bash
git clone https://github.com/tempoxyz/contracts.git
cd contracts
pnpm deps    # Solidity dependencies at the revisions foundry.lock pins
FOUNDRY_PROFILE=spend-ci forge test --match-path 'test/spend/bridge/**'
```

Requires Foundry v1.8.5 or later, which runs Tempo's precompiles natively (the `spend-ci` profile's `hardfork = "tempo:T8"`)
and knows the hardforks live Tempo chains run.

**On a real Tempo node.** `script/spend/bridge/smoke.sh` (from the repository root) starts a dev node in Docker, deploys everything and
runs real transactions:

- an EA pull;
- TS spends from Earn, and split across stablecoin and Earn;
- an access-key batch spend;
- the deployment scripts: a replacement handler registered with the program's gated status kept,
  the program allowlisted again, then a spend through it;
- the calls a leaked access key must fail, each with its exact error: paying outside the program,
  transferring out, spending after governance takes the program off the gated handler's allowlist,
  exceeding its limit;
- the private path's program and Spend-mode router deployed through a `ZoneRouterFactory`,
  with the router taking callbacks only from the Zone messenger.

Every balance it reports is read back from the node after the transactions land.

```bash
script/spend/bridge/smoke.sh
```

**On a real Tempo L1 and Zone.** [`e2e/spend/bridge`](../../../e2e/spend/bridge/) runs a private spend end to end
against a target: `local`, a disposable L1 and Zone from the images Earn's
[localnet](../../../localnet/fixtures/) pins (in CI), or `moderato`, Tempo's testnet and its hosted Zone 3.
It checks that:

- the deploy path matches production, `TS` gated with the program allowlisted, and the preflight
  reports no `todo` (local only);
- the settlement wallet is paid;
- no log in the settlement transaction names the cardholder;
- the private balance falls by exactly the spend and fees;
- a spend outside the program bounces back into the Zone in full, confirmed by the portal's
  `WithdrawalProcessed`;
- a Zone token's `transfer` reverts with `Unauthorized()`;
- a leaked Zone key can withdraw outside the program (local only);
- a spend from Earn shares in the Zone redeems exactly the spend, within Bridge's share quote, and
  returns the unused shares (Moderato, against Tempo Earn's e2e-moderato vault on Zone 3; locally
  with `--earn`, which deploys that profile on the disposable chain, as CI does).
- every Zone router flow through one router with every op over that stack (locally with `--earn`;
  on Moderato through the router `targets/moderato.json` records, without the three flows that
  need a disposable pool and Zone),
  whose private stablecoin converts to the vault asset at par through a DirectPropAMM pool
  ([`router.ts`](../../../e2e/spend/bridge/src/router.ts)): Earn deposit and redeem at par, card spends from the
  stablecoin and from Earn, sends of the stablecoin, the EarnShare, the vault asset redeemed from Earn
  and that asset converted back at par, a refund into the Zone, a paused pool bouncing an Earn deposit
  while a stablecoin spend settles, and the closed loop: a spend returning nothing bounces, the
  registered router settles and an unadmitted wallet cannot deposit.

It also logs the gas the router callback used, read from a trace of the settlement transaction
(local only), and times the card-approval path: Zone request to Zone receipt, Zone receipt to L1
settlement, and a public spend's one L1 transaction, sent with Bridge's access key
(`reports/zone-e2e-latency-<target>.json`), and each router flow's callback gas
(`reports/zone-e2e-router-flows-<target>.json`).

Requires Node 22 and pnpm, plus Docker for `local`.

```bash
forge build
pnpm e2e:bridge             # from the repository root
pnpm e2e:bridge -- --earn   # also the Earn spend steps and every router flow, on a local e2e-moderato stack
```

Moderato uses the card program and Spend router the `e2e-moderato` profile deploys
([card programs](../../../profiles/README.md#card-programs)), read from its deployment record, and the
program's settlement, program wallet and refund recipient from `e2e/spend/bridge/targets/moderato.json`.
That file also records the every-op ZoneRouter and SendSpender for the router flows, deployed once with
`script/spend/bridge/ZoneE2ERouter.s.sol` and admitted on the pool by its owner; the run checks both
on chain and skips the router flows, naming the missing step, when either is not ready. The Zone
administrator grants that router's Portal role, never the run, even with `--admit`. It never
refunds from the program wallet, pauses the shared pool or closes Zone 3, so those flows run locally only.
It reads `TEMPO_API_KEY` and `CARDHOLDER_PRIVATE_KEY` from
`e2e/spend/bridge/.env.moderato` (see `.env.example`), and the optional
`BRIDGE_SPENDER_GOVERNANCE_PRIVATE_KEY`, the SpenderFactory's test governance key, to allow the Earn
vault for the program; without it, a vault that is not allowed already skips the Earn steps.
The Zone administrator sets Zone 3's Portal mode (`isAccessEnforced()`, `isGatewayOpen()`), so the run
reads it rather than assuming one: account admission applies only while access is enforced, and the
router needs the callback gateway role only while the gateway is closed. A plain run never changes the
Portal: if the router, cardholder, program wallet or refund recipient lacks a role that mode requires,
or the router still holds the role of the previous mode, the private steps report `BLOCKED` with the
calls to make and the run exits with code 3 after the public steps. `--admit` makes missing grants
with `ZONE_ADMIN_PRIVATE_KEY`, which must be the Portal admin or the sole owner of the threshold-1
Safe that is, as in Tempo Earn's deployment tooling; it never revokes the router's previous role.

```bash
pnpm --filter e2e bridge:moderato   # --admit grants the Portal roles the run lacks
```

The [Hosted E2E workflow](../../deployment/e2e-environments.md#profile-acceptance) runs it without
`--admit` beside each default `e2e-moderato` run.

## Layout

```text
src/spend/providers/bridge/
  SpenderTempoSpend.sol     "TS" handler: public and private spend, stablecoin and Earn
  BridgeProvider.sol        The ICardProvider a program's CardSpender pays through the clone and "TS" by
  interfaces/               Spender factory and clone, Earn vault, Zone outbox, the Spend struct
src/spend/             CardSpender, CardFactory and ICardProvider, shared with every provider
vendor/bridge/        Bridge's spender factory, clone and handlers (VENDORED.md)
test/spend/bridge/
  harness/                  Tempo, Earn, Bridge and Zone world, access keys, card program model
  rails/                    One adapter per contract setup
  e2e/                      Card scenarios and the setup matrix
  unit/                     Contract and security tests, including the program on the spender factory
  fork/                     Private-spend callback gas on a Tempo mainnet fork (inert without one)
  smoke/                    A check that the harness world deploys
script/spend/bridge/        Deploy scripts, release, real-node smoke test, Zone E2E deploys, matrix generator
e2e/spend/bridge/           The Zone E2E against a local or hosted target
```

The router and the `ISpender` interface `CardSpender` implements come from `src/zone/` and
`src/interfaces/zone/`; Earn comes from `src/earn/`.

## Documents

- [`docs/spend/bridge/design.md`](design.md): the design, flows, security model, decisions and audit scope.
- [`docs/zone/zone-router.md`](../../zone/zone-router.md): the [Zone router](../../zone/README.md)
  private spends go through.
- [`docs/spend/bridge/deploy.md`](deploy.md): deploying into the spender factory, and the calls
  each role submits. Every contract lands at a deterministic address, so Bridge running the deploy
  scripts and Tempo's [Deploy workflow](../../deployment/deployment.md#deploying-the-hosted-stack-from-ci)
  deploy the same contracts: the handler and each program's `CardFactory`, `BridgeProvider` and
  `CardSpender`.
- [`docs/spend/bridge/bridge-integration.md`](bridge-integration.md): how Bridge's card backend uses the contracts: enrollment, authorization, settlement tracking, refunds and retries.
- [`docs/spend/bridge/harness.md`](harness.md): what is real and what is modeled, and how to extend it.
- [`docs/spend/bridge/scenarios.md`](scenarios.md): every card scenario and what it asserts.
- [`docs/spend/bridge/bridge-today.md`](bridge-today.md): how Bridge moves card money on Tempo today.
- [`docs/spend/bridge/matrix.md`](matrix.md): generated scenario × setup results.
