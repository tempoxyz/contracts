# Hold engine

`HoldEngine` is a venue-less engine: it holds its EarnVault's base asset 1:1 and earns nothing on its
own. One engine share is one raw unit of the base asset, so `valueOf(s) == s`, and with no rewards one
EarnShare stays worth one unit of the base asset. The only thing that raises the EarnShare price is a
contribution: backing that arrives without new EarnShare supply.

Use it when an operator funds yield from its own balance sheet, for example paying a benchmark rate
such as SOFR plus a spread on stablecoin balances, and wants every holder, including private Zone
holders, to receive it without per-account claims.

Contract: [`HoldEngine.sol`](../../../src/earn/engines/hold/HoldEngine.sol). Tests:
[`HoldEngine.t.sol`](../../../test/earn/engines/hold/HoldEngine.t.sol).

## Accounting

[Custody and binding](../../../src/earn/engines/hold/HoldEngine.sol) · [Exact transfer tests](../../../test/earn/engines/hold/HoldEngine.t.sol).

## Funding yield

The funder approves the EarnVault and calls `EarnVault.contribute(assets)`. The EarnVault transfers
the assets from the funder to the engine and records them as backing without minting EarnShare, so
every current holder's EarnShare rises pro rata. Later entrants buy in at the raised price.

Never fund by plain transfer:

- base asset sent to the EarnVault creates no engine shares, cannot be absorbed and stays stranded,
  since no EarnVault or engine function moves it; and
- base asset sent to the engine is quarantined surplus that `absorbEngineShareSurplus` recognizes,
  but that function is permissionless, so anyone can deposit just before absorbing it, then redeem,
  and capture most of it.

### Limits on contributions

`contribute` reverts, and the pool earns nothing, when any of these holds:

- deposits are paused (`DepositsPaused`);
- the contribution would take `totalAssets` above a nonzero `maxManagedAssets`. Any depositor
  can fill the remaining capacity, so leave the cap at zero or keep it well above expected balances
  plus a year of yield;
- the pool has no EarnShare supply (`NoEarnShares`); or
- the EarnShare price would exceed 100× the reward-rate baseline (`RewardRateLimitExceeded`). The
  baseline is the price when the pool last emptied (or the engine was migrated), and the limit is
  cumulative, not per contribution. A benchmark-rate program takes centuries to reach it, but on a
  new or dust-sized pool anyone can spend the whole headroom, for example with `deposit(1)` then
  `contribute(99)`, and keep one unit to stop the baseline resetting.

So seed every pool with a meaningful operator-held first deposit before it is opened, keep that
seed in for the life of the pool, and use a protected EarnShare so only eligible accounts can hold
it (see also [Timing](#timing)). If the headroom is spent anyway, migrating to a fresh engine starts a new baseline.

### Fees

Fees accrue on any rise in value per EarnShare, contributions included. For holders to receive the
full funded rate, set the fixed fees to zero and leave the excess-return fee disabled: an enabled
excess-return fee charges contribution growth above its target rate.

### Timing

Contributions are paid on the holdings at the moment they land, and the engine redeems 1:1 at once,
so the funder must not pay for time nobody held. The example below pays each interval only on the
smaller of the pool's assets at the interval's start and at its end, so the funder pays nothing for a
deposit made just before a top-up, and nothing for time the pool sat empty.

That rule protects the funder, not the holders. A contribution is split pro rata over every
EarnShare when it lands, including EarnShare minted one block earlier, and nothing in the EarnVault
holds an entrant back or charges an exit. So anyone who deposits just before a predictable top-up
and redeems just after takes their share of it: depositing ten times the pool takes about 91% of
that interval's contribution from the holders it was sized for. Principal is never at risk; the
yield is. Use a protected EarnShare ([access policy](access.md)) so only eligible accounts can
deposit, or contribute in steps small and frequent enough (every few minutes) that a deposit and
redemption around one costs more than it captures, or both.

### Example top-up loop

The [typed funding example](../../../deployments/examples/hold-contribution.ts) sizes a contribution from two observations in base units.
[Its tests](../../../deployments/examples/hold-contribution.test.ts) cover late deposits, withdrawals, empty intervals and fractional units.

Start with zero previous assets. Approve and contribute the calculated amount; advance the persisted observation only after confirming any nonzero contribution succeeded.
Reconcile a submitted transaction by hash before retrying it. Choose the interval and benchmark rate offchain.

## Deployment

The engine has no factory. Deploy it unbound with the base asset, a setup owner, a name and a
symbol; deploy the EarnVault with it as an existing engine (`EarnFactory.deploy` rejects an engine
that is already bound); then the setup owner calls `initializeEarnVault(earnVault, finalOwner)`.
Seed the pool before opening it (see [Limits on contributions](#limits-on-contributions)). The
engine registry has no venue-less kind, so the profile lifecycle, localnet and E2E cannot deploy or
test it.
