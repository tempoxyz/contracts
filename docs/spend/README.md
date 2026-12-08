# Card spend

Card spend on Tempo from balances cardholders keep in their own accounts: public or private (in a
Zone), in stablecoin or in Tempo Earn shares, for each card provider. Two providers are integrated:
[Bridge](bridge/README.md), on its spender factory and clones, and [Rain](rain/README.md), on its
collateral contracts. Both providers' contracts are used as they are.

The `spend` domain sits in the repository's one Foundry project beside [Earn](../earn/architecture/system.md)
and the [Zone router](../zone/README.md). It imports Earn from [`src/earn/`](../../src/earn/) and the
Zone router from [`src/zone/`](../../src/zone/) by relative path rather than copies.

## How it works

- **Core.** Every program is a `CardSpender` over one provider engine, its `ICardProvider`, deployed by
  `CardFactory`, as an Earn vault sits over an engine. The program is the address cardholders' access keys
  and the Zone's router point at: `spend` for a public spend, `spendFrom` for a private one, which only a
  router its `ZoneRouterFactory` deployed and that lists it may call. It never changes; a provider replaces
  it with a new one. [design.md](design.md).
- **Bridge.** `BridgeProvider` has the program pay through its Bridge spender clone and the "TS" handler, so
  Bridge's factory governs every spend. [bridge/](bridge/README.md).
- **Rain.** `RainProvider` authorizes Rain collateral contracts, and the program pays into them directly.
  [rain/](rain/README.md).

## Running it

Spend tests run on Tempo's real precompiles, under their own Foundry profile. From the repository
root:

```bash
pnpm deps
FOUNDRY_PROFILE=spend-ci forge test
```

The E2E runs need Docker, Node 22 and pnpm. From the repository root:

```bash
pnpm e2e:cards -- --earn         # Rain, on the core contracts
pnpm e2e:bridge -- --earn        # Bridge, on a CardSpender through its clone and handler
```

`script/spend/bridge/smoke.sh` runs Bridge's stack against a Tempo dev node, and
`script/spend/rain/build-fixture.sh --verify --check` checks a fresh build of Rain's contracts against the
bytecode Rain deployed on Polygon, and the committed fixture against that build, without rewriting it.
