# Development and validation

This page owns the toolchain, the checks a change must pass, and continuous integration.
[CONTRIBUTING.md](../../CONTRIBUTING.md) is the short path for a first change; the
[localnet](localnet.md) reference holds implementation constraints for that package.

## Toolchain

- **Solidity** `0.8.38`, compiled by the [solar](https://github.com/paradigmxyz/solar) release
  [`solar.lock`](../../solar.lock) pins, with **Foundry v1.8.6**. Forge calls solar through
  [`solar-solc`](../../solar-solc), which presents it as solc `0.8.38`; solar's code
  removes most of solc's stack shuffling, internal jumps and address masking, so the same work costs
  less gas and executes faster. `pnpm deps` downloads that release's published binary for your
  platform into the ignored `.solar/`. The repository is one Foundry project at its root, so Earn, the Zone router
  and card spend share this build. Forge resolves the wrapper from its working directory: run it from
  the repository root, or set `FOUNDRY_SOLC` to the wrapper's absolute path, as CI does. Only the
  vendored Zones runtime rebuild, Rain's fixture build, and the PropAMM fixture rebuild keep solc,
  because they reproduce bytecode built outside this repository.
  A record's `foundryVersion` is provenance only. Every Foundry profile compiles for Cancun, the EVM version
  deployments target, so tests and the gas snapshot run on the deployed EVM version.
- **Node.js and pnpm**: versions in [`.nvmrc`](../../.nvmrc) and the root [`package.json`](../../package.json) (`engines`, `packageManager`).
- **Docker**, for local end-to-end runs only.

The root [`foundry.lock`](../../foundry.lock) pins the Solidity dependencies; they are not
submodules. A fresh clone or Git worktree installs them before working:

```bash
pnpm install
pnpm deps   # scripts/solidity-deps.sh
```

Every dependency is public. Contract tests and every
local stack deploy the committed [DirectPropAMM fixture](../earn/modules/propamm.md#pinned-directpropamm-fixture),
so no PropAMM checkout or build is needed.

## Local Tempo and Zone

Local runs need Docker, Foundry, pnpm, and installed Solidity dependencies, and no credentials. Start a
disposable Tempo L1 and Zone, and run end-to-end cases against a local Earn stack with `pnpm e2e:local`, which runs the default cases on the `erc4626` variant. `--variant <kind>` selects another
[engine kind](../earn/integrations/engines.md), and `--variant all` runs every kind in turn; each variant
starts a fresh L1 and Zone. Each run writes its deployment manifest under the ignored `e2e/.local/`
and a structured JSON result under `e2e/.results/`. The pinned images and the `Environment.run` API
are in the [localnet reference](localnet.md).

## Required checks

Run `pnpm verify` before pushing a meaningful change. Its contract checks run from the repository
root over every domain.
The Contracts job in `verify.yml` covers the Zone router with Earn. Card spend has its own
checks, which the `spend.yml` workflow runs.

`pnpm verify` runs the root
[`package.json`](../../package.json) `verify:contracts` and `verify:typescript` scripts in parallel, and
those scripts are the list of checks.

`deployments/forge-tests.test.ts` refuses a Forge test that expects a construction to revert and then
runs more statements: Forge deploys the contract through `vm.deployCode`, whose expected revert ends
the test, so those tests deploy through an external call such as `this.deployX(...)`.

The RPC-environment compatibility test runs against real Forge when it is installed. TypeScript-only
CI skips that native probe, but always checks the environment helper. An installed Forge that fails
or reports the wrong RPC configuration still fails the test.

CI also runs the bounded symbolic fee proofs, the PropAMM fixture rebuild, the brutalized-memory
router fuzz, and local E2E ([continuous integration](#continuous-integration)); `pnpm verify` does
not. While iterating, use `forge test --match-path <path> -vvv`, then finish with the full suite.

Contracts are not changed to
fix lints, so a lint category is enabled only when it passes clean.

Before an audit handoff or source freeze, also run `FOUNDRY_PROFILE=audit forge test`. Stateful handler reverts
are allowed because rejected calls are part of the explored state space; every successful
transition must still preserve the asserted invariants.

### Contract size

`EarnVault` is the largest contract. Under `FOUNDRY_PROFILE=deploy` its runtime is 15,491 B, a 9,085 B
margin under the EIP-170 limit of 24,576 B, and its initcode is 15,522 B, a 33,630 B margin under the
EIP-3860 limit of 49,152 B. Every other runtime margin is at least 11,313 B (`EarnFees`).

`FOUNDRY_PROFILE=deploy forge build --sizes src/earn/core/EarnVault.sol` fails only when `EarnVault`
exceeds either hard limit; no check enforces a margin or sizes the other contracts. After changing
`src/`, run `FOUNDRY_PROFILE=deploy forge build --sizes src` and read both margin columns. A change
that would cross a limit moves its logic out of `EarnVault` into `EarnFees`, the engine, or
periphery, as the [permanent core decision](../earn/decisions.md#permanent-core-versus-optional-offchain-composition)
assigns it. The compiler, its settings and remappings feed every contract's bytecode and metadata
hash, which the reviewed factory releases pin: changing any of them, including bumping
`solar.lock`, needs a fresh [release](../deployment/deployment.md#releases).

### Gas baseline

The measurement of record is [`snapshots/`](../../snapshots), which the `test/spend/gas/` tests write
on real TIP-20 precompiles under Tempo's hardfork, where each storage slot written from zero costs
250,000 gas. Each call is measured with `gasleft`. After a material contract
change, run `forge build --force` and `FOUNDRY_PROFILE=spend forge test --match-path 'test/spend/gas/*'`,
then review and commit the changed `snapshots/*.json`.

[`.gas-snapshot`](../../.gas-snapshot) records the `test/earn/gas/` and `test/zone/gas/` benchmarks.
They run on mock tokens on the plain EVM, so they miss the new-slot charge and compare relative compute
only. `pnpm gas:snapshot` checks it; update it with `pnpm gas:update` (with the [toolchain](#toolchain)
Foundry and solar versions), never a bare `forge snapshot`. Values are whole test-case gas before EIP-3529
refunds: compare the same row across revisions, not against production receipts.

### Coverage

`pnpm coverage` uses the `coverage` profile of [`foundry.toml`](../../foundry.toml). Coverage is informational and not a required check.

## Formal specifications

Earn, the Zone router and the card contracts carry formal specifications for `solar-verify`, Solar's
deductive verifier. It is not in a solar release yet:
[`solar-verify.lock`](../../solar-verify.lock) pins the commit of
[paradigmxyz/solar#2764](https://github.com/paradigmxyz/solar/pull/2764) it is built from, apart from the
compiler release `solar.lock` pins. The
specs are NatSpec in the contracts themselves: `@custom:ensures`, `@custom:requires`,
`@custom:invariant`, `@custom:ghost`, `@custom:trusted` and the rest, with loop invariants, asserts
and ghost updates as `///` comments inside function bodies, written against the contracts' own
constants and expressions. Spec-only helper functions are never called, so the specs change no
behavior, but like any source edit they change a contract's compiled output (its metadata hash at
least) and so the release addresses derived from it. Keep spec-only helpers inside the contract
that uses them, not in a library or another file. The verifier reads each source file as it is,
resolving imports through `foundry.toml`'s remappings, with no patches or generated files.

Build the pinned verifier once and put Z3 on `PATH` (or name it in `SOLAR_VERIFY_Z3`). Its README
documents the spec language.

```bash
# from the repository root
git init -q ~/solar-verify
git -C ~/solar-verify fetch -q --depth 1 https://github.com/paradigmxyz/solar "$(cat solar-verify.lock)"
git -C ~/solar-verify checkout -q FETCH_HEAD
cargo build --release --locked -p solar-verify --manifest-path ~/solar-verify/Cargo.toml
export SOLAR_VERIFY=~/solar-verify/target/release/solar-verify

# one function, straight from the verifier
"$SOLAR_VERIFY" --timeout 120000 --only EarnVault.contribute $(forge remappings) src/earn/core/EarnVault.sol
```

A proof covers the source under the trusted base the verifier documents (trusted library summaries,
interfaces on external calls), not deployed bytecode. A function or property the verifier can't
prove says so in its NatSpec ("Not proved:"). When a change breaks a spec, fix the code or the spec
in the same change.

### Proof baseline

[`test/solar-verify-baseline.json`](../../test/solar-verify-baseline.json) records, for every
function of every contract with specifications, what the pinned verifier proves: verified, or an
accepted non-verified result (unsupported, unknown, failed, or timeout) with its failing
obligations, without line numbers. It also records what each function is proved against, so a
deleted spec shows even when the function still verifies:

- `obligations`: each function's distinct proof obligations, as a dry run (`solar-verify --dry-run
  --json`, no solver) lists them: its postconditions, asserts, loop invariants, `succeeds-if` and
  reentrancy obligations, its callees' preconditions, and the contract invariants it must preserve.
  An obligation the encoding settles without a query (a goal that is literally true, or an
  invariant over state the function does not change) is not listed. An overloaded name records its
  overload count and each obligation's overload.
- `specs`: the file's `@custom:` annotations, keyed by the function that holds or documents them,
  else by the contract, with continuation lines joined as NatSpec reads them. This covers what has
  no obligation of its own: ghost updates, assumptions, requires, lemma uses, and the specs of
  functions the verifier inlines into their callers. A `@custom:spec` function also records a hash
  of its body's code, which defines what the specs calling it mean.

[`pnpm solar-verify`](../../deployments/proofs/solar-verify.ts)
runs the verifier one function per process (`--jobs` at a time, all cores by default), and compares:

```bash
pnpm solar-verify check                                # every contract but the slow ones
pnpm solar-verify check --contract EarnVault           # one contract
pnpm solar-verify check --function EarnFees.claim      # one function
pnpm solar-verify check --include-slow                 # everything, as the full CI run does
```

`check` fails when a function the baseline lists as verified no longer verifies (a timeout
included), when a function the baseline does not list fails to verify, when an accepted function
fails an obligation the baseline does not list, or when a function's obligations or spec
annotations differ from the baseline's, naming each line removed or added; with `--function`, the
annotations of the contract, its modifiers and its inlined helpers are compared too. It warns when a result
improves, so the baseline can be tightened. It allows each function twice the baseline's limit, so a slower machine does not fail
proofs that pass. EarnFees takes hours as a whole and runs only in the full check.

After a change that improves or deliberately gives up a result, rewrite that contract's entry and
commit it with the change; `--function` rewrites only the functions named, which keeps the slow
contracts' updates short. A contract with new specifications needs an entry too.

```bash
pnpm solar-verify update --contract EarnVault
pnpm solar-verify update --function EarnFees.claim
```

`--obligations-only` compares or rewrites only the obligations and spec annotations, from dry runs
that take seconds for every contract, slow ones included, and needs no z3. Its check also fails
when a result the dry run settles without a solver (an unsupported function, or one with nothing to
prove) differs from the baseline's. CI runs it on every run. Its update keeps every result and
refuses what needs a solver run: a function listed without a result or the reverse, a settled
result that changed, or a new obligation. Review the diff it writes: a removed line is a weaker
proof. A solver update rewrites a contract's spec annotations only when it finishes without a
verifier error.

```bash
pnpm solar-verify check --obligations-only                       # every contract
pnpm solar-verify update --obligations-only --contract EarnVault
```

To move to a newer verifier, write its commit to `solar-verify.lock`, rebuild, run
`pnpm solar-verify update` (every contract; the slow ones take hours), review the baseline diff
for results that got worse, and commit both. Until every contract has rerun, the baseline keeps the
old commit, which `check` and `plan` refuse. A verifier error (a crash, or no result) fails
`update` and is never recorded.

## Nightly checks

[`nightly.yml`](../../.github/workflows/nightly.yml) runs every night and on demand, and is not a
required check.

### Deep fuzz

Two jobs run the Forge tests under the `audit` profile: the default scope (Earn and the Zone router on the plain EVM) and the spend scope (the
`spend-ci` tests on Tempo's hardfork). The seed is the UTC date unless a manual run names one; the
job summary prints the command that reproduces a failure:

```bash
FOUNDRY_PROFILE=audit forge test --fuzz-seed 20261201
FOUNDRY_PROFILE=audit forge test --fuzz-seed 20261201 --hardfork tempo:T8 --match-path 'test/spend/**' --no-match-path 'test/earn/**'
```

### Mutation testing

[`pnpm mutation`](../../deployments/mutation/mutation.ts) changes one contract at a time in a
scratch copy of the repository and checks that something notices. Each mutant is built (after one forced build of the copy) and run against its domain's tests
and those of the domains that import it, with a fixed fuzz seed and short campaigns. A
mutant those tests miss is run through `solar-verify` in each function the
[proof baseline](#proof-baseline) verifies that can reach it; a counterexample kills it, a timeout does
not. A mutant that compiles to the original bytecode, apart from metadata (including the metadata a
factory embeds with its child's creation code), is equivalent and does not count.

[`test/mutation-survivors.json`](../../test/mutation-survivors.json) names the seeded contracts,
those every mutant has run for, and lists their accepted survivors, each with its contract,
function, mutation and a short reason (an unreachable defensive check, an equivalent rewrite, a
property no test can observe). A mutation names its operator, edit and source line, without line
numbers, so unrelated edits keep it stable.

```bash
pnpm mutation list --contract ZoneRouter                     # the mutants, without running them
pnpm mutation check --contract ZoneRouter                    # every mutant of one contract
pnpm mutation check --contract EarnVault --max-mutants 100 --seed 7
pnpm mutation update --contract ZoneRouter                   # rewrite that contract's entries
```

`check` refuses a contract that is not seeded, fails on a survivor the file does not list, and warns
on an entry whose mutant is now killed or no longer generated. `update` drops those entries, seeds a
contract once every mutant of it has run (a sampled run of an unseeded contract records nothing), and
adds new survivors with an empty reason,
which `check` refuses until each has one: kill a survivor with a test where it matters, and accept
it only with the reason it cannot or need not be killed. `--max-mutants` takes every guard deletion
first, then rounding flips, then operators, sampling the operator that overflows the budget by
`--seed` (decimal, any size). Both commands need the pinned `solar-verify` ([formal specifications](#formal-specifications))
unless run with `--no-verify`, which overstates survivors.

The nightly run mutates every mutant of each seeded contract whose import closure, suites, or the
files outside `src/` its suites import (shared helpers and mocks) changed since its last successful
scheduled run, one job per contract. A change to the mutation tooling, the survivors file, the build
configuration, or what `solar-verify` verdicts rest on (its pin and actions, the proof baseline and
its tooling) selects every seeded contract. `plan` warns about the contracts it skips because they
are not seeded. A manual run takes the contracts (a JSON array, empty for every seeded one), a
budget (default 0, every mutant) and the seed.

The first seeds ran every mutant of CardSpender, EarnContributionController, SendSpender,
SingleZoneEarnRouter and ZoneRouter: a reason that starts with `untested:` records a mutant no test
kills yet, as the proof baseline records a proof that fails today. A test that kills one turns its
entry into a warning, and `update` drops it. Seed another contract with
`pnpm mutation update --contract <name>` (every mutant, a few seconds each, and up to
`--verify-seconds` per proof for those the tests miss) and write a reason for each entry it adds.

## Mainnet fork

[`mainnet-fork.yml`](../../.github/workflows/mainnet-fork.yml) runs every night and on demand from
`main`, and is not a required check. It has its own workflow so that a change at a live venue fails
only this run and never holds back the nightly mutation baseline.

The engine fork tests (`test/earn/engines/<kind>/*Fork.t.sol`) run each engine kind that has a live
Tempo mainnet EarnVault against its real venue instead of a Tempo-written mock: the ERC-4626 engine
over a Morpho Vault V2, the Veda engine over three BoringVaults, and the PropAMM engine over a
DirectPropAMM pool (no Upshift engine runs on mainnet). Each test forks mainnet, mints the asset to a
fresh account as its issuer, admits the account under the token policies as their administrators
would, and lifts the vault's deposit pause and managed-assets limit, then enters and exits through
the live EarnVault. The shared checks
([`EarnForkTestBase.sol`](../../test/earn/helpers/EarnForkTestBase.sol)) assert what the mock
suites assert, as changes across each call so that live balances and queues never enter them: an
entry mints no more value than it deposits and loses at most the EarnVault's one-basis-point
conversion bound, an immediate redemption pays at least its preview and no more than the deposit, an
exact withdrawal pays exactly the request and rounds against the caller, neither dilutes other
holders or is charged as yield, and the vault stays accounting-aligned. The PropAMM suite allows the
pool's [rounding credit](../earn/modules/propamm.md#pricing-and-rounding-credit) on the
no-more-than-deposited bounds. The ERC-4626 suite adds an in-kind entry and runs once more over this
checkout's ERC4626Engine and EarnVault; the Veda suites settle a queued request through the engine's
VedaForwardingSolver and cancel another, leaving other users' queued requests untouched; the PropAMM
suite checks the pool's admission and inventory.

The addresses live in the tests. Without `FORK_URL` (or `--fork-url`) every fork test skips, so the
other suites and CI lanes run them as skipped; a fork of any chain other than Tempo mainnet reverts.
`FORK_BLOCK` pins the fork to one block. The job summary prints the command that reproduces the run:

```bash
FORK_URL=https://rpc.tempo.xyz FORK_BLOCK=52137962 forge test --match-path 'test/earn/engines/*/*Fork.t.sol' --hardfork tempo:T13
```

## Test map

Each engine kind with a live mainnet EarnVault also has a `*Fork.t.sol` suite
beside its mock tests, which runs only on a [mainnet fork](#mainnet-fork). The
[core invariant map](../earn/architecture/system.md#enforcing-tests) lists the tests that assert each
core invariant.

E2E cases live in [`e2e/modules/`](../../e2e/modules/).

## E2E validation

Hosted E2E validation is required when changing deployed addresses, deployment scripts, or the
fixture bootstrap; Zone payloads, authentication, polling, callback gas, or router callback
behavior; router or conversion-pool fixture setup; or reward contribution behavior. Run one case
while iterating, then its composed group. Case semantics, selection flags, profile acceptance, and
hosted configuration are in [E2E environments](../deployment/e2e-environments.md).

## Continuous integration

Branch protection on `main` requires `Required / Core` and `Required / Local E2E`; the repository
ruleset also requires `Actions security / Scan GitHub Actions / Scan GitHub Actions` and
`dependency-scan / Dependency Scan`.

Workflows, triggers, and jobs: [`.github/workflows/`](../../.github/workflows/).

- **Local E2E scope.** `.github/actions/e2e-scope` selects when the shards run. An out-of-scope shard
  passes without running, so `Required / Local E2E` still reports.
- **Secrets.** Pull Request, Verify, and Local E2E execute contributor code and receive no secrets.
  The
  benchmark and hosted E2E jobs receive `TEMPO_API_KEY`; the hosted E2E job also receives the shared `DEPLOYER_PRIVATE_KEY` and the environment's `END_USER_PRIVATE_KEY`, but no RPC
  credentials; its testnet Bridge card job receives `END_USER_PRIVATE_KEY` as the cardholder, but no
  `DEPLOYER_PRIVATE_KEY` or SpenderFactory governance key; the deploy job receives the shared
  `DEPLOYER_PRIVATE_KEY` and RPC credentials from the `factory-release-<network>` environment, which
  accepts only `main` and has no required reviewer, so dispatching Deploy is its approval. Those
  secrets reach only the steps that send or run cases, and the deploy and hosted E2E jobs restore and
  save no cache (`.github/actions/setup` with `caches: 'false'`): they download solar and check it
  against `solar-releases.json`, build from scratch, keep no Foundry RPC cache (`~/.foundry/cache`), and
  install from the lockfile. The deploy
  workflow's record job, with no secrets, may push a
  `deploy/<run>-<attempt>` branch and open its pull request; the remediation-event job receives the
  `EVENTS_*` intake credentials.
- **Forks.** A pull request from a fork runs the same pull request jobs with no secrets, no OIDC
  token, and a read-only `GITHUB_TOKEN`, and can pass every required check. Without an OIDC token,
  each job's secure runner starts Harden Runner with the inline audit egress policy instead of the
  StepSecurity policy store and installs no package firewall, with a warning annotation.
- **Zones compatibility.** The job checks out Tempo `main` and builds with the Foundry nightly
  Tempo's own CI pins. A failed run on `main` publishes a `zones_compatibility_failure` remediation
  event.

Dependency policy lives with explanatory comments in [`pnpm-workspace.yaml`](../../pnpm-workspace.yaml)
and [`.github/dependabot.yml`](../../.github/dependabot.yml). Prefer upgrades over overrides; keep any
unavoidable override or exception version-specific and documented, and remove it when the parent
accepts a patched or attested release. An urgent security fix younger than the seven-day
release-age gate needs a reviewed, narrowly scoped exception rather than a lower gate.

## Review checklist

For contract changes, reviewers should be able to answer:

1. Where does every asset sit before, during, and after the call?
2. Which role can redirect or strand backing?
3. Does active EarnShare supply remain aligned with active engine shares, with pending claims excluded from both?
4. Can a failed external call leave accounted funds rescueable or double-claimable?
5. Does the change create a new public link between private actions?
6. Is the behavior tested at the real venue boundary, not only with a permissive mock?
7. Can any deposit, loss, valuation spike, rounding cadence, or configuration change overcharge positive-accrual fees?
