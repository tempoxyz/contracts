# Bridge

[Bridge integration](bridge-integration.md) · [Program design](design.md) · [Shared card design](../design.md)

## Results

The [scenario matrix](matrix.md) shows which card behaviors each setup supports. A gap is a
passing test that reproduces a known difference, not a skipped or failed test.
[Design decisions](design.md#decisions) explain which differences the integration accepts.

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

## Documents

- [`docs/spend/bridge/design.md`](design.md): the design, flows, security model, decisions and audit scope.
- [`docs/zone/zone-router.md`](../../zone/zone-router.md): the Zone router
  private spends go through.
- [`docs/spend/bridge/deploy.md`](deploy.md): deploying into the spender factory, and the calls
  each role submits. Every contract lands at a deterministic address, so Bridge running the deploy
  scripts and Tempo's [Deploy workflow](../../deployment/deployment.md#deploying-the-hosted-stack-from-ci)
  deploy the same contracts: the handler and each program's `CardFactory`, `BridgeProvider` and
  `CardSpender`.
- [`docs/spend/bridge/bridge-integration.md`](bridge-integration.md): how Bridge's card backend uses the contracts: enrollment, authorization, settlement tracking, refunds and retries.
- [`docs/spend/bridge/harness.md`](harness.md): what is real and what is modeled, and how to extend it.
- [Card scenarios](../../../test/spend/bridge/e2e/CardScenarios.sol): the transactions and ledger assertions behind each row of the matrix.
- [`docs/spend/bridge/bridge-today.md`](bridge-today.md): how Bridge moves card money on Tempo today.
- [`docs/spend/bridge/matrix.md`](matrix.md): generated scenario × setup results.
