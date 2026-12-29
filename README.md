<br>
<br>

<p align="center">
  <a href="https://tempo.com">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset=".github/assets/tempo-wordmark-white.svg">
      <img alt="Tempo wordmark" src=".github/assets/tempo-wordmark-black.svg" width="360">
    </picture>
  </a>
</p>

<br>
<br>

# Tempo contracts

[![Pull Request](https://github.com/tempoxyz/contracts/actions/workflows/pull-request.yml/badge.svg)](https://github.com/tempoxyz/contracts/actions/workflows/pull-request.yml)
[![Local E2E](https://github.com/tempoxyz/contracts/actions/workflows/local-zone.yml/badge.svg)](https://github.com/tempoxyz/contracts/actions/workflows/local-zone.yml)

[Earn](docs/earn/architecture/system.md) · [Zone withdrawals](docs/zone/zone-router.md) · [Zone endpoints](docs/endpoints/design.md) · [Card spend](docs/spend/design.md)

The contracts share a Foundry project, [deployment tooling](docs/deployment/deployment.md),
and [local L1 and Zone](docs/development/localnet.md). Protocol precompiles and system contracts live in the Tempo node.

## Get started

```bash
git clone https://github.com/tempoxyz/contracts
cd contracts
pnpm install
pnpm deps     # pinned Solidity dependencies and the solar compiler
pnpm verify
```

[CONTRIBUTING.md](CONTRIBUTING.md) covers commands, checks, and pull requests.

## Security

Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## License

Files carry their own SPDX license identifier, which governs that file. The repository is
available under either the [MIT License](LICENSE-MIT) or the [Apache License 2.0](LICENSE-APACHE),
at your option.
