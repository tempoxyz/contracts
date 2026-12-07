# Deployment profiles

Each `<id>/profile.json` is one complete, non-secret deployment intent, consumed directly by
`pnpm earn deploy` and profile E2E. This page owns the authored JSON, profiles kept in another
repository, and the hosted test-fixture bootstrap. The lifecycle, the generated `deployment.json`
beside each profile, verification, and authority handoffs are in the
[deployment runbook](../docs/deployment/deployment.md). RPC URLs, keys, receipts, generated
addresses, and progress never belong in the authored file.

## Identity

`id` names the profile directory and is the permanent deployment identity. `version` is its
positive onchain deployment revision. Factories derive their deterministic salt from
`<id>:v<version>`, so a new version is a fresh stack and the same version resumes the same stack.
Name the directory for the deployment and its Tempo network (for example, `veda-moderato`).
Append the Zone name only for a deployment that connects to that Zone.

`chainId` selects Tempo mainnet (`4217`) or Moderato (`42431`); no other chain parses. Runtime
values come from `.env.<id>` ([commands](../docs/deployment/deployment.md#commands)). The deployer
is derived from `DEPLOYER_PRIVATE_KEY` and the shared factory release from the reviewed per-chain
registry; both are pinned in the generated record, never authored.

## Schema

Start with a [checked-in profile](e2e-moderato/profile.json) for the shape of the file, not for
addresses to copy. The [parser](../deployments/core/profile.ts) and its
[round-trip tests](../deployments/core/profile.test.ts) define the authored fields, including which
defaults to omit. An engine holds the vault’s assets in a yield venue. Supply a venue address to
create an engine when the [registry](../deployments/modules/earn/engines/index.ts) offers a factory,
or supply the address of an existing engine to assign to this vault.

Deleting an optional section does not disable a deployed contract. Retire its API operations
separately and preserve any outstanding Merkle claims. Editing a section need not deploy anything
either: a new reward rate takes effect offchain. The address that receives unclaimed boosts,
by contrast, is fixed when the rewards distributor is deployed.

### Initially zero distributor fee

The [fixed fee policy](../docs/earn/architecture/fees.md#configuration-and-authority) lets a
distributor control one of the four fee-recipient slots. To reserve that slot without charging
a fee, set `core.fees.protectedFixed` to a zero recipient and zero rate, with the intended
distributor and a nonzero update delay. Omit operator fixed fees at creation. The distributor
chooses a recipient on activation; the operator can later use the other three slots.

## Zone routers

`zoneRouter` deploys a [router for withdrawals from a Zone](../docs/zone/zone-router.md#modes).
It does not replace the Earn router deployed by the `zone` section. The [mode tests](../deployments/modules/zone-router/profile.test.ts)
show Spend-only, Earn-only and combined profiles; [e2e-moderato](e2e-moderato/profile.json) is a
recorded Spend-only example. The spender order is part of the router address.

A new router must use the factory for this build; an existing Spend router may use its recorded
factory. All of its spenders must agree on that factory, as the
[deployment checks](../deployments/modules/zone-router/steps.test.ts) verify. Changing the mode
creates a new address which the Zone must [admit](../docs/zone/zone-router.md#deployment).

## Card programs

The [recorded example](e2e-moderato/profile.json) pairs a Bridge program ID with a Spend router.
The [card profile](../deployments/modules/cards/profile.ts) defines the inputs; the network’s
SpenderFactory is a [release setting](../deployments/core/releases.ts), not a profile field.

The profile deploys the provider and program, not the shared factory or spend handler
([card programs](../docs/deployment/deployment.md#card-programs)). Bridge’s admin and governance
register the handler and allow the program. The
[handoff](../docs/spend/bridge/deploy.md#deploying-from-a-profile) lists their calls.

## Rewards

[Example rewards profile](../deployments/core/testdata/profiles/example-rewards-moderato/profile.json) combines
benchmark-linked target yield, ordered funding wallets and a depositor boost. It is a test fixture
with placeholder addresses, not a deployment target. Rates are in basis points, timestamps in Unix
seconds and principal caps in base-asset units.

The [profile tests](../deployments/core/profile.test.ts) parse and round-trip the example. They also
distinguish changes to offchain rates or funding from changes to the boost treasury or claim
deadline. See [rewards](../docs/earn/modules/rewards.md) for the controller and distributor.

Validating a deployment profile does not register a campaign. Tempo API validates the schedule for
contributions to the vault (`targetYield`) and for extra shares paid to eligible holders
(`boostRewards`). When both are present, their `intervalSeconds` values must match and their starts
must be a whole number of those intervals apart.

## Checked-in profiles

Each directory here is one deployment, and its generated `deployment.json` is the source of truth
for what is deployed. `pnpm check` (through `pnpm profiles`) rejects a profile without one unless
its deployment is in progress (`deployment.pending.json`), and rejects duplicate IDs. The
Tempo-owned test profiles are described in
[current availability](../docs/deployment/hosted-environments.md#current-availability). Before
going live with a Zone-integrated profile, use the
[go-live checklist](../docs/earn/modules/zone-router.md#go-live-checklist).

## Profiles in another repository

Profiles can also live in another repository that pins Earn as a Git submodule and
runs this tooling against its own `profiles/` directory. The tooling treats any
`<root>/profiles/<id>/profile.json` exactly like the profiles here: the record, pending state, and
`fixture.json` sit beside the profile, and `.env.<id>` sits at that `<root>`; Forge outputs are
[staged inside Earn](../docs/deployment/deployment.md#lifecycle) and synced back there. Relative paths
resolve from the directory the command starts in (pnpm's `INIT_CWD`), so from such a repository:

```bash
pnpm --dir earn earn verify profiles/<id>/profile.json
pnpm --dir earn e2e:profile profiles/<id>/profile.json --validate-only
pnpm --dir earn profiles --profiles profiles
```

`pnpm profiles --profiles <directory>` applies the checked-in-profile validation to that
directory; `--matrix` instead prints every recorded profile with its hosted chain's public RPC as
one line of JSON (the `profiles` output under GitHub Actions). Adding a profile there takes only
`<id>/profile.json`, its generated `deployment.json`, and the operator's ignored `.env.<id>` in
that repository.

## Acceptance and test fixtures

A disposable hosted test stack is an ordinary profile: bootstrap its test fixture, then deploy and
run acceptance with the same profile path. A production profile skips the bootstrap.

```bash
pnpm e2e:fixture --profile <profile-id> --network moderato             # plan only
pnpm e2e:fixture --profile <profile-id> --network moderato --broadcast
pnpm earn deploy profiles/<profile-id>/profile.json
pnpm e2e:profile profiles/<profile-id>/profile.json
```

Profile E2E derives its target and cases from the profile and its record, and rejects a record
whose intent no longer matches the profile
([profile acceptance](../docs/deployment/e2e-environments.md#profile-acceptance)). Run a reward
profile with `--local --group rewards` to exercise the reward contracts it configures.

Bootstrap runs only on testnets, even when the fixture uses the network’s own PATHUSD.
The [bootstrap tests](../e2e/fixtures/bootstrap.test.ts) and
[fixture validation tests](../e2e/fixtures/profile-fixture.test.ts) cover admission and funding.

Pass a profile path instead of an ID for a profile in another repository. A broadcast rewrites
the profile and writes `fixture.json` beside it. To replace a recorded test deployment, pass
`--replace-existing-deployment --version <n>` with a new version: bootstrap removes the old
deployment record. Production profiles never need this step.
