# EarnShare access policy

This page owns the `access-policy` module: open and protected EarnShare, the TIP-403 policy
administrator, required protocol members, the `validate-access` step, `pnpm earn access`, failure
modes, and tests.

## Open and protected EarnShare

`EarnFactory` sets EarnShare's TIP-20 transfer policy while it is the token's temporary
administrator during creation, then gives up administration, so the policy ID is permanent. An open
deployment uses the always-allow policy `1`. A protected deployment attaches one existing simple
TIP-403 whitelist directly; Earn never creates a parallel or compound policy.

The same membership set controls sending, receiving, and minting, so only members can acquire, move,
or redeem EarnShare. A removed holder keeps its EarnShare and still shares in exchange-rate
increases, but cannot receive, transfer, deposit, or redeem until re-added. Zones mirror the same
policy per account; they are not a separate eligibility cohort. The mirror lags L1: a withdrawal the
Zone queued against its earlier copy of the policy still settles after the holder's L1 removal,
because L1 checks only the protocol members on the route, never the Zone user. TIP-403 membership is
not reward registration.

**Why reuse one existing whitelist:** the same externally administered membership set must govern
minting, holding, transfers, and exits. Reusing the integration's closed-loop policy avoids a second
eligibility source that could drift from it.

Earn does not create, attach, or administer the base asset's policy. A closed-loop base asset must
already enforce its own holder set through its issuer's policy, and an open EarnShare does not
override the base asset's or venue's restrictions.

## Required members

On a protected stack, keep the EarnVault, EarnFees, and every current fee recipient on the whitelist.
Include the endpoints for each deployed module:

- **Rewards:** the Merkle distributor and its treasury.
- **Zone routing:** each router, its Zone's Portal, Messenger, active sequencers and Outbox, plus the
  [mode's spenders when the route is intended to move EarnShare](../../zone/zone-router.md#deployment).
- **Cards:** the stack's CardSpender and its payout target.

[Hosted acceptance](../../../e2e/harness/validate.ts) checks the addresses returned by
[`requiredAccessMembers`](../../../deployments/modules/earn/access-policy/membership.ts).
A whitelist is shared state: removing an address from one stack can strand a claim in another.

## Deployment and operations

A profile's `tip403PolicyId` selects the whitelist; omitting it means open access
([profile schema](../../../profiles/README.md#schema)). The policy ID is part of the `core` intent,
because `deploy-core` passes it to `EarnFactory`.

- **Preflight** requires the policy to be a whitelist with a nonzero administrator.
- **`validate-access`** (deployer, protected profiles only) runs
  `script/earn/deploy/AttachEarnSharePolicy.s.sol` after `deploy-merkle-distributor`. It is satisfied
  when EarnShare's `transferPolicyId` is the configured policy and the policy is a whitelist with a
  live administrator.
- **Inspection** requires EarnShare's policy ID to equal the profile's, or `1` when open.

Membership is mutable operational state: it never blocks publishing the deployment record. Hosted
E2E acceptance checks that every required member is authorized, and the loaded stack records the
administrator read live from the registry.

```bash
pnpm earn access --earn-file <profile.json> <status|add|remove> <address>
```

The command acts on the profile's deployed EarnShare policy and reads `.env.<profile-id>` like the
rest of `pnpm earn`. A virtual address resolves to its registered master, which is what TIP-403
authorizes; the zero address is refused. `status` is read-only and works on open stacks. `add` and
`remove` sign with `EARN_ACCESS_ADMIN_PRIVATE_KEY`, falling back to `DEPLOYER_PRIVATE_KEY` with a
warning, and refuse unless that key is the policy's registered administrator. `remove` refuses a
required protocol identity, reading fee recipients live from `EarnFees`, or any receiver whose open
async claim resolves to that same identity, which could otherwise never be paid. The check resolves
virtual aliases for both required members and receivers. An unregistered claim receiver has no
policy identity and does not block unrelated removals; registry failures still stop the command.
A TIP-403 policy can be shared: several stacks may attach the same policy on one chain, and a
removal applies to all of them. `remove` therefore runs these checks for every deployed profile in
the same profiles directory (each `<id>/profile.json` beside the selected one, symlinked or not)
whose verified profile and record match the selected chain and `tip403PolicyId`. A record naming
another genesis of the same chain is skipped only when its EarnShare has no code on the selected
chain. Each runs with its own `.env.<id>`, which wins over the shell, alone supplies its
`EARN_TRUSTED_DEPLOYMENT_IDENTITY`, and supplies its RPC settings as a group when it names any of
them; credentials without a URL there are refused. A refusal names the stack that needs the target.
Any neighbour with a record that fails to load, and any neighbour with only an unpublished deployment that, bound to its profile through its pending intent hash, targets this chain and policy (or cannot be bound), stops the command and is named; failure messages keep only each URL's origin. Stacks
without a record beside a profile (one kept elsewhere, or an earlier version superseded by a
redeployment that is still bound to the policy) are not discovered; check them before removing a
member they may need.

## Tests

See [`e2e/modules/access`](../../../e2e/modules/access/module.ts) (group `access`),
[`membership.test.ts`](../../../deployments/modules/earn/access-policy/membership.test.ts) and
[`steps.test.ts`](../../../deployments/modules/zone-router/steps.test.ts).
