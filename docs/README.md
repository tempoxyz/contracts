# Documentation

This documentation describes the code on `main`. Each project has its own documentation; the
deployment lifecycle, the E2E harness and the development toolchain are shared. Each topic has one
canonical page; other pages link to it rather than restating it, so a behavior change needs one
documentation edit.

## Domains

The repository is one Foundry project; each domain keeps its documentation here.

| Domain                         | Start here                                                                                                                                 |
| ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------ |
| [Tempo Earn](earn/overview.md) | [Earn documentation](earn/README.md): architecture, engines, modules, integrations, audits, glossary                                       |
| [Zone router](zone/README.md)  | [Zone router](zone/zone-router.md): `ZoneRouter`, its factory and spenders                                                                 |
| [Card spend](spend/README.md)  | [Design](spend/design.md): the provider-agnostic core; providers: [Bridge](spend/bridge/README.md#documents), [Rain](spend/rain/README.md) |

## Document ownership

Shared topics. Each project's index above owns its own topics.

| Topic                                                                           | Canonical document                                                             |
| ------------------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| Repository map: the projects and shared tooling                                 | [README](../README.md#repository-layout)                                       |
| Contribution setup, per-area commands, and pull request conventions             | [Contributing](../CONTRIBUTING.md)                                             |
| Vulnerability reporting and security scope                                      | [Security policy](../SECURITY.md)                                              |
| Audit reports and each deployed contract's audit coverage                       | [Audits](audits.md)                                                            |
| Threat models: attackers, trust boundaries, invariants, accepted risks          | [Threat models](threat-models/README.md)                                       |
| Toolchain, required checks, contract size, gas, coverage, CI, dependency policy | [Development](development/README.md)                                           |
| Localnet consumer API, layer, lifecycle, and image and fixture constraints      | [Localnet](development/localnet.md)                                            |
| Shared deployment lifecycle, records, verification, handoffs, hosted releases   | [Deployment](deployment/deployment.md)                                         |
| Authored profile JSON, rewards configuration, and test fixture bootstrap        | [Profiles](../profiles/README.md)                                              |
| Deployment package exports, ABIs, modules, and registries                       | [`deployments/README.md`](../deployments/README.md)                            |
| Current hosted state and troubleshooting                                        | [Hosted environments](deployment/hosted-environments.md)                       |
| Stacks deployed outside this repository                                         | [External deployments](deployment/hosted-environments.md#external-deployments) |
| E2E cases, selection, profile acceptance, credentials, and existing devnets     | [E2E environments](deployment/e2e-environments.md)                             |
| User-perceived latency benchmarks and Zone withdrawal exit latency              | [Benchmarks](deployment/benchmarks.md)                                         |
