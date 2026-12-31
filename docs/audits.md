# Audits

This page owns audit coverage for every contract the repository deploys: the completed reports, the
commit each covered, and whether each contract has changed since.

[Sigma Prime](https://sigmaprime.io) reviewed Earn twice in August 2026 and card spend once in
November 2026. All Earn findings are resolved. Each card spend finding is resolved or closed. The
reports are in [`audits/`](../audits/), except the Zones & Earn Review, which is in
[tempoxyz/tempo](https://github.com/tempoxyz/tempo/blob/main/audits/2026-08-sigma-prime-zones-earn-v1.1.pdf).
Each report is authoritative for its own scope. The Earn reports' final commits predate this
repository, which starts at `62babdf`.

| Report                                                                                                            | Auditor     | Version | Date          | Final commit |
| ----------------------------------------------------------------------------------------------------------------- | ----------- | ------- | ------------- | ------------ |
| [Zones & Earn Review](https://github.com/tempoxyz/tempo/blob/main/audits/2026-08-sigma-prime-zones-earn-v1.1.pdf) | Sigma Prime | 1.1     | August 2026   | `d0160d2`    |
| [PropAMM & Earn Review](../audits/2026-08-sigma-prime-propamm-earn-v2.0.pdf)                                      | Sigma Prime | 2.0     | August 2026   | `e8e393a`    |
| [Card Spender Contracts](../audits/2026-11-sigma-prime-card-spender-v2.0.pdf)                                     | Sigma Prime | 2.0     | November 2026 | `bc8b114`    |

The Zones & Earn Review covered `EarnVault` and `EarnFees` vault and fee accounting,
`ERC4626Engine`, `SingleZoneEarnRouter` and `EarnContributionController`. The PropAMM & Earn
Review covered `EarnMerkleRewardDistributor`, `VedaEngine`, `VedaForwardingSolver`,
`VedaPeripheryRegistry`, the `EarnVault` asynchronous redemption integration, and the DirectPropAMM
pool contract outside this repository. The Card Spender Contracts review covered `CardFactory`,
`CardSpender`, the `CardSpend` library, `BridgeProvider`, `SpenderTempoSpend` and `RainProvider` at
`b501f9c`, when they lived in `cards/src/`. Sigma Prime checked the fixes from #63 at `bc8b114`.

## Coverage

Every contract in [`src/`](../src/) that is deployed. A report covers a contract only at its final
commit, so a contract that changed since is not covered as it is now. "Changed since" says whether
the contract changed after the report: "before publication" marks changes between the report's final
commit and `62babdf`, which this repository does not hold, and the numbers list every pull request
since `62babdf` (`bc8b114` for the card contracts) whose diff changes the contract's code
rather than only its comments, NatSpec, imports, or file path. Libraries count with the contracts they compile into (`EarnFeeMath` into `EarnVault` and
`EarnFees`, `SpenderAuth` into each spender), and so does the abstract `ZoneEndpoint`
with `EarnEndpoint` and `BridgeCardEndpoint`. To list them, run
`git log --follow --oneline 62babdf.. -- <source>` for the contract and each library it compiles in.

Any pull request that changes a contract in this table must update its row in the same pull
request, adding its own number to "Changed since".

| Contract                                                                                  | Last audited                                                                                                      | Changed since                                                                                                                                               |
| ----------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [`EarnVault`](../src/earn/core/EarnVault.sol)                                             | Zones & Earn v1.1 (async redemption: PropAMM & Earn v2.0)                                                         | Yes: before publication, then #53, #70, #72, #80, #81, #83, #88, #89, #90, #94, #97, #103, #106, #109, #110, #113, #114, #119, #123, #131, #143, #257, #266 |
| [`EarnFees`](../src/earn/core/EarnFees.sol)                                               | Zones & Earn v1.1                                                                                                 | Yes: before publication, then #53, #72, #81, #83, #94, #98, #103, #106, #109, #113, #119, #123, #124, #131, #143                                            |
| [`EarnFactory`](../src/earn/core/EarnFactory.sol)                                         | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`ERC4626Engine`](../src/earn/engines/erc4626/ERC4626Engine.sol)                          | Zones & Earn v1.1                                                                                                 | Yes: before publication, then #70, #83, #88                                                                                                                 |
| [`ERC4626EngineFactory`](../src/earn/engines/erc4626/ERC4626EngineFactory.sol)            | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`HoldEngine`](../src/earn/engines/hold/HoldEngine.sol)                                   | Not audited                                                                                                       | n/a (added in `5f8ee98`)                                                                                                                                    |
| [`PropAMMEngine`](../src/earn/engines/propamm/PropAMMEngine.sol)                          | Not audited (experimental)                                                                                        | n/a                                                                                                                                                         |
| [`UpshiftEngine`](../src/earn/engines/upshift/UpshiftEngine.sol)                          | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`UpshiftRedeemReceiver`](../src/earn/engines/upshift/UpshiftRedeemReceiver.sol)          | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`VedaEngine`](../src/earn/engines/veda/VedaEngine.sol)                                   | PropAMM & Earn v2.0                                                                                               | Yes: #83, #94, #96, #115, #118, #122, #127, #143                                                                                                            |
| [`VedaForwardingSolver`](../src/earn/engines/veda/VedaForwardingSolver.sol)               | PropAMM & Earn v2.0                                                                                               | Yes: #122                                                                                                                                                   |
| [`VedaPeripheryRegistry`](../src/earn/engines/veda/VedaPeripheryRegistry.sol)             | PropAMM & Earn v2.0                                                                                               | No: file path and imports only                                                                                                                              |
| [`EarnContributionController`](../src/earn/rewards/EarnContributionController.sol)        | Zones & Earn v1.1                                                                                                 | Yes: before publication, then #70, #83, #100                                                                                                                |
| [`EarnMerkleRewardDistributor`](../src/earn/rewards/EarnMerkleRewardDistributor.sol)      | PropAMM & Earn v2.0                                                                                               | Yes: before publication, then #70, #83, #102, #122, #125                                                                                                    |
| [`EarnRewardsFactory`](../src/earn/rewards/EarnRewardsFactory.sol)                        | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`SingleZoneEarnRouter`](../src/earn/router/SingleZoneEarnRouter.sol)                     | Zones & Earn v1.1                                                                                                 | Yes: before publication, then #53, #70, #72, #107, #111, #115, #120                                                                                         |
| [`ZoneRouter`](../src/zone/ZoneRouter.sol): op 0 Deposit, op 1 Redeem, op 2 Spend         | Not audited (ops 0 and 1 copy `SingleZoneEarnRouter`'s logic, but no report covers this contract)                 | n/a                                                                                                                                                         |
| [`ZoneRouterFactory`](../src/zone/ZoneRouterFactory.sol)                                  | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`SendSpender`](../src/zone/spenders/SendSpender.sol)                                     | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`EarnEndpoint`](../src/endpoints/EarnEndpoint.sol)                                       | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`CardFactory`](../src/spend/CardFactory.sol)                                             | Card Spender v2.0                                                                                                 | No: file path, imports and NatSpec only                                                                                                                     |
| [`CardSpender`](../src/spend/CardSpender.sol)                                             | Card Spender v2.0                                                                                                 | Yes: #88, #93, #101, #121, #131, #143                                                                                                                       |
| [`BridgeProvider`](../src/spend/providers/bridge/BridgeProvider.sol)                      | Card Spender v2.0                                                                                                 | No: file path, imports and NatSpec only                                                                                                                     |
| [`BridgeCardEndpoint`](../src/endpoints/BridgeCardEndpoint.sol)                           | Not audited                                                                                                       | n/a                                                                                                                                                         |
| [`SpenderTempoSpend`](../src/spend/providers/bridge/SpenderTempoSpend.sol) ("TS" handler) | Card Spender v2.0; Bridge's vendored base code it compiles in is listed in [`VENDORED.md`](../vendor/VENDORED.md) | Yes: #101                                                                                                                                                   |
| [`RainProvider`](../src/spend/providers/rain/RainProvider.sol)                            | Card Spender v2.0                                                                                                 | Yes: #112, #117, #127                                                                                                                                       |

No report covers:

- the Foundry deployment scripts in `script/` and the profile lifecycle tooling in `deployments/`;
- the oracle and rebalance controller used with a DirectPropAMM pool;
- contracts under `src/demo/`, which are never deployed, and offchain services; or
- the external venue, Zone, token, oracle, and pool dependencies.

Before a release, review every contract it deploys that is not audited or has changed since, and
record that review alongside the deployment's operational evidence.

Veda's own BoringVault audits are published at
[docs.veda.tech](https://docs.veda.tech/security-and-risk-controls/audits).
