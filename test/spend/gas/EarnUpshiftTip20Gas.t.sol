// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test } from "forge-std/Test.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { ITIP20Factory } from "tempo-std/interfaces/ITIP20Factory.sol";

import { EarnFactory } from "../../../src/earn/core/EarnFactory.sol";
import { EarnFees } from "../../../src/earn/core/EarnFees.sol";
import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { UpshiftEngine } from "../../../src/earn/engines/upshift/UpshiftEngine.sol";
import { FeeConfig } from "../../../src/interfaces/earn/EarnFeeTypes.sol";
import {
    DistributorConfig,
    EarnVaultControls,
    EngineMigrationMode
} from "../../../src/interfaces/earn/EarnVaultTypes.sol";
import { CoreMockToken } from "../../earn/helpers/EarnVaultMocks.sol";
import { MockUpshiftShareToken, MockUpshiftVault } from "../../earn/helpers/UpshiftEngineMocks.sol";
import { AsyncGasEngine } from "./EarnAsyncTip20Gas.t.sol";

/// @notice Shared TIP-20 world for the Upshift measurements: a real TIP-20 base asset and an EarnVault with no
///         fees, deployed through the EarnFactory as production stacks are.
abstract contract UpshiftTip20GasBase is Test {
    address internal constant PATH_USD = 0x20C0000000000000000000000000000000000000;
    bytes32 internal constant ISSUER_ROLE = keccak256("ISSUER_ROLE");

    ITIP20Factory internal tip20Factory = ITIP20Factory(StdPrecompiles.TIP20_FACTORY_ADDRESS);
    ITIP20Token internal usd;
    ITIP20Token internal earnShare;
    EarnVault internal earnVault;

    address internal holder = makeAddr("gas.holder");

    function _createUsd() internal {
        vm.warp(1_790_000_000);
        usd = ITIP20Token(
            tip20Factory.createToken("Open USD", "OUSD", "USD", ITIP20(PATH_USD), address(this), keccak256("OUSD"))
        );
        usd.grantRole(ISSUER_ROLE, address(this));
    }

    function _deployStack(address engine, bytes32 deploymentId) internal {
        EarnFactory earnFactory =
            new EarnFactory(address(tip20Factory), address(new EarnVault()), address(new EarnFees()));
        FeeConfig memory noFees;
        (address share, EarnVault vault,) = earnFactory.deploy(
            EarnFactory.DeployParams({
                deploymentId: deploymentId,
                engine: engine,
                owner: address(this),
                controls: EarnVaultControls({
                    emergencyGuardian: address(this),
                    asyncJanitor: address(this),
                    maxManagedAssets: 0,
                    migrationMode: EngineMigrationMode.OperatorEnabled
                }),
                distributorConfig: DistributorConfig(address(0), 0),
                fees: noFees,
                transferPolicyId: 0
            })
        );
        earnVault = vault;
        earnShare = ITIP20Token(share);
    }

    function _fundHolder() internal {
        usd.mint(holder, 10_000e6);
        // Residue that keeps the EarnVault's base-asset balance slot nonzero, as the other TIP-20 suites do.
        usd.mint(address(earnVault), 1);
        vm.startPrank(holder);
        usd.approve(address(earnVault), type(uint256).max);
        earnShare.approve(address(earnVault), type(uint256).max);
        earnVault.deposit(1000e6, holder, 1);
        vm.stopPrank();
    }
}

/// @notice UpshiftEngine paths on a real TIP-20 base asset under Tempo's hardfork, where every zero-to-nonzero
///         storage write is charged as a new slot (TIP-1000). The Upshift vault and its receipt token are the
///         test fixture, so their own storage is charged as EVM contract storage. Each call is measured with
///         `gasleft`; `FOUNDRY_PROFILE=spend forge test --match-path 'test/spend/gas/*'` writes snapshots/.
contract EarnUpshiftTip20GasTest is UpshiftTip20GasBase {
    MockUpshiftShareToken internal receipt;
    MockUpshiftVault internal upshift;
    UpshiftEngine internal engine;

    function setUp() public {
        _createUsd();
        receipt = new MockUpshiftShareToken("Upshift USD", "upUSD", 6);
        upshift = new MockUpshiftVault(address(usd), address(receipt));
        receipt.setVault(address(upshift));
        engine = new UpshiftEngine(upshift, address(this), 2 days, "Upshift USD", "upUSD");
        _deployStack(address(engine), bytes32("tempo-earn.upshift"));
        engine.initializeEarnVault(address(earnVault));
        _fundHolder();
    }

    function test_gasDepositReturning() public {
        vm.prank(holder);
        uint256 before = gasleft();
        earnVault.deposit(1000e6, holder, 1);
        vm.snapshotValue("earn-upshift-tip20", "deposit.returning", before - gasleft());
    }

    /// @dev One unit of base asset on the engine keeps its balance slot nonzero while a deposit passes through.
    function test_gasDepositReturningWithEngineResidue() public {
        usd.mint(address(engine), 1);
        vm.prank(holder);
        uint256 before = gasleft();
        earnVault.deposit(1000e6, holder, 1);
        vm.snapshotValue("earn-upshift-tip20", "deposit.returning.engine-residue", before - gasleft());
    }

    function test_gasRedeemInstant() public {
        vm.prank(holder);
        uint256 before = gasleft();
        earnVault.redeem(100e6, holder, 1);
        vm.snapshotValue("earn-upshift-tip20", "redeem.instant", before - gasleft());
    }

    function test_gasRequestRedeemFirst() public {
        vm.prank(holder);
        uint256 before = gasleft();
        earnVault.requestRedeem(100e6, "", holder);
        vm.snapshotValue("earn-upshift-tip20", "request.first", before - gasleft());
    }

    /// @dev A second request for the same claim date, while the first is open.
    function test_gasRequestRedeemSecond() public {
        vm.startPrank(holder);
        earnVault.requestRedeem(100e6, "", holder);
        uint256 before = gasleft();
        earnVault.requestRedeem(100e6, "", holder);
        vm.snapshotValue("earn-upshift-tip20", "request.second", before - gasleft());
        vm.stopPrank();
    }

    /// @dev The engine's own share of a second same-date request: the receiver, the vault's queue entry for
    ///      it, and the claim record, without the EarnVault's bookkeeping.
    function test_gasEngineRequestRedeemSecond() public {
        vm.prank(holder);
        earnVault.requestRedeem(100e6, "", holder);
        vm.prank(address(earnVault));
        uint256 before = gasleft();
        engine.requestRedeem(100e6, "");
        vm.snapshotValue("earn-upshift-tip20", "engine.request.second", before - gasleft());
    }

    /// @dev A keeper claims the request on the vault and settles it.
    function test_gasSettle() public {
        vm.prank(holder);
        bytes32 requestId = earnVault.requestRedeem(100e6, "", holder);
        vm.warp(block.timestamp + 2 days);
        uint256 before = gasleft();
        engine.settleRedeem(requestId);
        vm.snapshotValue("earn-upshift-tip20", "settle.claim", before - gasleft());
    }

    /// @dev The vault's operator already paid the request's receiver, so settlement only forwards the payout.
    function test_gasSettleAfterOperatorPaid() public {
        vm.prank(holder);
        bytes32 requestId = earnVault.requestRedeem(100e6, "", holder);
        (,,, uint256 year, uint256 month, uint256 day) = engine.getClaim(requestId);
        upshift.processAllClaimsByDate(year, month, day, 10);
        uint256 before = gasleft();
        engine.settleRedeem(requestId);
        vm.snapshotValue("earn-upshift-tip20", "settle.operator-paid", before - gasleft());
    }
}

/// @notice The same EarnVault over the mock async engine with no fees: the EarnVault's own share of a queued
///         request and its finalization, which the Upshift rows above add their engine cost to.
contract EarnUpshiftTip20FloorGasTest is UpshiftTip20GasBase {
    AsyncGasEngine internal engine;

    function setUp() public {
        _createUsd();
        engine = new AsyncGasEngine(CoreMockToken(address(usd)));
        _deployStack(address(engine), bytes32("tempo-earn.async-floor"));
        engine.setCore(earnVault);
        usd.mint(address(engine), 1);
        _fundHolder();
    }

    function test_gasRequestRedeemFirst() public {
        vm.prank(holder);
        uint256 before = gasleft();
        earnVault.requestRedeem(100e6, "", holder);
        vm.snapshotValue("earn-upshift-tip20", "floor.request.first", before - gasleft());
    }

    function test_gasRequestRedeemSecond() public {
        vm.startPrank(holder);
        earnVault.requestRedeem(100e6, "", holder);
        uint256 before = gasleft();
        earnVault.requestRedeem(100e6, "", holder);
        vm.snapshotValue("earn-upshift-tip20", "floor.request.second", before - gasleft());
        vm.stopPrank();
    }

    function test_gasSolve() public {
        vm.prank(holder);
        bytes32 requestId = earnVault.requestRedeem(100e6, "", holder);
        uint256 before = gasleft();
        engine.solve(requestId, 100e6);
        vm.snapshotValue("earn-upshift-tip20", "floor.finalize", before - gasleft());
    }
}
