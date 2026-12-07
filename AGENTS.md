# Working in this repository

Tempo's contracts (Foundry, compiled by the solar release `solar.lock` pins) and the TypeScript
tooling that deploys and tests them. Run `pnpm deps`, then every `forge` command from the root;
`pnpm verify` runs CI's checks except solar-verify (`pnpm solar-verify`). Tests already enforce
the domain import boundaries, immutable routers and card programs, vendored sources, ABIs, the
proof, mutation and gas baselines, and documentation links. What they cannot check:

- **The build is the deployment identity.** The compiler pin, `foundry.toml` remappings and settings,
  and each contract's source path feed its metadata hash and deterministic address. Change them only
  on purpose, with a fresh [release](docs/deployment/deployment.md#releases); never move a released
  contract's source to tidy up.
- **Everything here is public.** No secrets, funded keys or customer names in code, tests, docs,
  commits or pull requests.
- **Zones hide activity from outsiders, not their sequencer.** Preserve the
  [privacy model](docs/earn/architecture/security-and-privacy.md), including public amount and timing
  leakage.
- **Justify everything.** Every contract, function, storage field and check must earn its place. A
  check stays unless it is redundant on every path; payments can be imitated, so prove redundancy
  before removing one.
- **Events, errors and ABIs have consumers**: indexers, Tempo API, and repositories that pin this one
  (devnet automation, deployment repositories, Tempo node builds). Change them together.
- **Gas.** Tempo charges 250,000 gas for each storage slot written from zero, allowances included.
  Keep a one-unit residue where a balance or allowance would return to zero, and a standing allowance
  only to a spender that cannot change and pulls only inside the holder's own call. Ship an
  optimization only when it saves about 1% on a path users pay for, measured on real TIP-20 in
  `test/spend/gas/` (`FOUNDRY_PROFILE=spend`).
- [docs/](docs/README.md) is the specification code and tests are judged against: read the page that
  owns the behavior you change, and update it in the same change.
