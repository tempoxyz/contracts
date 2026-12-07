# Deployment tooling

This private workspace package deploys and inspects Tempo Earn stacks: a vault, its share token
and the engine that holds its position in a yield venue. A [profile](../profiles/README.md) describes
the intended stack. The deployment record stores what was created; `pnpm earn` checks it against the chain. See the
[runbook](../docs/deployment/deployment.md) for signing and handoffs.

## Exports

[Package entries](package.json) separate the [browser API](index.ts) from the [Node API](node.ts).
The [operations entry](operations.ts) includes steps that invoke Forge and needs Node for those steps. Contract ABIs come
from the [generator](abis/generate.ts) or, for contracts built elsewhere, [external ABIs](abis/external.ts).

## Layout

[Chain clients](chain/), the [profile and record lifecycle](core/), and
[modules for optional features](modules/) share one [interface for profile fields and deployment steps](modules/module.ts).

### Extending

Register profile fields in [slices](modules/slices.ts), steps in the [module registry](modules/index.ts),
and CLI operations in [commands](modules/commands.ts). For a new engine see the
[engine recipe](../docs/earn/integrations/engines.md#adding-an-engine).

## Registries

To inspect a hosted deployment, `loadHostedProfileStack` combines its recorded addresses with live reads. A test fixture is separate:
[the E2E harness](../docs/deployment/e2e-environments.md) supplies it. A recorded address is not
proof that a feature is enabled on that network.
