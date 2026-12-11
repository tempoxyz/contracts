# Hold engine

[HoldEngine](../../../src/earn/engines/hold/HoldEngine.sol) has no external yield source.
Use it when an operator funds returns for all current holders, including private Zone accounts.
Use `EarnVault.contribute` after approval; [custody tests](../../../test/earn/engines/hold/HoldEngine.t.sol).

## Funding yield

Never fund by plain transfer:

- base asset sent to the EarnVault creates no engine shares, cannot be absorbed and stays stranded,
  since no EarnVault or engine function moves it; and
- base asset sent to the engine is quarantined surplus that `absorbEngineShareSurplus` recognizes,
  but that function is permissionless, so anyone can deposit just before absorbing it, then redeem,
  and capture most of it.

### Limits on contributions

[Capacity](../../../test/earn/core/EarnVaultCapacity.t.sol) and [reward admission](../architecture/system.md#reward-admission-limit)
can block funding. Leave room for yield above expected balances. A dust holder can exhaust a small pool’s headroom.

Seed every pool with a meaningful operator-held first deposit before it is opened, keep that
seed in for the life of the pool, and use a protected EarnShare so only eligible accounts can hold
it (see also [Timing](#timing)). If the headroom is spent anyway, migrating to a fresh engine starts a new baseline.

### Fees

Fees accrue on any rise in value per EarnShare, contributions included. For holders to receive the
full funded rate, set the fixed fees to zero and leave the excess-return fee disabled: an enabled
excess-return fee charges contribution growth above its target rate.

### Timing

Two observations cannot detect a pool that emptied and refilled between samples.

Sampling does not protect holders against entry just before a top-up. A contribution is split pro rata over every
EarnShare when it lands, including EarnShare minted one block earlier, and nothing in the EarnVault
holds an entrant back or charges an exit. So anyone who deposits just before a predictable top-up
and redeems just after takes their share of it: depositing ten times the pool takes about 91% of
that interval's contribution from the holders it was sized for. Principal is never at risk; the
yield is. Use a protected EarnShare ([access policy](../../../deployments/modules/earn/access-policy/)) so only eligible accounts can
deposit, or contribute in steps small and frequent enough (every few minutes) that a deposit and
redemption around one costs more than it captures, or both.

### Funding example

[Restartable funding steps](../../../deployments/examples/hold-contribution.ts) · [Cadence, dust and recovery tests](../../../deployments/examples/hold-contribution.test.ts).
Persist the contribution hash, not the approval hash.

## Deployment

The engine has no factory. Deploy it unbound with the base asset, a setup owner, a name and a
symbol; deploy the EarnVault with it as an existing engine (`EarnFactory.deploy` rejects an engine
that is already bound); then the setup owner calls `initializeEarnVault(earnVault, finalOwner)`.
Seed the pool before opening it (see [Limits on contributions](#limits-on-contributions)). The
engine registry has no venue-less kind, so the profile lifecycle, localnet and E2E cannot deploy or
test it.
