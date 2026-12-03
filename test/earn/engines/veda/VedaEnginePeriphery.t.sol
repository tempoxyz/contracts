// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { VedaEngine } from "../../../../src/earn/engines/veda/VedaEngine.sol";
import { VedaPeripheryRegistry } from "../../../../src/earn/engines/veda/VedaPeripheryRegistry.sol";
import { IEarnEngineAsyncRedeem } from "../../../../src/interfaces/earn/engines/IEarnEngineAsyncRedeem.sol";
import { IAccountant } from "../../../../src/interfaces/external/veda/IAccountant.sol";
import { IBoringQueue } from "../../../../src/interfaces/external/veda/IBoringQueue.sol";
import { IBoringVault } from "../../../../src/interfaces/external/veda/IBoringVault.sol";
import { ITeller } from "../../../../src/interfaces/external/veda/ITeller.sol";
import { IVedaPeripheryRegistry } from "../../../../src/interfaces/external/veda/IVedaPeripheryRegistry.sol";
import {
    FreshnessAccountant,
    MockAccountant,
    MockAsset,
    MockBoringVault,
    MockCore,
    MockQueue,
    MockTeller,
    MockVedaRegistry
} from "../../helpers/VedaEngineMocks.sol";
import { VedaEngineTestBase } from "../../helpers/VedaEngineTestBase.sol";

contract VedaEnginePeripheryTest is VedaEngineTestBase {
    function testRegistryBindsExactlyOneEngine() public {
        assertEq(registry.engine(), address(engine));
        VedaEngine secondEngine = new VedaEngine(
            IVedaPeripheryRegistry(address(registry)), address(this), MAX_RATE_AGE, "Second Wrapper", "vSECOND"
        );

        vm.expectRevert(abi.encodeWithSelector(VedaPeripheryRegistry.EngineAlreadyBound.selector, address(engine)));
        registry.bindEngine(address(secondEngine));
        assertEq(registry.engine(), address(engine));

        MockCore secondCore = new MockCore(asset);
        secondCore.setEngine(secondEngine);
        vm.expectRevert(
            abi.encodeWithSelector(VedaEngine.RegistryEngineMismatch.selector, address(secondEngine), address(engine))
        );
        secondEngine.initializeEarnVault(address(secondCore));
    }

    function testOnlyBoringVaultOwnerCanBindEngine() public {
        VedaPeripheryRegistry unboundRegistry = new VedaPeripheryRegistry(IBoringVault(address(vault)), address(asset));
        unboundRegistry.setVedaPeriphery(
            ITeller(address(teller)), IBoringQueue(address(queue)), IAccountant(address(accountant))
        );
        VedaEngine unboundEngine = new VedaEngine(
            IVedaPeripheryRegistry(address(unboundRegistry)), address(this), MAX_RATE_AGE, "Unbound Wrapper", "vUNBOUND"
        );

        vm.prank(address(0xDEAD));
        vm.expectRevert(
            abi.encodeWithSelector(VedaPeripheryRegistry.NotBoringVaultOwner.selector, address(0xDEAD), address(this))
        );
        unboundRegistry.bindEngine(address(unboundEngine));

        unboundRegistry.bindEngine(address(unboundEngine));
        assertEq(unboundRegistry.engine(), address(unboundEngine));
    }

    /// @notice Binding the zero engine is rejected as a zero address before the code check.
    function testBindEngineRejectsZeroEngine() public {
        VedaPeripheryRegistry unboundRegistry = new VedaPeripheryRegistry(IBoringVault(address(vault)), address(asset));
        vm.expectRevert(VedaPeripheryRegistry.ZeroAddress.selector);
        unboundRegistry.bindEngine(address(0));
        assertEq(unboundRegistry.engine(), address(0));
    }

    /// @notice Binding an engine without code is rejected by name, before any wiring read.
    function testBindEngineRejectsCodelessEngine() public {
        VedaPeripheryRegistry unboundRegistry = new VedaPeripheryRegistry(IBoringVault(address(vault)), address(asset));
        address codeless = makeAddr("codeless engine");
        vm.expectRevert(abi.encodeWithSelector(VedaPeripheryRegistry.InvalidVedaEngine.selector, codeless));
        unboundRegistry.bindEngine(codeless);
        assertEq(unboundRegistry.engine(), address(0));
    }

    /// @notice A zero BoringVault or base asset is rejected as a zero address before the code check.
    function testRegistryConstructorRejectsZeroVaultOrAsset() public {
        vm.expectRevert(VedaPeripheryRegistry.ZeroAddress.selector);
        this.deployRegistry(address(0), address(asset));
        vm.expectRevert(VedaPeripheryRegistry.ZeroAddress.selector);
        this.deployRegistry(address(vault), address(0));
    }

    /// @notice A BoringVault or base asset without code is rejected.
    function testRegistryConstructorRejectsCodelessVaultOrAsset() public {
        address codeless = makeAddr("codeless periphery");
        vm.expectRevert(abi.encodeWithSelector(VedaPeripheryRegistry.InvalidVedaPeriphery.selector, codeless));
        this.deployRegistry(codeless, address(asset));
        vm.expectRevert(abi.encodeWithSelector(VedaPeripheryRegistry.InvalidVedaPeriphery.selector, codeless));
        this.deployRegistry(address(vault), codeless);
    }

    function deployRegistry(address boringVault, address baseAsset) external returns (VedaPeripheryRegistry) {
        return new VedaPeripheryRegistry(IBoringVault(boringVault), baseAsset);
    }

    function testPeripheryActivationRejectsStaleAccountant() public {
        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(2e6);
        registry.setVedaPeriphery(
            ITeller(address(newTeller)), IBoringQueue(address(newQueue)), IAccountant(address(newAccountant))
        );
        uint64 updatedAt = newAccountant.lastStrategistUpdateTimestamp();
        vm.warp(uint256(updatedAt) + MAX_RATE_AGE + 1);

        vm.expectRevert(
            abi.encodeWithSelector(VedaEngine.StaleAccountantRate.selector, updatedAt, block.timestamp, MAX_RATE_AGE)
        );
        engine.syncVedaPeriphery(1_900_000, 2_100_000);

        assertEq(address(engine.accountant()), address(accountant));
        assertEq(engine.peripheryVersion(), 1);
    }

    function testPeripheryActivationRejectsQueueWithoutTracking() public {
        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(2e6);
        newQueue.setTrackWithdrawsOnChain(false);
        registry.setVedaPeriphery(
            ITeller(address(newTeller)), IBoringQueue(address(newQueue)), IAccountant(address(newAccountant))
        );

        vm.expectRevert(abi.encodeWithSelector(VedaEngine.QueueTrackingDisabled.selector, address(newQueue)));
        engine.syncVedaPeriphery(1_900_000, 2_100_000);

        assertEq(address(engine.queue()), address(queue));
        assertEq(engine.peripheryVersion(), 1);
    }

    function testImmediateOnlyDeploymentCanActivateQueueLater() public {
        MockAsset immediateAsset = new MockAsset();
        MockBoringVault immediateVault = new MockBoringVault(address(immediateAsset), 6);
        MockAccountant immediateAccountant = new MockAccountant(immediateVault, address(immediateAsset));
        MockTeller immediateTeller = new MockTeller(immediateVault, immediateAccountant, address(immediateAsset));
        VedaPeripheryRegistry immediateRegistry =
            new VedaPeripheryRegistry(IBoringVault(address(immediateVault)), address(immediateAsset));
        immediateRegistry.setVedaPeriphery(
            ITeller(address(immediateTeller)), IBoringQueue(address(0)), IAccountant(address(immediateAccountant))
        );
        VedaEngine immediateEngine = new VedaEngine(
            IVedaPeripheryRegistry(address(immediateRegistry)),
            address(this),
            MAX_RATE_AGE,
            "Immediate Veda Vault",
            "ivVAULT"
        );
        immediateRegistry.bindEngine(address(immediateEngine));
        MockCore immediateCore = new MockCore(immediateAsset);
        immediateCore.setEngine(immediateEngine);
        immediateEngine.initializeEarnVault(address(immediateCore));
        immediateCore.setDepositsPaused(true);

        assertEq(address(immediateEngine.queue()), address(0));
        assertFalse(immediateEngine.supportsInterface(type(IEarnEngineAsyncRedeem).interfaceId));

        immediateAsset.mint(address(immediateCore), 10);
        assertEq(immediateCore.deposit(10), 10);
        assertEq(immediateCore.redeem(10, receiver, 10), 10);
        assertEq(immediateAsset.balanceOf(receiver), 10);

        immediateVault.mint(address(immediateEngine), 5);
        vm.expectRevert(VedaEngine.QueueUnavailable.selector);
        immediateCore.requestRedeem(5, address(immediateAsset), 0, 3600);
        assertEq(immediateVault.balanceOf(address(immediateEngine)), 5);

        MockQueue enabledQueue = new MockQueue(immediateVault, immediateAccountant);
        immediateRegistry.setVedaPeriphery(
            ITeller(address(immediateTeller)),
            IBoringQueue(address(enabledQueue)),
            IAccountant(address(immediateAccountant))
        );

        immediateCore.setDepositsPaused(false);
        vm.expectRevert(VedaEngine.DepositsNotPaused.selector);
        immediateEngine.syncVedaPeriphery(1e6, 1e6);
        assertEq(address(immediateEngine.queue()), address(0));

        immediateCore.setDepositsPaused(true);
        immediateEngine.syncVedaPeriphery(1e6, 1e6);
        assertEq(address(immediateEngine.queue()), address(enabledQueue));
        assertTrue(immediateEngine.supportsInterface(type(IEarnEngineAsyncRedeem).interfaceId));

        bytes32 id = immediateCore.requestRedeem(5, address(immediateAsset), 0, 3600);
        assertEq(immediateEngine.claimQueue(id), address(enabledQueue));
        assertEq(immediateEngine.openClaimsByQueue(address(enabledQueue)), 1);
    }

    function testQueueRotationPreservesOldClaimCancellationById() public {
        bytes32 id = _request(40);

        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(1e6);
        _rotate(newTeller, newQueue, newAccountant, 1e6, 1e6);

        assertEq(engine.claimQueue(id), address(queue));
        assertEq(engine.openClaimsByQueue(address(queue)), 1);
        assertEq(engine.openClaimsByQueue(address(newQueue)), 0);
        assertEq(core.cancelRedeem(id), 40);
        assertEq(vault.balanceOf(address(engine)), 40);
        assertEq(engine.openClaimsByQueue(address(queue)), 0);
        (VedaEngine.ClaimStatus status,) = engine.getClaim(id);
        assertEq(uint256(status), uint256(VedaEngine.ClaimStatus.Cancelled));
    }

    function testQueueRotationKeepsPerQueueCountsAndStandingAllowances() public {
        bytes32 oldId = _request(40);
        assertEq(vault.allowance(address(engine), address(queue)), 1);

        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(1e6);
        _rotate(newTeller, newQueue, newAccountant, 1e6, 1e6);
        assertEq(vault.allowance(address(engine), address(queue)), 0);
        assertEq(vault.allowance(address(engine), address(newQueue)), 1);

        bytes32 newId = _request(30);
        assertEq(engine.openClaimsByQueue(address(queue)), 1);
        assertEq(engine.openClaimsByQueue(address(newQueue)), 1);
        assertEq(engine.unresolvedClaimCount(), 2);

        // Reinstalling the first Queue makes its parked count active again and parks the second Queue's.
        uint256 rate = accountant.getRate();
        _rotate(teller, queue, accountant, rate, rate);
        assertEq(engine.openClaimsByQueue(address(queue)), 1);
        assertEq(engine.openClaimsByQueue(address(newQueue)), 1);
        assertEq(vault.allowance(address(engine), address(queue)), 1);
        assertEq(vault.allowance(address(engine), address(newQueue)), 0);

        assertEq(core.cancelRedeem(newId), 30);
        assertEq(engine.openClaimsByQueue(address(newQueue)), 0);
        assertEq(core.cancelRedeem(oldId), 40);
        assertEq(engine.openClaimsByQueue(address(queue)), 0);
        assertEq(engine.unresolvedClaimCount(), 0);
    }

    function testQueueRemovalDisablesNewRequestsButPreservesExistingCancellation() public {
        bytes32 id = _request(40);

        registry.setVedaPeriphery(ITeller(address(teller)), IBoringQueue(address(0)), IAccountant(address(accountant)));
        engine.syncVedaPeriphery(1e6, 1e6);

        assertEq(address(engine.queue()), address(0));
        assertFalse(engine.supportsInterface(type(IEarnEngineAsyncRedeem).interfaceId));
        assertEq(engine.claimQueue(id), address(queue));

        vault.mint(address(engine), 1);
        vm.expectRevert(VedaEngine.QueueUnavailable.selector);
        core.requestRedeem(1, address(asset), 0, 3600);

        assertEq(core.cancelRedeem(id), 40);
        assertEq(engine.openClaimsByQueue(address(queue)), 0);
        (VedaEngine.ClaimStatus status,) = engine.getClaim(id);
        assertEq(uint256(status), uint256(VedaEngine.ClaimStatus.Cancelled));
    }

    function testQueueRotationRejectsActiveCrossQueueRequestIdCollision() public {
        bytes32 id = _request(40);

        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(1e6);
        _rotate(newTeller, newQueue, newAccountant, 1e6, 1e6);

        // A fresh Queue starts its nonce at one. In the same block, identical request terms would
        // produce the same request ID, so the second request must roll back instead of overwriting.
        vault.mint(address(engine), 40);
        vm.expectRevert(abi.encodeWithSelector(VedaEngine.DuplicateRequest.selector, id));
        core.requestRedeem(40, address(asset), 0, 3600);
        assertEq(vault.balanceOf(address(engine)), 40);
        assertEq(engine.claimQueue(id), address(queue));
    }

    function testQueueRotationRejectsHistoricalCrossQueueRequestIdCollision() public {
        bytes32 id = _request(40);
        assertEq(core.cancelRedeem(id), 40);

        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(1e6);
        _rotate(newTeller, newQueue, newAccountant, 1e6, 1e6);

        vm.expectRevert(abi.encodeWithSelector(VedaEngine.DuplicateRequest.selector, id));
        core.requestRedeem(40, address(asset), 0, 3600);
        assertEq(vault.balanceOf(address(engine)), 40);
        assertEq(engine.claimQueue(id), address(queue));
    }

    function testOnlyBoringVaultOwnerCanPublishPeriphery() public {
        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(1e6);

        vm.prank(address(0xDEAD));
        vm.expectRevert(
            abi.encodeWithSelector(VedaPeripheryRegistry.NotBoringVaultOwner.selector, address(0xDEAD), address(this))
        );
        registry.setVedaPeriphery(
            ITeller(address(newTeller)), IBoringQueue(address(newQueue)), IAccountant(address(newAccountant))
        );

        vault.transferOwnership(address(0xDEAD));
        vm.prank(address(0xDEAD));
        registry.setVedaPeriphery(
            ITeller(address(newTeller)), IBoringQueue(address(newQueue)), IAccountant(address(newAccountant))
        );
        assertEq(registry.version(), 2);
    }

    function testSyncVedaPeripheryRejectsRateOutsideOwnerBounds() public {
        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(2e6);
        registry.setVedaPeriphery(
            ITeller(address(newTeller)), IBoringQueue(address(newQueue)), IAccountant(address(newAccountant))
        );

        vm.expectRevert(abi.encodeWithSelector(VedaEngine.VedaRateOutOfBounds.selector, 2e6, 900_000, 1_100_000));
        engine.syncVedaPeriphery(900_000, 1_100_000);
    }

    function testRegistryRejectsMismatchedPeriphery() public {
        MockAsset otherAsset = new MockAsset();
        MockAccountant wrongAccountant = new MockAccountant(vault, address(otherAsset));
        MockTeller wrongTeller = new MockTeller(vault, wrongAccountant, address(asset));
        MockQueue wrongQueue = new MockQueue(vault, wrongAccountant);

        vm.expectRevert(
            abi.encodeWithSelector(
                VedaPeripheryRegistry.InvalidVedaPeripheryWiring.selector,
                address(wrongAccountant),
                address(asset),
                address(otherAsset)
            )
        );
        registry.setVedaPeriphery(
            ITeller(address(wrongTeller)), IBoringQueue(address(wrongQueue)), IAccountant(address(wrongAccountant))
        );
    }

    function testInitializeEarnVaultRequiresRegistryBinding() public {
        VedaPeripheryRegistry unboundRegistry = new VedaPeripheryRegistry(IBoringVault(address(vault)), address(asset));
        unboundRegistry.setVedaPeriphery(
            ITeller(address(teller)), IBoringQueue(address(queue)), IAccountant(address(accountant))
        );
        VedaEngine unboundEngine = new VedaEngine(
            IVedaPeripheryRegistry(address(unboundRegistry)), address(this), MAX_RATE_AGE, "Unbound Wrapper", "vUNBOUND"
        );
        MockCore unboundCore = new MockCore(asset);
        unboundCore.setEngine(unboundEngine);

        vm.expectRevert(
            abi.encodeWithSelector(VedaEngine.RegistryEngineMismatch.selector, address(unboundEngine), address(0))
        );
        unboundEngine.initializeEarnVault(address(unboundCore));

        unboundRegistry.bindEngine(address(unboundEngine));
        unboundEngine.initializeEarnVault(address(unboundCore));
        assertEq(unboundEngine.earnVault(), address(unboundCore));
    }

    function testSyncVedaPeripheryIsWrapperOwnerOnly() public {
        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(1e6);
        registry.setVedaPeriphery(
            ITeller(address(newTeller)), IBoringQueue(address(newQueue)), IAccountant(address(newAccountant))
        );

        vm.prank(address(0xDEAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xDEAD)));
        engine.syncVedaPeriphery(1e6, 1e6);
    }

    function testConstructorRejectsZeroRegistry() public {
        vm.expectRevert(VedaEngine.ZeroAddress.selector);
        new VedaEngine(IVedaPeripheryRegistry(address(0)), address(this), MAX_RATE_AGE, "Veda Vault", "vVAULT");
    }

    function testConstructorRejectsRegistryWithoutPublishedPeriphery() public {
        VedaPeripheryRegistry unpublished = new VedaPeripheryRegistry(IBoringVault(address(vault)), address(asset));
        vm.expectRevert(VedaEngine.NoPublishedVedaPeriphery.selector);
        new VedaEngine(
            IVedaPeripheryRegistry(address(unpublished)), address(this), MAX_RATE_AGE, "Veda Vault", "vVAULT"
        );
    }

    function testSetMaxRateAgeRejectsZero() public {
        vm.expectRevert(VedaEngine.InvalidMaxRateAge.selector);
        engine.setMaxRateAge(0);
        assertEq(engine.maxRateAge(), MAX_RATE_AGE);
    }

    function testConstructorRejectsEmptyNameOrSymbol() public {
        vm.expectRevert(VedaEngine.EmptyMetadata.selector);
        this.deployVedaEngine("", "vVAULT");

        vm.expectRevert(VedaEngine.EmptyMetadata.selector);
        this.deployVedaEngine("Veda Vault", "");
    }

    function deployVedaEngine(string calldata name, string calldata symbol) external returns (VedaEngine) {
        return new VedaEngine(IVedaPeripheryRegistry(address(registry)), address(this), MAX_RATE_AGE, name, symbol);
    }

    function testConstructorAcceptsAtMost77ShareDecimals() public {
        _deployVedaStack(77);
        assertEq(engine.shareScale(), 1e77);

        MockBoringVault wideVault = new MockBoringVault(address(asset), 78);
        MockAccountant wideAccountant = new MockAccountant(wideVault, address(asset));
        MockVedaRegistry wideRegistry = new MockVedaRegistry();
        wideRegistry.setPeriphery(
            address(wideVault),
            address(asset),
            address(new MockTeller(wideVault, wideAccountant, address(asset))),
            address(0),
            address(wideAccountant),
            1
        );
        vm.expectRevert(VedaEngine.InvalidVenueShareDecimals.selector);
        new VedaEngine(
            IVedaPeripheryRegistry(address(wideRegistry)), address(this), MAX_RATE_AGE, "Veda Vault", "vVAULT"
        );
    }

    function testConstructorRejectsMiswiredPeripheryFromAnyRegistry() public {
        MockBoringVault otherVault = new MockBoringVault(address(asset), 6);
        MockTeller miswiredTeller = new MockTeller(otherVault, accountant, address(asset));
        MockVedaRegistry looseRegistry = new MockVedaRegistry();
        looseRegistry.setPeriphery(
            address(vault), address(asset), address(miswiredTeller), address(queue), address(accountant), 1
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                VedaEngine.InvalidVedaPeripheryWiring.selector,
                address(miswiredTeller),
                address(vault),
                address(otherVault)
            )
        );
        new VedaEngine(
            IVedaPeripheryRegistry(address(looseRegistry)), address(this), MAX_RATE_AGE, "Veda Vault", "vVAULT"
        );
    }

    function testConstructorRejectsCodelessPeripheryFromAnyRegistry() public {
        address codeless = makeAddr("codeless-teller");
        MockVedaRegistry looseRegistry = new MockVedaRegistry();
        looseRegistry.setPeriphery(address(vault), address(asset), codeless, address(queue), address(accountant), 1);

        vm.expectRevert(abi.encodeWithSelector(VedaEngine.InvalidVedaPeriphery.selector, codeless));
        new VedaEngine(
            IVedaPeripheryRegistry(address(looseRegistry)), address(this), MAX_RATE_AGE, "Veda Vault", "vVAULT"
        );
    }

    function testSyncRejectsRegistryReportingNoPublishedVersion() public {
        MockVedaRegistry looseRegistry = new MockVedaRegistry();
        looseRegistry.setPeriphery(
            address(vault), address(asset), address(teller), address(queue), address(accountant), 1
        );
        VedaEngine looseEngine = new VedaEngine(
            IVedaPeripheryRegistry(address(looseRegistry)), address(this), MAX_RATE_AGE, "Veda Vault", "vVAULT"
        );

        looseRegistry.setVersion(0);
        vm.expectRevert(VedaEngine.NoPublishedVedaPeriphery.selector);
        looseEngine.syncVedaPeriphery(1e6, 1e6);
        assertEq(looseEngine.peripheryVersion(), 1);
    }

    function testSyncRejectsZeroOrInvertedRateBounds() public {
        vm.expectRevert(abi.encodeWithSelector(VedaEngine.InvalidVedaRateBounds.selector, 0, 2e6));
        engine.syncVedaPeriphery(0, 2e6);

        vm.expectRevert(abi.encodeWithSelector(VedaEngine.InvalidVedaRateBounds.selector, 2e6, 1e6));
        engine.syncVedaPeriphery(2e6, 1e6);
    }

    function testRotatingAwayFromReinstalledQueueParksOnlyItsOpenClaims() public {
        bytes32 id = _request(40);
        (MockAccountant newAccountant, MockTeller newTeller, MockQueue newQueue) = _newPeriphery(1e6);
        _rotate(newTeller, newQueue, newAccountant, 1e6, 1e6);
        _rotate(teller, queue, accountant, 1e6, 1e6);
        assertEq(engine.openClaimsByQueue(address(queue)), 1);

        // Reinstalling the first Queue took its parked count back, so parking it again counts the claim once.
        _rotate(newTeller, newQueue, newAccountant, 1e6, 1e6);
        assertEq(engine.openClaimsByQueue(address(queue)), 1);
        assertEq(engine.openClaimsByQueue(address(newQueue)), 0);
        assertEq(core.cancelRedeem(id), 40);
        assertEq(engine.openClaimsByQueue(address(queue)), 0);
        assertEq(engine.unresolvedClaimCount(), 0);
    }
}

/// @dev Runs on an Accountant whose freshness getters answer with configured data.
contract VedaEngineAccountantFreshnessTest is VedaEngineTestBase {
    FreshnessAccountant freshness;

    function setUp() public override {
        vm.warp(30 days);
        super.setUp();
        freshness = new FreshnessAccountant(vault, address(asset));
        _rotate(new MockTeller(vault, freshness, address(asset)), new MockQueue(vault, freshness), freshness, 1e6, 1e6);
    }

    function testStepAccountantStateDrivesFreshness() public {
        uint64 updatedAt = uint64(block.timestamp - 5);
        freshness.setTimestampResponse(true, "");
        freshness.setStateResponse(false, _state(updatedAt));

        assertEq(engine.accountantRateUpdatedAt(), updatedAt);
        assertTrue(engine.isFeeValuationFresh());
        asset.mint(address(core), 10);
        assertEq(core.deposit(10), 10);
    }

    function testTimestampAnswerOfAnotherShapeFallsBackToStepState() public {
        uint64 updatedAt = uint64(block.timestamp - 5);
        freshness.setStateResponse(false, _state(updatedAt));

        freshness.setTimestampResponse(false, abi.encode(uint64(1), uint64(2)));
        assertEq(engine.accountantRateUpdatedAt(), updatedAt);

        freshness.setTimestampResponse(true, abi.encode(uint64(7)));
        assertEq(engine.accountantRateUpdatedAt(), updatedAt);
    }

    function testStepStateOfAnotherShapeIsUnsupported() public {
        freshness.setTimestampResponse(true, "");

        freshness.setStateResponse(false, abi.encodePacked(_state(uint64(block.timestamp)), uint256(0)));
        vm.expectRevert(abi.encodeWithSelector(VedaEngine.UnsupportedAccountantFreshness.selector, address(freshness)));
        engine.accountantRateUpdatedAt();

        freshness.setStateResponse(true, _state(uint64(block.timestamp)));
        vm.expectRevert(abi.encodeWithSelector(VedaEngine.UnsupportedAccountantFreshness.selector, address(freshness)));
        engine.accountantRateUpdatedAt();
    }

    function testAccountantWithoutEitherFreshnessAbiIsUnsupported() public {
        freshness.setTimestampResponse(true, "");

        vm.expectRevert(abi.encodeWithSelector(VedaEngine.UnsupportedAccountantFreshness.selector, address(freshness)));
        engine.accountantRateUpdatedAt();

        asset.mint(address(core), 10);
        vm.expectRevert(abi.encodeWithSelector(VedaEngine.UnsupportedAccountantFreshness.selector, address(freshness)));
        core.deposit(10);
    }

    /// @dev The step-accounting AccountantState tuple, twelve words, with only its update time set.
    function _state(uint64 updatedAt) private pure returns (bytes memory) {
        return abi.encode(
            address(0),
            uint96(0),
            uint128(0),
            uint128(0),
            uint96(1e6),
            uint16(0),
            uint16(0),
            updatedAt,
            false,
            uint24(0),
            uint16(0),
            uint16(0)
        );
    }
}
