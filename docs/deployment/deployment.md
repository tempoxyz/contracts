# Earn deployment lifecycle

This runbook owns the shared deployment lifecycle: the `pnpm earn` commands, the generated record,
verification, authority handoffs, and the [releases](#releases) of every shared contract
(`pnpm release`). The authored profile JSON is in
[deployment profiles](../../profiles/README.md), each capability's own steps in its
[module page](../earn/README.md#capability-modules), engine installation in
[yield engines](../earn/integrations/engines.md#installation), and package exports in the
[deployment package reference](../../deployments/README.md).

The current Foundry deployment scripts and this profile lifecycle tooling are outside audit scope
([audits](../audits.md#coverage)).

## Commands

One profile JSON drives every command, and `deploy` is the only one an operator must run:

```sh
cp .env.example .env.e2e-moderato
pnpm earn plan profiles/e2e-moderato/profile.json
pnpm earn deploy profiles/e2e-moderato/profile.json
pnpm earn status profiles/e2e-moderato/profile.json
pnpm earn verify profiles/e2e-moderato/profile.json
```

| Command   | What it does                                                                                                                                                             | Flags                                                                                                               |
| --------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------- |
| `plan`    | Prints the planned actions. With an RPC, it labels a privileged action `authority` only after read-only calls prove the configured signer holds it; otherwise `handoff`. | `--rpc-url`, `--json`                                                                                               |
| `deploy`  | Reconciles the profile until it completes or reaches an external authority ([lifecycle](#lifecycle)).                                                                    | `--rpc-url`, `--json`, `--watch` (rechecks every 15 seconds until the handoff completes), `--resubmit-verification` |
| `status`  | Reads the record or pending state without chain reads: `not-started`, `in-progress`, `deployed`, `verification-pending`, or `complete`.                                  | `--json`                                                                                                            |
| `verify`  | Rechecks a completed record against the live chain without a signer; read-only unless verifier repair is requested ([rechecking](#rechecking-deployed-profiles)).        | `--rpc-url`, `--json`, `--skip-zone`, `--resubmit-verification`                                                     |
| `deposit` | Quotes, and with `--broadcast` submits, a user deposit into the deployed stack.                                                                                          | see below                                                                                                           |
| `access`  | Reads or changes one member of a protected profile's TIP-403 whitelist ([access](../earn/modules/access.md#deployment-and-operations)).                                  | `--earn-file <profile.json> <status\|add\|remove> <address>`                                                        |

`plan`, `deploy`, `status`, `verify`, and `deposit` also accept `--trusted-identity <path>`
for an independently reviewed historical deployment identity
([releases](#releases)).

Every command loads only the ignored `.env.<profile-id>` beside the `profiles/` directory that holds
the profile (the repository root for this repository's own;
[profiles in another repository](../../profiles/README.md#profiles-in-another-repository)); values already in the process environment take precedence. A command fails, naming that file, when
neither supplies a value it needs:

- `DEPLOYER_PRIVATE_KEY`, to establish a fresh deterministic deployment identity; read-only
  `plan` and `status` use the identity in `deployment.json` or `deployment.pending.json` without a key;
- `TEMPO_RPC_URL` (or `--rpc-url`), for `deploy`, `verify`, and `deposit`.

`verify` and `deposit --broadcast` of a Zone profile also need `TEMPO_API_KEY` or `ZONE_RPC_URL` unless `--skip-zone` is
passed.

`ZONE_ADMIN_PRIVATE_KEY` is optional: when set, `deploy` performs the Zone administrator's steps
([authority boundaries](#authority-boundaries)). Plans are derived and never checked in.

The deposit helper quotes through the engine's own module for any engine kind:

```sh
# Read-only quote plus deployment and wiring checks
pnpm earn deposit profiles/e2e-moderato/profile.json --assets 1

# Submit the atomic approval + deposit transaction
pnpm earn deposit profiles/e2e-moderato/profile.json --assets 1 --broadcast
```

`--assets` is a decimal amount of the vault asset. The helper signs with `DEPLOYER_PRIVATE_KEY`;
`--account <address>` quotes for another account without that key, and `--receiver <address>`
mints elsewhere. The minimum output defaults to 50 bps below the quote (`--slippage-bps`, 0 to
9999). The quote uses one block snapshot and includes pending fee dilution; a zero-share minimum
is refused. With `--broadcast`, it first runs the same checks as `verify` (record provenance,
source verification, and the stack the reviewed factories predict) and refuses to sign for a
record that fails them; `--skip-zone` applies as it does for `verify`. It refuses an RPC whose
chain or genesis differs from the record. Nothing is sent
without `--broadcast`, and approval and deposit are one Tempo transaction. A hosted record with
pending source verification may be quoted but cannot be funded until verification completes; local
records whose verification is not applicable remain usable. The creation engine must match the
profile’s authored venue. An operator-migrated engine uses its current venue only when both the
profile and vault permit operator migration.

## Lifecycle

```text
profile.json + .env.<profile-id>
  -> refuse privileged roles held by a public fixture identity
  -> with a committed record: recheck its provenance and source verification onchain
     without one: match shared factories to the reviewed release and adopted engine runtime to this checkout
  -> discover L1 genesis and each capability's external identity (such as the Zone Portal)
  -> reconcile the deployment steps, stopping at an external authority it cannot act as
  -> verify deployed state and publish deployment.json with source verification pending
  -> attempt every activation step, reporting the first handoff afterward
  -> verify contract sources, then remove the pending state
```

Rerun the same command after an external authority acts; it resumes from chain state. Deployment
steps must all complete before the record is published. Activation steps (pool admission, Zone
token enablement, gateway registration) are mutable external readiness: each is attempted on every
run, a handoff on one does not block the others or source verification, and none of them is
recorded as a completed action.
Forge writes only where the repository's `foundry.toml` allows, so each Forge step writes its outputs
to a staging copy under the ignored `.earn/external/<id>-<path-hash>/`, which the tooling moves back into
the profile's `deployment.pending.json` after the step or, if the run stopped, on the next run. Every
step, Earn's and the Zone router's alike, compiles, broadcasts and source-verifies from the one Foundry
project at the repository root.
The hash identifies the canonical profile path, so profiles with the same ID in different
repositories cannot share staging state or Forge receipts. Receipts live under
`broadcast/<id>-<path-hash>/` at the repository root. An unscoped staging journal at
`.earn/external/<id>/deployment.pending.json` blocks resume: verify which canonical profile owns it,
then move it to that profile's hashed staging path. The tool cannot safely assign a shared-ID journal
automatically.

`deploy` holds an adjacent `deployment.pending.json.lock` directory for the run, refusing concurrent
writers to the same profile. Normal completion or failure releases it. After a crash, verify that
no deployment process is still active before manually removing a stale lock; never delete a live
run's lock or its pending state to force another writer through.

The profile declares immutable creation intent and the external readiness it requires; the chain
is authoritative, and later operator-authorized changes are operational state. The ignored
`deployment.pending.json` beside the profile is the only private resume state. It records the
profile ID, deployer, final owner, factory release, intent hash, pinned factory runtime hashes,
discovered and deployed addresses, and each completed action's transactions. Consumers use the
typed handoff or completed record and never parse it. Deleting it changes nothing onchain, but
before the record is published it discards the transaction provenance a clean resume needs.
Pending state resumes only under the identity that wrote it: a different deployer, factory
release, or intent hash (including a checkout that hashes intent differently) is refused, so
finish an unpublished deployment before moving to a newer checkout of this repository.
Pinned factory hashes identify the selected shared release, not every local contract or the Git
checkout. A resume does not recompile that release or enforce Git-commit equality. Hosted direct
creations still require mined input matching the selected checkout before their completion is cached
or published; incompatible earlier creations fail without replacing their transactions. The record's
Git commit identifies the checkout capturing the record, not every step's original checkout;
per-contract runtime, creation-transaction, and source-input evidence establish contract identity.

Deployment subprocesses use the repository's `deploy` Foundry profile, which compiles for Cancun
like Tempo's deployment runtime and writes separate artifacts. A hosted broadcast requires the
[toolchain](../development/README.md#toolchain) Foundry version on `PATH`, checked when reconciliation
first reaches a broadcast. Foundry output files are not proof of deployment, because simulation
can write them before broadcast: completion and crash recovery accept an output only after the
expected code and immutable bindings are observed onchain. `EarnFactory.deploy` is permissionless
and refuses an occupied EarnShare prediction, so when the profile's predicted EarnShare already
exists and no Foundry output of this run explains it, `deploy-core` adopts that stack instead of
retrying. It records the addresses `DeployEarnCore` would have written, including the engine and its
asset, which a configured engine has no other step to record, and the factory transaction that
created the stack: the predicted EarnShare and EarnFees cover every creation-time parameter, and
inspection checks the adopted stack before any record is written. An interrupted run's own outputs
are recovered first. Either way, `deploy-core` records the transaction named by the factory's
`EarnStackDeployed` event for that EarnShare, never an unrelated hash from Forge's latest-broadcast
file. Per-profile receipt isolation does not replace this event and onchain binding check. `deploy-zone-router` likewise
adopts the router its permissionless `ZoneRouterFactory` already deployed for the profile's mode,
such as one Spend's script created, recording the transaction its `RouterDeployed` event names.
Factory-provisioned engines also adopt their exact creation event rather than an unrelated receipt.
For other creating steps, an interrupted broadcast's saved transaction hashes are confirmed against
RPC receipts when Forge has not saved successful receipts. For hosted deployments, every recovered
creation hash must also prove the expected direct creation or factory event before it is saved,
even when Forge has saved a successful receipt. Direct creation also requires the expected deployer
and the complete transaction input to match the step's compiled creation bytecode and constructor
arguments. A matching deployed runtime alone does not prove constructor execution. Rejected evidence leaves the action unchanged, so
correcting the artifact or RPC evidence permits another retry without rebroadcasting. Resume can repair an empty pending
action's transaction list without rebroadcasting, preserving its completion metadata and any later
step's saved outputs. A missing receipt does not hide another confirmed
transaction in the same broadcast artifact; transport failures remain retryable. If every candidate
receipt is missing, the error names the artifact that needs the original or replacement transaction
evidence. Already-satisfied steps that create no contracts do not require old broadcast receipts.
For a published record still marked source-verification `pending`, recovered creation hashes replace
empty action transaction lists before verification. An earlier successful receipt moves
`deploymentBlock` back to the earliest recorded receipt, never forward, preserving a conservative
claim-scan boundary. Target creation, runtime, receipt, and applicable archive checks run before
publication; canonical source verification remains a separate requirement. Recovery never rewrites
nonempty committed creation history or verified records. An invalid nonempty action from an earlier
run requires reviewed record correction, not automatic replacement or an advanced claim-scan boundary.
Missing or ambiguous creation evidence still fails source verification.
Before binding, predicted core addresses and reciprocal asset, engine, and fee-module bindings must
match; an engine already bound elsewhere stops rather than producing an impossible handoff.

### Gas residue after deployment

Tempo charges 250,000 gas whenever a storage slot goes from zero to nonzero. An EarnVault and an
ERC-4626 engine hold no base asset between calls, so each deposit recreates their balance slots.
After a new stack is bound, send it a one-time residue that keeps those slots nonzero:

- 1 base unit of the vault asset to the EarnVault
- 1 base unit to its engine, for an `erc4626` engine
- 1 base unit of the quote asset to a `propamm` engine: its idle cash otherwise goes from zero to the
  trade amount and back on every call. The engine's balance checks are before/after deltas, so the
  unit stays idle cash it never trades or pays out
- 1 base unit to a `veda` engine: held deposits and solved payouts otherwise take its base-asset balance
  from zero and back on every call. Its settlement checks bound credits by its whole base-asset balance,
  so the unit is inert balance of the kind the forwarder trust note already accepts: it pays no claim
  unless the owner credits it, and the owner may sweep it once no claim is unresolved
- 1 base unit to an `upshift` engine: every deposit passes the base asset through it, taking its
  balance from zero and back. Its checks are before/after deltas and no read counts its balance, so
  the unit stays inert and, with no sweep, on the engine for good

The `seed-engine` activation step sends the engine's unit for `erc4626`, `propamm`, `veda` and `upshift` stacks: the
profile's deployer transfers 1 base unit of the stack asset to the bound engine when the engine holds
none. It is best effort. A run without the deployer key, a deployer holding none of the asset, or a
token policy that refuses the transfer records the step without sending, and nothing waits on it.
The EarnVault's unit is still sent by hand.

The EarnVault also needs 1 unit of EarnShare (TIP-20 burns only the caller's balance, so every exit
moves shares to the vault first). An EarnVault counts up to 1 unit of EarnShare it holds as burned,
so that unit keeps its balance slot without ever counting as supply or claiming backing. EarnShare
beyond that unit still counts as supply, so transfers to the vault cannot shrink supply to inflate
the rate.

- New stacks need no EarnShare step: the EarnVault mints its own unit to itself while the factory
  initializes it, before the transfer policy applies. An EarnVault from the current release also mints
  `EarnFees` 1 unit, so a fee recipient's full claim never empties
  `EarnFees`' balance slot, and it counts exactly those 2 units as burned whatever it holds.
- An EarnVault from an earlier release that counts the unit as burned (its implementation emits
  `UnbackedPoolRestarted`) but did not mint it: send it 1 unit of EarnShare, from a small first
  deposit, after confirming from the stack's recorded factory release which implementation it runs.

Never send EarnShare to anything when its EarnVault does not count the unit as burned, which
includes every stack recorded before that release. That vault cannot burn it, so supply could never
return to zero: after every other holder exits and that unit's backing rounds to zero, deposits and
whole-pool migration revert.

Every EarnVault, ERC-4626 engine, PropAMM engine and Upshift engine balance check is a before/after delta, so the residue never
counts as user assets; it stays with the contract for good. Measured on real TIP-20
(`test/spend/gas/EarnTip20Gas.t.sol`), it cuts a returning deposit from 702k to 203k gas, and the
EarnShare unit cuts a redeem from 427k to 173k. The base-asset residue is a plain transfer outside the
recorded deployment actions, so it adds no step to existing deployment records.

[Reward periphery](../earn/modules/rewards.md) pulls the vault asset from a funder and passes it on in
the same call, so each funding recreates the funding contract's balance slot. After a contribution
controller or Merkle distributor is deployed or installed, send it 1 base unit of the vault asset.
The controller never measures its own balance and the distributor checks only that its balance did
not grow, so the unit stays with the contract for good; neither has a rescue path, so send no more.
Measured on real TIP-20 (`test/spend/gas/RewardsTip20Gas.t.sol`), it cuts a controller `fund` from
670k to 420k gas and a distributor `fundAndPublishRoot` from 710k to 463k; with the EarnVault and
engine residue above as well, they cost 168k and 211k.

Zone routers, their `SendSpender`s and card programs (`CardSpender`) hold a token only while a call
runs, so each callback or spend recreates the balance slot of every token it handles. Tempo charges
250,000 gas for a slot written from zero, unless a TIP-1060 storage credit from a slot the same
account cleared covers it, and the Zone callback's gas limit, which the user pays, must cover it.
After one is deployed, send it 1 base unit of each token it handles:

- a Zone router with Earn ops: its vault asset (its private asset too, when it converts through a
  pool), plus each token it spends; then call `warm` for each token it returns to its Zone
- a `SendSpender` a router lists: each token it receives, the vault asset an EarnShare send redeems
  to, and, with a conversion binding, that binding's asset and par stablecoin
- a card program: each token it pays out

For a profile's router the `seed-zone-router` activation step does this. Of the stack's private
asset, vault asset and EarnShare it seeds what the router's Earn ops handle, warms the allowance each
Earn op returns to its Zone (EarnShare for Deposit, the private asset for Redeem), and seeds and
warms what its Portal enables for Spend (it asks the Portal about each of the three, whatever the profile), and
seeds the same tokens on each listed spender verified as the release `SendSpender` for its
settings, as `pnpm earn verify` verifies it. A listed card program is left to its
[runbook](../spend/bridge/deploy.md#6-prepare-the-program-for-low-callback-gas). Any other listed
spender gets nothing, noted under **Zone router seeds**; **Zone router spenders** blocks it. A `SendSpender`'s conversion asset or par stablecoin is seeded
only when it is one of the stack's three tokens and the router spends the EarnShare of the vault it
converts for, the only input that converts. The step sends only what is missing, from
`DEPLOYER_PRIVATE_KEY`, simulating each transfer and `warm` call from the deployer first: it sends
those that succeed in batches of at most 48 calls. Only the profile's deployer seeds. The step
requires only the router's Portal allowances, which stay set once warmed, and every deploy run that
holds the deployer's key runs its sends once, even when they are already set, without failing the
deploy if they fail; units it cannot send (it holds too little of a token, or a token's
TIP-403 transfer policy refuses the deployer or the holder) block nothing and are sent by hand. A
router release that sets its Portal allowance on each callback refuses `warm` with `OpDisabled`, so
those allowances are noted rather than required; any other `warm` revert stays required and hands
off. `pnpm earn verify` notes each missing unit or allowance under **Zone router seeds**, which is
always ready, even when it cannot read them.
Tokens outside the stack, such as other stablecoins a Spend router routes, and routers or spenders
deployed outside a profile, are seeded by hand.

For an EarnVault whose release restarts an unbacked pool (a deposit into a pool whose supply has
lost all backing prices at the empty-pool rate when that supply is negligible), also send each router
with Earn ops and each card program that spends Earn positions 1 unit of EarnShare. Their balance
checks measure against what they held before the call, so the unit is never spent. It counts as
supply no one can exit, which is why it needs that release: if every other holder exits and its
backing is lost, the next deposit restarts the pool instead of reverting. Check the vault's recorded
factory release first, and never send EarnShare to a router, `SendSpender` or card program bound to
an earlier vault. `seed-zone-router` sends EarnShare only when the vault's implementation emits
`UnbackedPoolRestarted`; otherwise it still warms the router's EarnShare Portal allowance, which
moves no EarnShare, and `pnpm earn verify` notes the withheld units.

Measured on real TIP-20 (`test/spend/gas/RouterTip20Gas.t.sol`, with the vault residue above), a
router's deposit callback drops from 1.28M to 528k gas and its redeem from 998k to 498k, and its
EarnShare unit takes them to 276k and 244k. A card program's router-paid spend drops from 621k to
369k; a repeat Earn spend from a program holding its EarnShare unit costs 238k. Anyone can send the
base-asset residue and call `warm`, so it also applies to routers and programs already deployed.

## Generated record

When the deployment steps complete, the command atomically publishes `deployment.json` beside
`profile.json`, initially with `source.contractVerification: "pending"`, then upgrades it in place
to `"verified"` once source verification succeeds. Neither file contains secrets. Commit the
profile and record together, but treat the record as complete only once `contractVerification` is
`verified`. Never edit generated addresses into the profile or hand-copy them into E2E arguments.

The record (`version: 4`) contains:

- `deploymentId`, `deployer`, `owner`, and `factories`, the resolved shared factory release;
- `deploymentIntentHash` and `componentDeploymentIntentHashes`, one hash per intent component
  (`core`, `engine`, `zone`, `targetYield`, `boostRewards`, `zoneRouter`, `cards`, `null` when not
  configured; a record written before a component existed omits it, and one written while profiles
  deployed their own `ZoneRouterFactory` keeps that retired `zoneRouterFactory` hash, which owns
  nothing);
- `target`: the chain ID, L1 genesis hash, and each capability's external identity, such as the
  Zone's ID, chain ID, Portal, and Messenger;
- `addresses`, `assetDecimals`, and `deploymentBlock`, the earliest block of a deployment
  transaction;
- `actions`: each completed deployment step with its transaction hashes;
- `runtimeCodeHashes` for every recorded address with code;
- `source`: the factory deployment ID, Git commit and dirty state, Foundry version, verifier URL,
  and per-contract source verification.

Changing intent, replacing code, or restoring state across a regenesis therefore cannot silently
reuse stale addresses. Publication is strict: the record must contain exactly the addresses and
completed deployment steps derived from the plan. Activation steps are not recorded; their state is
always read from the pool and Portal. Changing an optional component (`zone`, `targetYield`,
`boostRewards`, `zoneRouter`, `cards`) redeploys only that component's contracts and republishes the record; core and
engine creation intent never changes in place, so a record whose `core` or `engine` hash differs
from the profile is refused. The immutable Zone routers are also replaced,
with the steps that configure them, when a recorded one's runtime differs from this checkout's build
(compiler-declared immutable slots and the CBOR metadata aside: the trailing tail, and the tail of the
`ZoneRouter` creation code the factory embeds just before it), so a code or compiler change that
changes the runtime redeploys them on the next deploy without any profile change, while a
comment-only change does not, including one to `ZoneRouter.sol` alone. The deployment-fixed engine migration mode either permits the operator
to move the whole pool to a replacement engine (`OperatorEnabled`) or permanently forbids that
action (`UserOnly`). A permitted [whole-pool migration](../earn/architecture/system.md#whole-pool-engine-migration)
does not rewrite creation provenance.
Live inspection and the hosted stack projection resolve the vault's current engine, venue, kind,
and exit capabilities, while `contracts.creationEngine` preserves the original address. Unknown or ambiguous replacement kinds, invalid reciprocal bindings, or migration under
`UserOnly` (which permanently disables that operator action) are refused. The creation record's
source verification does not verify a replacement
engine; review its provenance separately.

The record does not choose its own trust roots. `source.factoryDeploymentId` must equal the
keccak-256 hash of `<profile-id>:v<version>`, and the recorded verifier must be the trusted Tempo
verifier the tooling hard-codes before it is contacted. Every ordinary Solidity source match must
identify the expected fully qualified contract. Initial verification requires the exact complete
Forge compiler-input source set and matching checkout contents, not a selected subset. A Solidity
source match for a profile-deployed contract requires one recorded creation transaction. Its
successful RPC receipt must identify the contract directly or through the expected factory's
creation event, and the verifier must return the same hash. Missing, ambiguous, or unrelated receipt
evidence fails before source submissions. Direct creation additionally compares the mined transaction
input with the verifier's canonical-source-bound compiled creation bytecode and the declared
constructor arguments, checking the transaction hash and expected deployer. A partial source match
may differ only in the digests inside a recognized terminal chain of Solidity IPFS metadata trailers,
including adjacent child-initcode metadata. Compiler versions, executable bytes, arguments, and input
length still match exactly. Unsupported metadata formats or missing compiled creation bytecode fail closed. Fresh checkout proof before caching or
publication remains byte-for-byte exact. Before an unpublished deployment can bind an engine selected
by address, preflight also compares its runtime with the engine kind's local compilation. Every
occurrence of one compiler-declared immutable must contain the same value before those slots are
normalized on both sides. This runs again on resume even when factory hashes are pinned; mismatches
fail before deployment or authority broadcasts. ERC-4626 inspection also requires deployed nonzero
venue and asset addresses, agreement between the venue asset and the engine's `asset` and `baseAsset`,
and `shareScale()` equal to `10 ** venue.decimals()` with at most 77 decimals. Veda inspection likewise
requires `shareScale()` equal to `10 ** vault.decimals()` with at most 77 decimals, in both readiness
and bindings-only rechecks. Grouped immutable consistency alone cannot authenticate this
constructor-derived value. Address-selected
profiles derive the venue from the authenticated engine; this is not an independently authored venue
allowlist. A published hosted record without admitted engine source
identity receives the same local runtime check before retrying any activation. Records retaining
admitted engine identity, including partial pending records for unrelated component changes, keep
their historical runtime and source evidence instead of requiring today's engine compilation. Adopted
engines still require their separate source-only verifier check because the profile does not own their
creation inputs.
Historical rechecks of recorded source identities compare the source-input hash and contract name without
requiring the original checkout or Git object. Direct-creation rechecks use that historical
verifier compilation rather than today's local bytecode. This also applies before republishing
unchanged, already-verified direct creations when another optional component changes. Source matches may strengthen from `match`
to `exact_match` but never downgrade. The Git commit remains provenance, not a required local object. Changing the recorded deployment transaction or
Zone Factory identity requires a fresh successful verification before promotion.

A profile-named Zone router factory must already have a source match against the canonical checkout
before its event is trusted. The created contract records that factory's address, name, match
strength and source-input hash. Historical rechecks use this independent factory identity, not
the evolving checkout; changed verifier sources and weaker matches fail. A record without this
factory evidence still requires the canonical factory checkout and is never silently rewritten.

Recorded source verification proves the originally admitted contract, not compatibility with the
current router ABI. Unchanged release-1 profiles retain their factory and router addresses; a router
with only `settlers()` and no readable `spenders()` is explicitly refused during inspection or resume,
including Earn-only modes. Preserve recorded addresses, hashes, and source evidence;
`--resubmit-verification` cannot upgrade an immutable contract. Inspect or manage that router with its
original tooling, or review a separate migration to a source-verified compatible factory and new
router, including pool and Portal admissions and caller updates. This command never automatically
replaces the historical router to resolve an ABI mismatch.

On a fresh checkout, the command seeds pending state from the committed record only after
revalidating its runtime provenance, derived contract identity, and each completed action onchain;
a stale or edited record is rejected before it can drive an authority transaction. A record marked
`pending` resumes without redeploying completed steps; activation state is read again before source
verification completes.

When a record lacks a core-creation receipt, including one with receipts for other actions, its
`deploymentBlock` needs archival evidence that the vault had no code immediately before that
block. With no deployment receipts at all, the vault must also match its current runtime at the
claimed block. Present-day code verification alone does not establish the creation boundary.
This archival check does not replace the creation receipt required to complete hosted source
verification; recover the original creation transaction before verifying an adopted record.

### Source verification

For hosted deployments, `pnpm earn deploy` submits missing source to `https://contracts.tempo.xyz`,
waits for a bytecode and source match, and saves the result in `deployment.json`. A verifier outage (unreachable, 429 or 5xx,
on lookup or on forge's submission, a job that does not complete, or only transient compiler errors) leaves the record `pending` and
the state `verification-pending`: rerunning resumes at verification after rechecking deployed
state, and never rebroadcasts. When an optional component changes, an outage also leaves the replacement
record published and allows activation. Unchanged contracts retain their admitted source identities
in that pending record when their creating step's intent, action, and output address are unchanged;
a changed consumer does not discard its factory's identity. Completion rechecks retained identities
rather than replacing them with the current checkout.
Any other failure, such as a new source that differs from the checkout,
a wrong contract name or creation transaction, or a verifier refusal, fails the command with a
nonzero exit; the record stays `pending`, and rerunning after the fix resumes the same way.
Verification errors redact configured RPC URLs and credentials, including encoded forms, HTTP Basic
authentication tokens, and the credential-stripped transport URL, so path and query tokens stay hidden. Repeated redaction keeps
masks stable. Errors do not retain subprocess error causes or fields that could expose credentials.
For an invalid existing verifier entry, explicitly request canonical re-verification:

```sh
# A pending record must finish through deploy; this resumes the existing deployment.
pnpm earn deploy profiles/<profile-id>/profile.json --resubmit-verification
# A completed record can repair verifier evidence without rewriting its recorded source identity.
pnpm earn verify profiles/<profile-id>/profile.json --resubmit-verification
```

Repair leaves valid entries unchanged. Completed records are checked against the hashes of source
paths and contents saved at deployment, even when the selected checkout has changed. Before
submitting any required repair, the command checks that each affected contract's complete compiler
source list and local file contents reproduce its recorded hash. It repeats this check before every
submission attempt. Incompatible inputs fail before submission: use the recorded source revision
and its pinned dependencies.

For contracts created by the profile, repair submits the recorded creation transaction with those
sources and the selected compiler settings. The returned address, contract, full source set, match
strength, and creation hash must still satisfy the recorded evidence. Existing engines selected by
address rather than deployed by this profile must already have matching source; the lifecycle does
not own their creation inputs. New outputs in pending records must match the selected checkout.
Retained identities from an earlier verified record keep their original source hashes and match
strength through optional-component reconciliation and cache-free retries.
`verify` without the flag never submits jobs; the flag authorizes verifier writes, not onchain writes.
Only `deploy` upgrades a pending record to verified, so use it to finish an incomplete deployment.

The [verifier rejects replacement of an exact match](https://github.com/tempoxyz/tempo-apps/blob/ba6189409e3ca1a7c0619cd36ad22e6f3483187f/apps/contract-verification/src/route.verify.ts#L236-L275) with `409 already_verified`, even when its creation hash is absent. That response needs verifier-side repair; neither this flag nor
repeated runs bypasses it. Partial entries can be resubmitted, but the verifier does not replace a
conflicting non-null creation hash; that also requires verifier-side repair. Until the returned
evidence passes, a pending record stays pending and funding stays blocked. Never edit the record to remove the creation transaction.

Source inputs are hashed in a fixed (`en`) collation, so the recorded hash does not depend on the
operator's locale.
Hosted completion cannot opt out of source verification. Every contract, Earn's and the Zone
router's `ZoneRouterFactory` and `ZoneRouter` alike, is submitted from the repository's one Foundry
project with its compiler settings; each of its sources must resolve inside the checkout and match it. The factory-created `ZoneRouter` records the `factory.deploy`
transaction that emitted its `RouterDeployed` event as its creation transaction.

The record classifies actual code forms instead of treating every output as an ordinary Solidity
deployment. Ordinary contracts keep the verifier's `exact_match` or normalized `match`; the
canonical Zone Messenger is a functionally authenticated protocol precompile without a runtime-code
hash; EarnVault records its ERC-1967 proxy plus the factory implementation's address and
runtime-code hash; EarnFees records the canonical minimal proxy with the same implementation
provenance; and EarnShare records its protocol-native TIP-20 factory. Shared implementation source
verification belongs to the factory release, not to each profile.

### Rechecking deployed profiles

`pnpm check` validates Earn's committed profiles and their records offline. To recheck a deployed
profile against its live chain, run on demand, with no signer:

```sh
pnpm earn verify profiles/<profile-id>/profile.json
pnpm e2e:profile profiles/<profile-id>/profile.json --validate-only
```

`verify` checks the record's target, addresses, provenance, and recorded source verification, and
reports engine and capability readiness, such as router conversion inventory or a card program's
Bridge activation ([card programs](#card-programs)). For a Zone profile it
also requires `TEMPO_API_KEY` or `ZONE_RPC_URL` to confirm the live Zone; `--skip-zone` checks
everything else and reports the Zone as not verified. `--validate-only` fails on what `verify` only
reports: engine or capability readiness, custody, EarnShare issuer exclusivity, accounting
alignment, and required TIP-403 members ([profile acceptance](e2e-environments.md#profile-acceptance)).
Neither runs on a schedule; the [live-state check](#live-state-check) does.

### Live-state check

`pnpm live-state` ([`core/live.ts`](../../deployments/core/live.ts)) checks with read-only calls
that each hosted network still runs what this checkout records, and exits 1 when any check fails.
The [Live state workflow](../development/README.md#continuous-integration) runs it nightly on every
hosted network, with no key or secret. For each network it checks:

- the RPC's chain ID, and each record's genesis hash;
- every shared contract in the [release registry](#releases), compared with this checkout's build
  of it as release deploys compare them: immutable slots zeroed once each immutable's copies agree,
  and compiler metadata removed. The core release also checks the EarnVault and EarnFees
  implementations its EarnFactory names and its TIP-20 factory. A source change merged without a
  fresh release fails here;
- every recorded contract's runtime against the record's `runtimeCodeHashes`, each recorded
  proxy's implementation (the EarnVault's ERC-1967 slot, the EarnFees EIP-1167 clone's target), and
  that implementation's code hash;
- each EarnVault, all at one block: `isAccountingAligned()`, and the vault and its EarnFees each
  holding at least one of the two EarnShare units the vault locks out of its active supply, EarnFees
  on top of `totalClaimableEarnShares()` (an implementation from before the locked units locks
  none). Anyone can send either more, which neither can move out, so these are lower bounds, and
  the asset the vault holds (its [gas residue](#gas-residue-after-deployment) or a transfer) is
  reported, not checked;
- each router a capability records (the `SingleZoneEarnRouter` and the `ZoneRouter`): the recorded
  router holds its pool admission and Portal role, and every router an earlier committed version of
  the record held, unless a current record still holds it, holds no pool admission (on the
  configured pool or its own) and no role on any recorded Portal ([replaced Zone
  routers](#replaced-zone-routers)).

It reads earlier records from git history, following renames and keeping only versions on the
record's chain and genesis, so it refuses a shallow clone and fails when git cannot read a version.
A read that fails fails its own check. Each network is read through its public RPC, or through
`TEMPO_RPC_URL` (with the optional `TEMPO_RPC_USERNAME` and `TEMPO_RPC_PASSWORD`, which never
reach a public RPC) when one `--network` is selected; errors print without RPC URLs or
credentials, and the client follows no CCIP Read redirects. `--summary <file>` appends a Markdown report, and `--profiles <dir>` with
`--trusted-identity <path>` checks another repository's profiles
([profiles in another repository](../../profiles/README.md#profiles-in-another-repository)).

```sh
pnpm live-state                     # every hosted network
pnpm live-state --network moderato  # one network
```

## Authority boundaries

Steps run in the order of [`deploymentSteps`](../../deployments/modules/index.ts); a profile's plan
is the enabled subset. Each [module page](../earn/README.md#capability-modules) owns its steps'
preconditions and results.

Before any step, `pnpm earn deploy` refuses a deployer or privileged role derived from a private
key in the public `.env.example`, even when an explicit owner is safe. The guard covers core's roles (owner,
including one defaulted from the deployer; emergency guardian; async janitor; every fee recipient;
fee distributor) and every role a capability slice declares through `privilegedPrincipals`, such as
the reward treasury.

| Step                             | Phase      | Authority (signer)                                                                     | Owner                                                                           |
| -------------------------------- | ---------- | -------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| `deploy-engine`                  | deployment | deployer (`DEPLOYER_PRIVATE_KEY`)                                                      | [Factory-provisioned engine](../earn/modules/erc4626-engine.md#deployment)      |
| `deploy-core`                    | deployment | deployer                                                                               | EarnShare, EarnVault, and EarnFees with the exact configuration                 |
| `bind-core`                      | deployment | current engine owner (`DEPLOYER_PRIVATE_KEY` when it holds the role)                   | Bind EarnVault and atomically transfer the engine to the configured final owner |
| `deploy-router`                  | deployment | deployer                                                                               | [Zones](../earn/modules/zone-router.md#deployment-and-activation)               |
| `deploy-card-provider`           | deployment | deployer                                                                               | [Card programs](#card-programs)                                                 |
| `deploy-card-program`            | deployment | deployer                                                                               | [Card programs](#card-programs)                                                 |
| `deploy-zone-router`             | deployment | deployer                                                                               | [Zone router](../zone/zone-router.md#deployment)                                |
| `deploy-merkle-distributor`      | deployment | deployer                                                                               | [Rewards](../earn/modules/rewards.md#installation)                              |
| `validate-access`                | deployment | deployer                                                                               | [Access policy](../earn/modules/access.md#deployment-and-operations)            |
| `deploy-contribution-controller` | deployment | deployer                                                                               | [Rewards](../earn/modules/rewards.md#installation)                              |
| `authorize-router`               | activation | PropAMM pool owner (`DEPLOYER_PRIVATE_KEY` when it holds the role)                     | [Zones](../earn/modules/zone-router.md#deployment-and-activation)               |
| `enable-zone-tokens`             | activation | Zone Portal administrator (`ZONE_ADMIN_PRIVATE_KEY`)                                   | [Zones](../earn/modules/zone-router.md#deployment-and-activation)               |
| `register-zone-gateway`          | activation | Zone Portal administrator (`ZONE_ADMIN_PRIVATE_KEY`)                                   | [Zones](../earn/modules/zone-router.md#deployment-and-activation)               |
| `authorize-zone-router`          | activation | PropAMM pool owner (`DEPLOYER_PRIVATE_KEY` when it holds the role)                     | [Zone router](../zone/zone-router.md#deployment)                                |
| `enable-zone-router-tokens`      | activation | Zone Portal administrator (`ZONE_ADMIN_PRIVATE_KEY`)                                   | [Zone router](../zone/zone-router.md#deployment)                                |
| `register-zone-router-gateway`   | activation | Zone Portal administrator (`ZONE_ADMIN_PRIVATE_KEY`)                                   | [Zone router](../zone/zone-router.md#deployment)                                |
| `admit-zone-router-account`      | activation | Zone Portal administrator (`ZONE_ADMIN_PRIVATE_KEY`)                                   | [Zone router](../zone/zone-router.md#deployment)                                |
| `enable-card-program`            | activation | Bridge `SpenderFactory` admin and governance (never configured here; always a handoff) | [Bridge deploy runbook](../spend/bridge/deploy.md#deploying-from-a-profile)     |
| `seed-zone-router`               | activation | deployer (`DEPLOYER_PRIVATE_KEY`)                                                      | [Zone router](../zone/zone-router.md#deployment)                                |
| `seed-engine`                    | activation | deployer (`DEPLOYER_PRIVATE_KEY`)                                                      | [Gas residue after deployment](#gas-residue-after-deployment)                   |

Deployment scripts receive only `DEPLOYER_PRIVATE_KEY`; Forge never receives another authority
key. Read-only version, build, provenance, source-verification, and formatting subprocesses receive
no signing keys. The Foundry project's `.env` is refused, and its effective compiler configuration
must match the tracked `foundry.toml`; keep credentials in the profile-specific environment file.
Operational authority and deposit sends pin the final signed calls, chain, pending nonce in
protocol nonce key `0`, and a locally set 300-second expiry. Explicit fee tokens and chain-configured
fee tokens stay pinned; otherwise authority sends retain the account or protocol fee preference.
Deposits explicitly pay fees in the vault asset. Altered RPC-provided signing
fields or a gas fee liability above $1 abort before signing. Each typed
authority step first proves with read-only calls that its signer holds the exact authority (the
Zone administrator key may also be the sole owner of a threshold-1 Safe that administers the
Portal), batches its changes atomically, and continues. Authority signing is pinned to the
profile's chain and the protocol nonce: the client refuses an RPC that reports another chain ID or
fills a transaction under another nonce key, because viem would otherwise sign what the RPC fills.
When no configured signer holds the
authority, the command emits a handoff naming the exact call and addresses for its actual owner.
Stale pending state or a plausible-looking transaction hash cannot bypass the onchain check.

The reconciler returns a typed `complete` or `handoff` result, the stable boundary for automation;
an adapter may satisfy only authority it legitimately owns before invoking it again.

## Releases

Every shared contract is a release: ownerless and immutable, created once per network at its
deterministic address, and named in that network's entry of the
[release registry](../../deployments/core/releases.ts). `pnpm release <network>`
([`core/release.ts`](../../deployments/core/release.ts)) deploys or reuses all of them, in this
order:

| Release             | Registry key        | Creates                                                                                                               |
| ------------------- | ------------------- | --------------------------------------------------------------------------------------------------------------------- |
| `core`              | `earn`              | The EarnVault and EarnFees implementations and the `EarnFactory` bound to them                                        |
| `rewards`           | `rewards`           | The `EarnRewardsFactory`                                                                                              |
| `<releaseKey>`      | `<releaseKey>`      | Each engine factory, such as `erc4626Engine`                                                                          |
| `zoneRouterFactory` | `zoneRouterFactory` | The `ZoneRouterFactory` every profile's Zone router deploys through                                                   |
| `sendSpender`       | `sendSpender`       | The `SendSpender` that never converts, bound to the release `ZoneRouterFactory`                                       |
| `cardFactory`       | `cardFactory`       | The `CardFactory` bound to the release `ZoneRouterFactory`, on a network that declares Bridge's `SpenderFactory`      |
| `tempoSpend`        | `tempoSpend`        | Bridge's "TS" handler (`SpenderTempoSpend`) for the network's Bridge `SpenderFactory`, on a network that declares one |

Profiles never create a shared contract: `pnpm earn deploy` reads each one it uses from the registry
and fails, naming `pnpm release`, when the network has none. A registry entry is `null` until its
release is broadcast and source verified there. Each network's Bridge `SpenderFactory` is declared
once, in `bridgeSpenderFactories` ([`releases.ts`](../../deployments/core/releases.ts)); a network
without one takes no card releases, and no profile there can declare a card program.

The Earn factory release (`earn` and the engine factories, each under its engine's
`factory.releaseKey`) is the identity every profile deployment pins. Each chain has exactly one
current factory release: an unpublished pending deployment must use it, and a committed record keeps
the release it pinned. Finish or discard any pending deployment before replacing a chain's release.
Before a fresh deployment's first broadcast, the deploy command compiles the current EarnFactory,
EarnVault, EarnFees, and, for a profile that provisions its engine from a venue, that engine's
factory, and compares their runtime code with the reviewed onchain release and its immutable
implementation bindings, so a source change requires a fresh release. Pending deployments pin the
resolved factory runtime hashes; completed records keep the release with their source provenance.
Resuming a historical release requires the independently reviewed deployer and factory identity in
the registry; a pending journal cannot authorize its own deployer, factory address, or runtime hash.
An unknown hosted record must be enrolled through reviewed identity data or supplied with an
independent trusted identity. The CLI accepts `--trusted-identity <path>`; deployment-package callers
supply `trustedIdentity`. The separate JSON file must contain exactly `deployer` and `factories`,
with the reviewed deployer address and factory-release object. A full `deployment.json` is rejected.
Review this identity independently; copying the untrusted record into a new file does not establish
trust. Importing a record never enrolls it automatically. A registry-known identity always uses its
reviewed baseline, even when an explicit trusted identity is supplied.

```sh
pnpm earn verify ../deployments/profiles/<profile-id>/profile.json \
  --trusted-identity ../deployments/reviewed-identities/<profile-id>.json
```

The profile-index command also accepts these files: `pnpm profiles --profiles <dir>
--trusted-identity <path>`. Repeat `--trusted-identity` for mixed-profile directories. It tries the
built-in registry first; supplied independent identities can admit only otherwise unknown profiles.
Without any flags, it takes one file from `EARN_TRUSTED_DEPLOYMENT_IDENTITY`. The same identity
checks apply, with no automatic enrollment from records.

Releases create EarnShare with empty currency metadata (`""`) and the underlying asset as its quote
token: an EarnShare is not a USD stablecoin or a 1:1 claim on another EarnShare. Shared factories
are ownerless, and their constructors impose no PATHUSD transfer-policy ID. The deployer must be
funded and authorized to pay fees under its chosen fee token's live policy; a custom PATHUSD policy
does not by itself block a release.

The repository compiles with a published solar release: [`solar.lock`](../../solar.lock) names the
release by its tag's commit, and [`solar-releases.json`](../../solar-releases.json) records that
release's version and the SHA-256 of each platform's release archive, which `pnpm deps` checks
before installing the binary. Tempo's source verifier downloads only the solar releases tempo-apps'
[`solar-downloads.json`](https://github.com/tempoxyz/tempo-apps/blob/main/apps/contract-verification/container/solar-downloads.json)
lists, so a new release must be added there and deployed before a hosted deployment built with it.
The compiler is part of every release's identity: CREATE2 release addresses derive from creation
code, which embeds the compiler's version, so moving to another solar release moves every release
address. Move only to a published solar release, and only together with a planned release.
Source verification passes Forge the solar build (`--compiler-version`, from
`solar-solc --version`, with `--compilation-profile default`); a manual
`forge verify-contract` needs the same two flags.

### Release entry points

Each release runs one Foundry entry point with the `deploy` profile:
[`DeployFactoryRelease`](../../script/earn/deploy/DeployFactoryRelease.s.sol) holds the core
(`earnFactoryRelease`) and rewards (`earnRewardsFactory`) entry points, each engine factory's
`<releaseKey>Factory` entry point lives in that engine's deploy script (for example
`erc4626EngineFactory` in `DeployERC4626Engine`),
[`DeployRouterRelease`](../../script/zone/deploy/DeployRouterRelease.s.sol) holds
`zoneRouterFactory` and `sendSpender`, and
[`DeployBridgeCards`](../../script/spend/bridge/lifecycle/DeployBridgeCards.s.sol) holds
`cardFactory` and `tempoSpend`. Every entry point takes the expected chain ID, refuses another chain
or a Foundry profile other than `deploy`, and broadcasts with `DEPLOYER_PRIVATE_KEY`.

Every release contract is created deterministically
([`DeterministicRelease`](../../script/DeterministicRelease.sol)): through the CREATE2 deployer
`0x4e59b44847b379578588920cA78FbF26c0B4956C`, present on every Tempo network and in localnet's
genesis, with one fixed salt, so the same creation code and constructor arguments land at the same
address on Moderato and mainnet, and an entry point reuses a contract that already exists there
instead of creating it again. Changing the compiler, its settings, or a contract's source changes
its address. Release contracts are ownerless, so anyone creating one first only pays its fee. A
release that binds the `ZoneRouterFactory` (`sendSpender`, `cardFactory`) deploys it first when it is
missing, so each release also simulates alone. The card entry points create each contract at the
addresses Bridge's own [deploy scripts](../spend/bridge/deploy.md) reach
([`BridgeRelease`](../../script/spend/bridge/deploy/BridgeRelease.sol)), and never call Bridge's
factory: registering and gating the handler stay with Bridge's admin and governance, and each
profile's `enable-card-program` step hands those calls off.

`earnFactoryRelease` creates the EarnVault and EarnFees implementations and the immutable factory
bound to them, and checks its code and bindings. Tempo's RPC must supply the creation estimate for
the large EarnVault implementation; only this release pins Forge's multiplier to `100`, because
default padding can exceed Tempo's 30M gas cap. After a failed broadcast, rerunning the entry point
creates only what is missing. Localnet deploys the same Earn release, at the same addresses and
reusing contracts that already exist (a persistent devnet deployed before), through the
single-creation entry points `earnVaultImplementation`, `earnFeesImplementation`, and `earnFactory`,
plus every registered engine factory's entry point. An entry point can also run by hand:

```bash
FOUNDRY_PROFILE=deploy forge script \
  script/earn/deploy/DeployFactoryRelease.s.sol:DeployFactoryReleaseScript \
  --sig 'earnFactoryRelease(uint256)' 4217 \
  --network tempo --rpc-url https://rpc.tempo.xyz --broadcast --slow \
  --gas-estimate-multiplier 100
```

### Running the release

`pnpm release <network> [--broadcast] [--resubmit-verification] [--output <file>]` runs every
release the network takes, in order, from the repository root with the shared solar build. For each
it checks that the entry point created exactly the contracts missing from their deterministic
addresses, each from the locally compiled creation code, and, after a broadcast, source-verifies
every contract in it on Tempo's verifier. A release whose contracts all exist is reconciled without
running Forge, so rerunning deploys only what changed. For invalid verifier entries,
`--resubmit-verification` requires `--broadcast` and follows the same
[repair limits](#source-verification); it does not force redeployment. Without broadcast, Forge only
simulates, at the same addresses a broadcast uses. The result (`--output`) is written after each
release, so a failure keeps the releases before it; a contract deployed but not source verified fails
the run, to retry with `forge verify-contract` rather than by rerunning the release.

Every release validates the RPC chain. Existing selector-latest receipts are archived before a new
attempt, so an old file cannot prove a new creation. CREATE2 attribution requires the mined receipt
and actual transaction calldata. Already-present contracts without that creation proof are recorded
as reused with no creator transaction.

After a broadcast, `pnpm release registry <result.json>... [--body <file>]` records every release
whose contracts all source verified in [`releases.ts`](../../deployments/core/releases.ts). Its inputs
must contain the complete expected contract set at addresses independently derived from the local
compile and CREATE2 parameters, with only `match` or `exact_match` source results. The Deploy
workflow's record pull request carries the change, so the registry changes only through review.

The command runs locally with `DEPLOYER_PRIVATE_KEY` exported, for example from a profile's
`.env.<id>`; it does not load dotenv files itself. Do not broadcast with that key locally while a CI
deployment runs.

### Deploying the hosted stack from CI

The **Deploy** workflow ([`deploy.yml`](../../.github/workflows/deploy.yml)) brings a hosted network
to what `main` describes in one dispatch: `pnpm release <network>`, which records its verified
releases in the checkout's registry with `pnpm release registry`, then `pnpm earn deploy` for every
committed profile on that network (`pnpm profiles --network <network>`, which lists them without
checking records, so a record a release outdated is redeployed rather than refused). Choose `both`
(Moderato, then mainnet only after Moderato succeeds), one network, and whether to broadcast (off by
default); without broadcast it simulates the releases and prints each profile's plan. With
broadcast, `resubmit-verification` passes `--resubmit-verification` to the release and every profile
deploy, for a verifier entry that differs from the recorded deployment
([repair limits](#source-verification)).

A broadcast takes `commit`, the full SHA its reviewed dry run built, which that run's summary prints,
and refuses to start when `main` is any other commit: a merge between the dry run and the broadcast
would otherwise deploy a build nobody reviewed, at new release addresses. Dry-run the new head and
dispatch again with its SHA.

Every step reconciles: existing release contracts are reused, and a profile deploy keeps what its
record and the chain already hold, so a run on an unchanged `main` sends nothing and a rerun after a
failure resumes. Each broadcast attempt uploads its network's profile resume state
(`deployment.pending.json`, `.earn/external/`, and Forge's `broadcast/` receipts) as a
`resume-state-<network>-<attempt>` artifact. A rerun resumes from its own latest earlier attempt. A
new dispatch resumes from the latest earlier Deploy run that saved state for the network, or from
the run whose ID `resume-run` names, which must have saved state; `resume-run: none` starts from the
committed records and the chain. The run must be a Deploy run dispatched from `main` on a commit of
`main`, at most 120 days old when found by the search (90 days of artifact retention after a rerun
up to 30 days later), and it is checked before anything is broadcast, a failed GitHub lookup stops
the job, and only that run's latest attempt's files at those paths holding a single JSON object are
copied in. An attempt that stops before restoring its resume run saves no state, so its rerun
resumes from that run again. A profile short of `complete` (a handoff to an outside authority, or
source verification still pending) fails the job after the others run, naming what it waits on;
rerun once that is done.

Each network's job runs in the `factory-release-<network>` environment, which has no required
reviewer, accepts only `main`, and holds `DEPLOYER_PRIVATE_KEY` (and optional `TEMPO_RPC_URL`,
`TEMPO_RPC_USERNAME`, `TEMPO_RPC_PASSWORD`), so dispatching from `main` is the only approval. Both
environments hold the one deployer key, which is also every committed profile's deployer; releases
are ownerless, so for them it only pays fees. Rotating it updates both environments. Deploy also
passes an optional `ZONE_ADMIN_PRIVATE_KEY`: where an environment holds it, a profile on a Zone it
administers makes the [Zone administrator's grants](#commands) itself instead of stopping at that
handoff. Hosted E2E runs in the same environment and also reads an optional `END_USER_PRIVATE_KEY`,
the [third-party user](e2e-environments.md) distinct from the deployer; without it those cases are
blocked. The network's `hosted-contracts-<network>` queue orders only CI jobs.

After a broadcast, the `record` job pushes a `deploy/<run>-<attempt>` branch with every
source-verified release in `releases.ts` and every changed `deployment.json`, from every network that
got that far, and opens its pull request (or links it in the summary when Actions may not open one).
A change that bumps a release a committed profile uses leaves that profile's record stale until the
stack is redeployed: dispatch Deploy after it merges, then merge the record pull request.

### Replaced Zone routers

A profile's Zone router deploys through the release `ZoneRouterFactory`, recorded beside it as
`zoneRouterFactory`. Deploy replaces a router whose recorded runtime differs from this checkout's
build (apart from immutables and compiler metadata) through the release factory of that build, which
`pnpm release` deploys first; a new router deploys only through this build's release factory, so
deploy fails asking for `pnpm release` when the registry names another. A router with Spend stays on
the factory its spenders bind, since they, such as the profile's own card program, take spends only
from that factory's routers: it is not replaced for a new build, and a new mode needs spenders bound
to this build's release factory. The lifecycle cannot authenticate a spender's implementation, so it
never grants a router that lists spenders with its own keys: its pool and Portal admissions are
handed to their owners, who check every spender first. It does not revoke the old one: its pool allowlist entries and Portal
gateway stay until their owners remove them, since a router address can serve more than one
profile. Once nothing uses the old router, the pool owner calls `setTakerAllowed(old, false)` and
`setRecipientAllowed(old, false)` on the pool, and the Zone administrator calls
`setGateway(old, false)` on the Portal. Read all three back, and confirm the replacement keeps
its own. The [live-state check](#live-state-check) reports a replaced router that
still holds any of them.

### Card programs

A profile's card program ([`cards`](../../profiles/README.md#card-programs)) deploys with the
profile, against the release `CardFactory` and "TS" handler from the registry:
`deploy-card-provider` creates its `BridgeProvider` at its release address and
`deploy-card-program` its `CardSpender` through the release `CardFactory`, each reusing the contract
when it exists, as Bridge's own scripts do. Before any key is used, deploy refuses a new program on a
network whose registry lacks either release or whose release holds no code, whose declared Bridge
`SpenderFactory` holds no code, or whose `spenderId` has no clone there or a clone other than the
canonical one the "TS" handler requires; a recorded program skips these checks. `pnpm earn verify`
reports `Card program readiness`: blocked until Bridge's factory runs the release "TS" handler and
lets it serve the program, the state `enable-card-program` hands off. The record holds the release `ZoneRouterFactory`
(`cardRouterFactory`), the `CardFactory`, the provider and the program. Deploy source-verifies the
provider, whose release address commits to its creation code and constructor arguments, so it needs
no creation transaction, and the program against the `ProgramDeployed` event that created it, which a
program Bridge deployed with its own scripts also has. Unlike a Zone router, a recorded program is
never replaced for a new build, since cardholder keys and routers point at its address; a later
`ZoneRouterFactory` or `CardFactory` release also leaves it as it is. A new program is a change of
`spenderId` or provider. The program deploys before the Zone router, so a Spend-mode router in the
same profile may list it in `zoneRouter.spenders`; preflight accepts its predicted address before it
holds code.
