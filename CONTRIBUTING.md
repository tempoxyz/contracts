# Contributing

Report security issues [privately](SECURITY.md), never in an issue or pull request.

## Set up

Install Foundry at the version [the CI setup action](.github/actions/setup/action.yml) pins,
Node.js at the version in [`.nvmrc`](.nvmrc), and pnpm. Local end-to-end runs also need Docker.

Clone, then run `pnpm install` and `pnpm deps` ([get started](README.md#get-started)).

Run `pnpm verify` before submitting. Keep unrelated changes separate and describe behavior once, where readers use it.
For contract changes, answer the [review questions](.github/PULL_REQUEST_TEMPLATE.md).

A [DirectPropAMM fixture](docs/earn/modules/propamm.md#pinned-directpropamm-fixture) change from a fork needs a maintainer to re-verify it on a repository branch.

## Commits and pull requests

Commit subjects and pull request titles name the affected areas, then say what changed in the
lowercase imperative, for example:

```text
deployments, e2e: run the tooling against profiles that live in another repository
ci: run the symbolic proofs on stable Foundry
```

Areas are Solidity domains (`earn`, `zone`, `endpoints`, `spend`) or top-level directories (`e2e`, `localnet`), a shared
or narrower directory (`deployments`, `profiles`), or `ci`, `docs`, `repo`, and `chore`. Pull requests are squash-merged
with the title as the commit subject, so describe the change and its validation in the body.
