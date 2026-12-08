# Hosted environments runbook

This runbook owns what is deployed on hosted networks, how a network is added, and hosted
troubleshooting. TIP-403 membership commands are in
[access policy](../../deployments/modules/earn/access-policy/index.ts), and E2E in
[E2E environments](e2e-environments.md).

A profile's `deployment.json` is authoritative; do not infer
availability from transaction history.

## Current availability

These are Tempo-owned test profiles, all on Moderato; no Tempo-owned profile is deployed on mainnet.
Other stacks are under [external deployments](#external-deployments).

- [`veda-moderato`](../../profiles/veda-moderato/profile.json) is a public PATHUSD stack over a
  Tempo-owned Veda-compatible fixture ([Veda test stacks](../earn/modules/veda.md#test-stacks)), used for
  hosted Veda acceptance.
- [`e2e-moderato`](../../profiles/e2e-moderato/profile.json) is the disposable open-access Zone 3
  stack for hosted Zone E2E and the scheduled [benchmark](benchmarks.md), with a bootstrapped
  `fixture.json`. Protected policies and alternate stablecoins remain
  E2E-only fixtures.

## Adding a hosted network

The [hosted network type and entries](../../deployments/chain/tempo.ts) define the connection and
Zone settings. The [release registry](../../deployments/core/releases.ts) requires an entry for
each network; an optional release stays `null` until its address has been reviewed.

## External deployments

Stacks deployed outside this repository keep their profiles, generated records, and runbooks in a
separate deployments repository that pins this repository as a submodule and runs this tooling against them
([profiles in another repository](../../profiles/README.md#profiles-in-another-repository)). Recheck one on demand with `pnpm earn verify <profile.json>` and
`pnpm e2e:profile <profile.json> --validate-only`, with `TEMPO_API_KEY` or `ZONE_RPC_URL` set for
the live Zone check ([rechecking deployed profiles](deployment.md#rechecking-deployed-profiles)).

## Troubleshooting

| Symptom                                  | Meaning                                                       | Action                                                                                            |
| ---------------------------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| Private case cannot reach the Zone RPC   | `TEMPO_API_KEY` is absent or lacks access to that Zone        | configure `TEMPO_API_KEY` with access to the profile's Zone, or set `ZONE_RPC_URL`                |
| Deployment unavailable                   | the profile has no current `deployment.json`                  | deploy the profile with `pnpm earn deploy`                                                        |
| Portal, Messenger, or sequencer mismatch | the recorded or configured Zone identity is stale             | confirm the current Zone Factory registration and sequencers with Core Zones                      |
| Token disabled                           | Zone cannot receive an input, output, fee token, or EarnShare | ask the Zone administrator to enable it                                                           |
| Callback stops after `zones(id)`         | Messenger runtime is stale                                    | align Factory, Messenger, and nine-field ABI                                                      |
| `AccountNotAllowed(address)`             | Portal account admission is missing                           | have the Zone administrator admit the account ([details](e2e-environments.md#hosted-zone-access)) |
| TIP-403 rejection                        | a sender, refund recipient, or endpoint is absent             | update policy membership                                                                          |
| Router not admitted                      | the pool owner has not admitted the router as taker/recipient | have the pool owner admit it, then rerun the same profile                                         |
| Pool inventory is empty on one side      | private flow depleted the pool's vault or private asset       | have the pool owner rebalance and fund the depleted side                                          |
