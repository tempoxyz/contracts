# Contributing

Thanks for helping. This page covers how to build, test, and propose a change; the linked pages own
the details. Report security issues privately as described in [SECURITY.md](SECURITY.md), never in
an issue or pull request.

## Set up

Install the tools in the [toolchain](docs/development/README.md#toolchain): Foundry at the pinned version,
Node.js, and pnpm. Local end-to-end runs also need Docker.

Clone, then run `pnpm install` and `pnpm deps` ([get started](README.md#get-started)).

The clone needs no private access: Solidity dependencies are public repositories, and contract tests
and local stacks deploy a committed [DirectPropAMM fixture](docs/earn/modules/propamm.md#pinned-directpropamm-fixture).

## Work on one area

Commands: the scripts in [`package.json`](package.json).

The local commands need no credentials.
The [test map](docs/development/README.md#test-map) shows where existing coverage lives, and
[development](docs/development/README.md) owns every other command.

## Before you open a pull request

1. Run `pnpm verify` ([required checks](docs/development/README.md#required-checks)).
2. Update the one page that owns the behavior you changed; the
   [documentation index](docs/README.md) names it. Document current behavior
   only.
3. For contract changes, answer the [review checklist](docs/development/README.md#review-checklist) in the
   pull request.
4. Keep one logical change per commit, with no unrelated formatting or refactoring.

## Continuous integration

CI is described in [continuous integration](docs/development/README.md#continuous-integration). A change to `test/earn/fixtures/propamm/` from a fork fails CI until a maintainer re-verifies it from a branch in
this repository.

## Commits and pull requests

Commit subjects and pull request titles name the affected areas, then say what changed in the
lowercase imperative, for example:

```text
deployments, e2e: run the tooling against profiles that live in another repository
ci: run the symbolic proofs on stable Foundry
```

Areas are Solidity domains (`earn`, `zone`, `spend`) or top-level directories (`e2e`, `localnet`), a shared
or narrower directory (`deployments`, `profiles`), or `ci`, `docs`, `repo`, and `chore`. Pull requests are squash-merged
with the title as the commit subject, so describe the change and its validation in the body.

## License

Files carry their own SPDX license identifier; the repository's terms are in the README's
[license section](README.md#license).
