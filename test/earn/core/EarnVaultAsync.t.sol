// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test } from "forge-std/Test.sol";
import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { EarnFees } from "../../../src/earn/core/EarnFees.sol";
import { ExcessReturnFee, FeeConfig, FixedFeeRecipient } from "../../../src/interfaces/earn/EarnFeeTypes.sol";
import { IEarnFees } from "../../../src/interfaces/earn/IEarnFees.sol";
import { IEarnEngine } from "../../../src/interfaces/earn/engines/IEarnEngine.sol";
import { IEarnEngineAsyncRedeem } from "../../../src/interfaces/earn/engines/IEarnEngineAsyncRedeem.sol";
import { IEarnEngineFeeValuation } from "../../../src/interfaces/earn/engines/IEarnEngineFeeValuation.sol";
import {
    ITIP20PolicyAccess,
    ITIP403Registry,
    TIP403_REGISTRY_ADDRESS
} from "../../../src/interfaces/external/tempo/ITIP403Registry.sol";
import {
    ADDRESS_REGISTRY_ADDRESS,
    IAddressRegistry
} from "../../../src/interfaces/external/tempo/IAddressRegistry.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import {
    CoreMockAsyncEngine,
    CoreMockToken,
    RecordingRedeemReceiver,
    earnVaultTestNoFees
} from "../helpers/EarnVaultMocks.sol";
import { EarnVaultTestDeployer } from "../helpers/EarnVaultTestDeployer.sol";

contract CoarseAsyncEngine {
    uint256 internal constant ASSETS_PER_SHARE = 10_000;

    CoreMockToken public immutable assetToken;
    EarnVault public core;
    uint256 public heldShares;
    uint96 private _nonce;
    mapping(bytes32 requestId => uint256 shares) public requestShares;
    mapping(bytes32 requestId => bool open) public requestOpen;

    constructor(CoreMockToken asset_) {
        assetToken = asset_;
    }

    function setCore(EarnVault core_) external {
        core = core_;
    }

    function asset() external view returns (address) {
        return address(assetToken);
    }

    function shareScale() external pure returns (uint256) {
        return 1;
    }

    function deposit(uint256 assets) external returns (uint256 shares) {
        require(assetToken.transferFrom(msg.sender, address(this), assets), "TRANSFER");
        shares = assets / ASSETS_PER_SHARE;
        require(shares != 0, "ZERO_SHARES");
        heldShares += shares;
    }

    function totalShares() external view returns (uint256) {
        return heldShares;
    }

    function totalAssets() external view returns (uint256) {
        return heldShares * ASSETS_PER_SHARE;
    }

    function valueOf(uint256 shares) external pure returns (uint256) {
        return shares * ASSETS_PER_SHARE;
    }

    function requestRedeem(uint256 shares, bytes calldata) external returns (bytes32 requestId) {
        require(msg.sender == address(core), "NOT_CORE");
        require(heldShares >= shares, "SHARES");
        heldShares -= shares;
        requestId = keccak256(abi.encode(address(this), _nonce++));
        requestShares[requestId] = shares;
        requestOpen[requestId] = true;
    }

    function cancelRedeem(bytes32 requestId) external returns (uint256 shares) {
        require(msg.sender == address(core), "NOT_CORE");
        require(requestOpen[requestId], "NOT_OPEN");
        requestOpen[requestId] = false;
        shares = requestShares[requestId];
        heldShares += shares;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IEarnEngine).interfaceId
            || interfaceId == type(IEarnEngineAsyncRedeem).interfaceId;
    }
}

/// @dev An async engine whose fee valuation can go stale, as an expiring NAV does.
contract StaleAsyncEngine {
    CoreMockToken public immutable assetToken;
    EarnVault public core;
    bool public isFeeValuationFresh = true;
    uint256 public rateWad = 1 ether;
    uint96 private _nonce;
    mapping(address account => uint256 shares) public balanceOf;
    mapping(bytes32 requestId => uint256 shares) public requestShares;

    constructor(CoreMockToken asset_) {
        assetToken = asset_;
    }

    function setCore(EarnVault core_) external {
        core = core_;
    }

    function setRate(uint256 rate) external {
        rateWad = rate;
    }

    function setFresh(bool fresh) external {
        isFeeValuationFresh = fresh;
    }

    function asset() external view returns (address) {
        return address(assetToken);
    }

    function shareScale() external view returns (uint256) {
        return 10 ** uint256(assetToken.decimals());
    }

    function deposit(uint256 assets) external returns (uint256 shares) {
        require(assetToken.transferFrom(msg.sender, address(this), assets), "TRANSFER");
        shares = assets * 1 ether / rateWad;
        balanceOf[msg.sender] += shares;
    }

    function totalShares() external view returns (uint256) {
        return balanceOf[address(core)];
    }

    function totalAssets() external view returns (uint256) {
        return balanceOf[address(core)] * rateWad / 1 ether;
    }

    function valueOf(uint256 shares) external view returns (uint256) {
        return shares * rateWad / 1 ether;
    }

    function requestRedeem(uint256 shares, bytes calldata) external returns (bytes32 requestId) {
        require(balanceOf[msg.sender] >= shares, "SHARES");
        balanceOf[msg.sender] -= shares;
        requestId = keccak256(abi.encode(address(this), _nonce++));
        requestShares[requestId] = shares;
    }

    function cancelRedeem(bytes32 requestId) external returns (uint256 shares) {
        shares = requestShares[requestId];
        require(shares != 0, "NOT_OPEN");
        delete requestShares[requestId];
        balanceOf[msg.sender] += shares;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IEarnEngine).interfaceId
            || interfaceId == type(IEarnEngineAsyncRedeem).interfaceId
            || interfaceId == type(IEarnEngineFeeValuation).interfaceId;
    }
}

contract EarnVaultAsyncTest is Test {
    CoreMockToken asset;
    CoreMockToken share;
    CoreMockAsyncEngine engine;
    EarnVault core;
    address user = address(0xA11CE);
    address receiver = address(0xB0B);
    address operator = address(0x0FF1CE);

    function setUp() public {
        asset = new CoreMockToken("Asset", "AST", 18);
        share = new CoreMockToken("Share", "SH", 18);
        engine = new CoreMockAsyncEngine(asset);
        core = EarnVaultTestDeployer.deploy(address(engine), address(share), operator, earnVaultTestNoFees());
        engine.setCore(core);
        asset.mint(user, 100 ether);
    }

    function testAsyncBurnAtRequestInvariantAcrossRequestFinalizeCancel() public {
        _deposit(10 ether);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 finalizeId = core.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();

        // The request burns EarnShare immediately and removes the queued backing from the active pool.
        assertEq(core.openRedeemRequestCount(), 1);
        assertEq(core.engineShares(), 6 ether);
        assertEq(core.totalEarnShares(), 6 ether);
        assertEq(share.balanceOf(address(core)), 1);
        assertTrue(core.isAccountingAligned());
        EarnVault.PendingRedeem memory pending = core.pendingRedeem(finalizeId);
        assertEq(pending.receiver, receiver);
        assertEq(pending.requester, user);
        assertEq(pending.burnedEarnShares, 4 ether);
        assertTrue(pending.open);
        assertEq(engine.requestShares(finalizeId), 4 ether);

        // Finalize pays the receiver and closes the already-burned pending claim.
        asset.mint(address(engine), 4 ether);
        engine.solve(finalizeId, 4 ether);
        assertEq(core.openRedeemRequestCount(), 0);
        assertEq(core.totalEarnShares(), 6 ether);
        assertEq(core.engineShares(), 6 ether);
        assertEq(asset.balanceOf(receiver), 4 ether);
        assertEq(share.balanceOf(address(core)), 1);
        assertTrue(core.isAccountingAligned());

        // A second request, then cancel: current-value shares mint to the receiver.
        vm.prank(user);
        bytes32 cancelId = core.requestRedeem(2 ether, "", receiver);
        assertEq(core.openRedeemRequestCount(), 1);
        assertEq(core.engineShares(), 4 ether);
        assertTrue(core.isAccountingAligned());

        vm.prank(user);
        core.cancelRedeem(cancelId, 2 ether);
        assertEq(core.openRedeemRequestCount(), 0);
        assertEq(core.engineShares(), 6 ether);
        assertEq(share.balanceOf(receiver), 2 ether);
        assertTrue(core.isAccountingAligned());
    }

    function testSelfPayingRequestReadsRequesterAsReceiverThroughFinalizeAndCancel() public {
        _deposit(10 ether);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 finalizeId = core.requestRedeem(4 ether, "", user);
        vm.stopPrank();

        // A self-paying request reports its requester as the receiver.
        EarnVault.PendingRedeem memory pending = core.pendingRedeem(finalizeId);
        assertEq(pending.receiver, user);
        assertEq(pending.requester, user);
        assertEq(pending.burnedEarnShares, 4 ether);
        assertTrue(pending.open);

        // Finalize pays the requester, then the closed request reads as empty.
        uint256 assetsBefore = asset.balanceOf(user);
        asset.mint(address(engine), 4 ether);
        engine.solve(finalizeId, 4 ether);
        assertEq(asset.balanceOf(user), assetsBefore + 4 ether);
        pending = core.pendingRedeem(finalizeId);
        assertEq(pending.receiver, address(0));
        assertEq(pending.requester, address(0));
        assertFalse(pending.open);

        // Cancel mints the re-entry to the requester.
        vm.prank(user);
        bytes32 cancelId = core.requestRedeem(2 ether, "", user);
        uint256 sharesBefore = share.balanceOf(user);
        vm.prank(user);
        core.cancelRedeem(cancelId, 2 ether);
        assertEq(share.balanceOf(user), sharesBefore + 2 ether);
        assertEq(core.openRedeemRequestCount(), 0);
        assertTrue(core.isAccountingAligned());
    }

    function testFinalizeSucceedsEvenWhenReceiverCallbackReverts() public {
        RecordingRedeemReceiver recv = new RecordingRedeemReceiver();
        recv.setRevertInCallback(true);
        _deposit(10 ether);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 id = core.requestRedeem(5 ether, "", address(recv));
        vm.stopPrank();

        asset.mint(address(engine), 5 ether);
        engine.solve(id, 5 ether); // must not revert despite the receiver callback reverting
        assertEq(asset.balanceOf(address(recv)), 5 ether); // assets still delivered
        assertEq(core.totalEarnShares(), 5 ether); // request-time burn remains final
        assertEq(recv.lastFinalizedId(), bytes32(0)); // callback did revert
        assertTrue(core.isAccountingAligned());
    }

    function testCancelIsRequesterOrJanitorOnly() public {
        _deposit(10 ether);
        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 id = core.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();

        vm.prank(address(0xDEAD));
        vm.expectRevert(EarnVault.NotRequesterOrJanitor.selector);
        core.cancelRedeem(id, 4 ether);

        // The default test helper assigns the operator as the async janitor.
        vm.prank(operator);
        core.cancelRedeem(id, 4 ether);
        assertEq(core.openRedeemRequestCount(), 0);
        assertEq(share.balanceOf(receiver), 4 ether);
    }

    function testRequestRejectsReceiversThatCannotBePaid() public {
        _deposit(10 ether);
        // TIP-20 token addresses: the reserved 96-bit prefix followed by any 64 bits.
        uint160 tip20Prefix = uint160(0x20C000000000000000000000) << 64;
        address[5] memory unpayable = [
            address(0), address(core), address(engine), address(tip20Prefix), address(tip20Prefix | type(uint64).max)
        ];
        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        core.requestRedeem(4 ether, "", unpayable[0]);
        for (uint256 i = 1; i < unpayable.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(EarnVault.InvalidReceiver.selector, unpayable[i]));
            core.requestRedeem(4 ether, unpayable[i], "");
            vm.expectRevert(abi.encodeWithSelector(EarnVault.InvalidReceiver.selector, unpayable[i]));
            core.requestRedeem(4 ether, "", unpayable[i]);
        }

        // Addresses just outside the reserved prefix are ordinary receivers.
        address nearPrefix = address(tip20Prefix + (uint160(1) << 64));
        bytes32 id = core.requestRedeem(4 ether, "", nearPrefix);
        vm.stopPrank();
        assertEq(core.pendingRedeem(id).receiver, nearPrefix);
        assertEq(core.openRedeemRequestCount(), 1);
        assertEq(share.balanceOf(user), 6 ether);
    }

    /// @dev The registries are mocked here; test/spend/core/EarnRequestReceiver.t.sol runs on the real ones.
    function testRequestRejectsReceiversATip20AssetRefuses() public {
        uint64 policy = 7;
        address master = address(0xAA57E2);
        address forbidden = address(0xF0);
        address virtualReceiver = address(0x1111);
        address unregistered = address(0x2222);
        address tip20 = address((uint160(0x20C000000000000000000000) << 64) | 1);
        deployCodeTo("EarnVaultMocks.sol:CoreMockToken", abi.encode("Asset", "AST", 18), tip20);
        asset = CoreMockToken(tip20);
        share = new CoreMockToken("Share", "SH", 18);
        engine = new CoreMockAsyncEngine(asset);
        core = EarnVaultTestDeployer.deploy(address(engine), address(share), operator, earnVaultTestNoFees());
        engine.setCore(core);
        asset.mint(user, 100 ether);
        _deposit(10 ether);

        vm.mockCall(tip20, abi.encodeCall(ITIP20PolicyAccess.transferPolicyId, ()), abi.encode(policy));
        _mockPayee(receiver, receiver);
        _mockPayee(forbidden, forbidden);
        _mockPayee(virtualReceiver, master);
        vm.mockCallRevert(
            ADDRESS_REGISTRY_ADDRESS, abi.encodeCall(IAddressRegistry.resolveRecipient, (unregistered)), "UNREGISTERED"
        );
        _mockRecipient(policy, receiver, true);
        _mockRecipient(policy, forbidden, false);
        _mockRecipient(policy, master, true);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.InvalidReceiver.selector, forbidden));
        core.requestRedeem(2 ether, "", forbidden);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.InvalidReceiver.selector, unregistered));
        core.requestRedeem(2 ether, "", unregistered);
        assertEq(core.openRedeemRequestCount(), 0);
        assertEq(share.balanceOf(user), 10 ether);

        // The policy is asked about the master a virtual address credits; the request keeps the address it named.
        core.requestRedeem(2 ether, "", receiver);
        bytes32 id = core.requestRedeem(2 ether, "", virtualReceiver);
        assertEq(core.pendingRedeem(id).receiver, virtualReceiver);

        _mockRecipient(policy, master, false);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.InvalidReceiver.selector, virtualReceiver));
        core.requestRedeem(2 ether, "", virtualReceiver);
        vm.stopPrank();
        assertEq(core.openRedeemRequestCount(), 2);
    }

    /// @dev Without the TIP-1022 registry a receiver credits itself, so the request still queues.
    function testRequestQueuesWithoutTheAddressRegistry() public {
        uint64 policy = 7;
        address tip20 = address((uint160(0x20C000000000000000000000) << 64) | 1);
        deployCodeTo("EarnVaultMocks.sol:CoreMockToken", abi.encode("Asset", "AST", 18), tip20);
        asset = CoreMockToken(tip20);
        share = new CoreMockToken("Share", "SH", 18);
        engine = new CoreMockAsyncEngine(asset);
        core = EarnVaultTestDeployer.deploy(address(engine), address(share), operator, earnVaultTestNoFees());
        engine.setCore(core);
        asset.mint(user, 100 ether);
        _deposit(10 ether);

        vm.etch(ADDRESS_REGISTRY_ADDRESS, "");
        vm.mockCall(tip20, abi.encodeCall(ITIP20PolicyAccess.transferPolicyId, ()), abi.encode(policy));
        _mockRecipient(policy, receiver, true);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 id = core.requestRedeem(2 ether, "", receiver);
        vm.stopPrank();
        assertEq(core.pendingRedeem(id).receiver, receiver);
        assertEq(core.openRedeemRequestCount(), 1);
    }

    function _mockPayee(address to, address payee) internal {
        vm.mockCall(
            ADDRESS_REGISTRY_ADDRESS, abi.encodeCall(IAddressRegistry.resolveRecipient, (to)), abi.encode(payee)
        );
    }

    function _mockRecipient(uint64 policy, address account, bool allowed) internal {
        vm.mockCall(
            TIP403_REGISTRY_ADDRESS,
            abi.encodeCall(ITIP403Registry.isAuthorizedRecipient, (policy, account)),
            abi.encode(allowed)
        );
    }

    function testCancellationRequiresAndEnforcesReceiverMinimum() public {
        _deposit(10 ether);
        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 id = core.requestRedeem(4 ether, "", receiver);

        vm.expectRevert(EarnVault.ZeroMinimumEarnShares.selector);
        core.cancelRedeem(id, 0);

        vm.expectRevert(abi.encodeWithSelector(EarnVault.MinimumEarnSharesNotMet.selector, 4 ether + 1, 4 ether));
        core.cancelRedeem(id, 4 ether + 1);
        vm.stopPrank();

        assertTrue(core.pendingRedeem(id).open);
        assertEq(core.openRedeemRequestCount(), 1);
        assertEq(core.engineShares(), 6 ether);
        assertEq(share.balanceOf(receiver), 0);
    }

    function testFinalizeOnlyEngineAndRejectsClosedRequests() public {
        _deposit(10 ether);
        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 id = core.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();

        vm.expectRevert(EarnVault.NotEngine.selector);
        core.finalizeRedeem(id, address(asset), 4 ether);

        // Finalize once, then a second finalize / cancel must revert RequestNotOpen (idempotent).
        asset.mint(address(engine), 4 ether);
        engine.solve(id, 4 ether);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.RequestNotOpen.selector, id));
        vm.prank(user);
        core.cancelRedeem(id, 1);
    }

    function testFinalizeRejectsUnexpectedAssetWithoutClosingRequest() public {
        _deposit(10 ether);
        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 id = core.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();

        vm.prank(address(engine));
        vm.expectRevert(abi.encodeWithSelector(EarnVault.FinalizedAssetMismatch.selector, address(share)));
        core.finalizeRedeem(id, address(share), 4 ether);

        assertTrue(core.pendingRedeem(id).open);
        assertEq(core.openRedeemRequestCount(), 1);
    }

    function testMigrateRevertsWhileAsyncRequestsPending() public {
        _deposit(10 ether);
        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        core.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();

        // An open async exit blocks migration: in-flight queued shares cannot be re-homed atomically.
        // The guard fires before the new engine is ever touched, so the arbitrary target is never called.
        vm.prank(operator);
        vm.expectRevert(EarnVault.PendingRedeemsOpen.selector);
        core.migrateEngine(address(0xBEEF), 1, 1);
    }

    function testContributionWhileAsyncRequestOpenBenefitsOnlyActivePool() public {
        _deposit(10 ether);
        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 requestId = core.requestRedeem(4 ether, "", receiver);
        asset.approve(address(core), type(uint256).max);
        core.contribute(1 ether);
        vm.stopPrank();

        assertEq(core.engineShares(), 7 ether);
        assertEq(core.totalEarnShares(), 6 ether);

        vm.prank(user);
        core.cancelRedeem(requestId, uint256(24 ether) / 7);
        assertEq(share.balanceOf(receiver), uint256(24 ether) / 7);
        assertEq(core.engineShares(), 11 ether - 1);
        assertEq(core.rawEngineShares(), 11 ether);
        assertEq(core.surplusEngineShares(), 1);
        assertTrue(core.isAccountingAligned());
    }

    function testFullCancellationDoesNotRatchetRewardRateBaseline() public {
        _deposit(1 ether);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        core.contribute(99 ether);
        bytes32 firstRequest = core.requestRedeem(1 ether, "", user);
        core.cancelRedeem(firstRequest, 1 ether);
        bytes32 secondRequest = core.requestRedeem(1 ether, "", user);
        core.cancelRedeem(secondRequest, 1 ether);
        vm.stopPrank();

        assertEq(core.normalizedRewardRate(), 100 ether);
        assertEq(core.rewardRateBaseline(), 1 ether);

        address contributor = address(0xC0FFEE);
        asset.mint(contributor, 1);
        vm.startPrank(contributor);
        asset.approve(address(core), 1);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.RewardRateLimitExceeded.selector, 100 ether + 1, 1 ether));
        core.contribute(1);
        vm.stopPrank();

        assertEq(core.engineShares(), 100 ether);
        assertEq(core.totalEarnShares(), 1 ether);
        assertTrue(core.isAccountingAligned());
    }

    function testContributionCapPreventsCoarseCancellationReentry() public {
        address attacker = address(0xBAD);
        _deposit(10 ether);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 requestId = core.requestRedeem(10 ether, "", receiver);
        vm.stopPrank();
        assertEq(core.totalEarnShares(), 0);
        assertEq(core.engineShares(), 0);

        asset.mint(attacker, 9 ether + 1);
        vm.startPrank(attacker);
        asset.approve(address(core), type(uint256).max);
        core.deposit(1, attacker, 1);
        vm.expectRevert(
            abi.encodeWithSelector(EarnVault.RewardRateLimitExceeded.selector, (9 ether + 1) * 1 ether, 1 ether)
        );
        core.contribute(9 ether);
        vm.stopPrank();
        assertEq(core.totalEarnShares(), 1);
        assertEq(core.engineShares(), 1);

        vm.prank(user);
        core.cancelRedeem(requestId, 1);

        assertFalse(core.pendingRedeem(requestId).open);
        assertEq(core.openRedeemRequestCount(), 0);
        assertEq(core.engineShares(), 10 ether + 1);
        assertEq(share.balanceOf(receiver), 10 ether);
    }

    function testCancellationUsesSnapshottedFeeTermsAndCurrentReturnedValue() public {
        address feeRecipient = address(0xFEE);
        (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsync(feeRecipient);

        vm.startPrank(user);
        feeAsset.approve(address(feeCore), type(uint256).max);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.deposit(10 ether, user, 10 ether);
        bytes32 requestId = feeCore.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();

        IEarnFees feeModule = IEarnFees(feeCore.earnFees());
        IEarnFees.PendingFeeSnapshot memory pending = feeModule.pendingFeeSnapshot(requestId);
        assertEq(pending.burnedEarnShares, 4 ether);
        assertEq(pending.requestedAt, block.timestamp);
        assertEq(pending.feeConfigId, 1);
        assertTrue(pending.open);

        feeEngine.setRate(1.2 ether);
        FeeConfig memory noFees;
        vm.prank(operator);
        feeCore.setFeeConfig(noFees);
        uint256 activeFeeShares = feeModule.claimableEarnShares(feeRecipient);
        assertGt(activeFeeShares, 0);

        vm.prank(user);
        feeCore.cancelRedeem(requestId, 4 ether);

        assertGt(feeModule.claimableEarnShares(feeRecipient), activeFeeShares);
        assertEq(feeShare.balanceOf(receiver), 4 ether);
        assertFalse(feeCore.pendingRedeem(requestId).open);
        pending = feeModule.pendingFeeSnapshot(requestId);
        assertEq(pending.burnedEarnShares, 0);
        assertFalse(pending.open);
        assertTrue(feeCore.isAccountingAligned());
    }

    function testMultipleCancellationsReopenAZeroSupplyPoolWithoutDilution() public {
        address feeRecipient = address(0xFEE);
        (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsync(feeRecipient);

        vm.startPrank(user);
        feeAsset.approve(address(feeCore), type(uint256).max);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.deposit(10 ether, user, 10 ether);
        bytes32 first = feeCore.requestRedeem(4 ether, "", receiver);
        bytes32 second = feeCore.requestRedeem(6 ether, "", user);
        vm.stopPrank();
        assertEq(feeCore.totalEarnShares(), 0);
        assertEq(feeCore.engineShares(), 0);

        feeEngine.setRate(1.2 ether);
        vm.prank(user);
        feeCore.cancelRedeem(first, 1);
        assertEq(feeCore.engineShares(), 4 ether);
        assertEq(feeCore.totalEarnShares(), 4 ether);
        assertApproxEqAbs(feeShare.balanceOf(receiver), 3.933333333333333334 ether, 2);
        assertTrue(feeCore.isAccountingAligned());

        vm.prank(user);
        feeCore.cancelRedeem(second, 1);
        assertEq(feeCore.engineShares(), 10 ether);
        assertEq(feeCore.totalEarnShares(), 10 ether);
        assertApproxEqAbs(feeShare.balanceOf(user), 5.9 ether, 2);
        assertApproxEqAbs(
            IEarnFees(feeCore.earnFees()).claimableEarnShares(feeRecipient), 0.166666666666666666 ether, 2
        );
        assertTrue(feeCore.isAccountingAligned());
    }

    function testEmergencyDisableAllowsCancellationWhenValuationFails() public {
        address feeRecipient = address(0xFEE);
        (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsync(feeRecipient);

        vm.startPrank(user);
        feeAsset.approve(address(feeCore), type(uint256).max);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.deposit(10 ether, user, 10 ether);
        bytes32 requestId = feeCore.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();

        feeEngine.setValuationReverts(true);
        vm.prank(operator);
        feeCore.disableFees();

        vm.prank(user);
        feeCore.cancelRedeem(requestId, 4 ether);
        assertEq(feeShare.balanceOf(receiver), 4 ether);
        assertEq(IEarnFees(feeCore.earnFees()).claimableEarnShares(feeRecipient), 0);
        assertTrue(feeCore.isAccountingAligned());
    }

    function testChargedCancellationIntoSeedOnlyPoolDoesNotChargeQueuedGrowthTwice() public {
        address feeRecipient = address(0xFEE);
        (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsync(feeRecipient);

        vm.startPrank(user);
        feeAsset.approve(address(feeCore), type(uint256).max);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.deposit(10 ether, user, 10 ether);
        // Only one EarnShare unit, a seed, stays active while the rest is queued.
        bytes32 requestId = feeCore.requestRedeem(10 ether - 1, "", receiver);
        vm.stopPrank();
        assertEq(feeCore.totalEarnShares(), 1);

        feeEngine.setRate(1.2 ether);
        vm.prank(user);
        feeCore.cancelRedeem(requestId, 9.8 ether);

        IEarnFees feeModule = IEarnFees(feeCore.earnFees());
        uint256 chargedFeeShares = feeModule.claimableEarnShares(feeRecipient);
        assertGt(chargedFeeShares, 0);

        // The cancellation already charged the queued growth, so a checkpoint with no new growth charges nothing.
        feeCore.accrueFees();
        assertEq(feeModule.claimableEarnShares(feeRecipient), chargedFeeShares);
        assertTrue(feeCore.isAccountingAligned());
    }

    /// @dev Fees switched on while the engine valued the pool at zero leave the baselines pending, with no mark to
    ///      measure a request by, so a request filed then takes no snapshot, as the active pool's growth from zero is
    ///      not charged either. Its cancellation after the value recovers re-enters uncharged, and that checkpoint
    ///      starts the baselines at the recovered value.
    function testRequestBeforeZeroValueBaselinesTakesNoSnapshot() public {
        address feeRecipient = address(0xFEE);
        _deposit(10 ether);

        engine.setRate(0);
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(feeRecipient, 10_000);
        vm.prank(operator);
        core.setFeeConfig(config);
        IEarnFees fees = IEarnFees(core.earnFees());
        assertTrue(fees.feeBaselinesPending());

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 requestId = core.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();
        assertFalse(fees.pendingFeeSnapshot(requestId).open);
        assertFalse(fees.shouldChargeRedeem(requestId));

        engine.setRate(1 ether);
        vm.prank(user);
        core.cancelRedeem(requestId, 1);

        assertFalse(core.pendingRedeem(requestId).open);
        assertFalse(fees.feeBaselinesPending());
        assertEq(fees.claimableEarnShares(feeRecipient), 0);
        assertApproxEqAbs(share.balanceOf(receiver), 4 ether, 1);
        assertEq(core.openRedeemRequestCount(), 0);
        assertTrue(core.isAccountingAligned());
    }

    function testFeeMintedSharesDoNotMakeCancellationUnderflow() public {
        address feeRecipient = address(0xFEE);
        (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsync(feeRecipient);

        vm.startPrank(user);
        feeAsset.approve(address(feeCore), type(uint256).max);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.deposit(10 ether, user, 10 ether);
        vm.stopPrank();

        feeEngine.setRate(1.2 ether);
        feeCore.accrueFees();
        // Less the unit EarnFees keeps from initialization.
        uint256 activeFeeShares = feeShare.balanceOf(address(feeCore.earnFees())) - 1;
        assertGt(activeFeeShares, 0);

        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(10 ether, "", receiver);
        assertEq(feeCore.totalEarnShares(), activeFeeShares);

        vm.prank(user);
        feeCore.cancelRedeem(requestId, 9.9 ether);

        assertFalse(feeCore.pendingRedeem(requestId).open);
        assertEq(feeCore.openRedeemRequestCount(), 0);
        assertApproxEqAbs(feeShare.balanceOf(receiver), 10 ether, 100);
        assertTrue(feeCore.isAccountingAligned());
    }

    function testSnapshotlessCancellationRestoresFeeBaselines() public {
        address feeRecipient = address(0xFEE);
        _deposit(10 ether);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 requestId = core.requestRedeem(10 ether, "", receiver);
        vm.stopPrank();
        assertEq(core.totalEarnShares(), 0);

        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(feeRecipient, 1_000);
        vm.prank(operator);
        core.setFeeConfig(config);

        vm.prank(user);
        core.cancelRedeem(requestId, 10 ether);

        IEarnFees fees = IEarnFees(core.earnFees());
        assertEq(fees.highWaterMark(), 1 ether * 1e18);
        (uint256 feeAssets, uint256 feeEarnShares) = core.accrueFees();
        assertEq(feeAssets, 0);
        assertEq(feeEarnShares, 0);
        assertEq(fees.claimableEarnShares(feeRecipient), 0);

        engine.setRate(1.1 ether);
        (feeAssets, feeEarnShares) = core.accrueFees();
        assertEq(feeAssets, 0.1 ether);
        assertGt(feeEarnShares, 0);
        assertEq(fees.claimableEarnShares(feeRecipient), feeEarnShares);
        assertTrue(core.isAccountingAligned());
    }

    function testUnchargedCancellationIntoSeedOnlyPoolRatchetsFeeBaselines() public {
        address feeRecipient = address(0xFEE);
        _deposit(10 ether);

        // Filed while fees are off, so the request records no snapshot and its cancellation charges nothing.
        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        bytes32 requestId = core.requestRedeem(10 ether - 1, "", receiver);
        vm.stopPrank();
        assertEq(core.totalEarnShares(), 1);

        engine.setRate(1.2 ether);
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(feeRecipient, 1_000);
        vm.prank(operator);
        core.setFeeConfig(config);

        vm.prank(user);
        core.cancelRedeem(requestId, 9.9 ether);
        IEarnFees fees = IEarnFees(core.earnFees());
        assertEq(fees.claimableEarnShares(feeRecipient), 0);

        // The seed's value rounded down when fees started, so without a ratchet the returned principal reads as yield.
        (uint256 feeAssets, uint256 feeEarnShares) = core.accrueFees();
        assertEq(feeAssets, 0);
        assertEq(feeEarnShares, 0);
        assertEq(fees.claimableEarnShares(feeRecipient), 0);
        assertTrue(core.isAccountingAligned());
    }

    function testFeeDisablementWaivesOpenRequestAcrossReactivation() public {
        address originalRecipient = address(0xFEE);
        address replacementRecipient = address(0xBEEF);
        (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsync(originalRecipient);

        vm.startPrank(user);
        feeAsset.approve(address(feeCore), type(uint256).max);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.deposit(10 ether, user, 10 ether);
        bytes32 requestId = feeCore.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();

        vm.prank(operator);
        feeCore.disableFees();
        feeEngine.setRate(1.2 ether);

        FeeConfig memory replacement;
        replacement.fixedFeeCount = 1;
        replacement.fixedFees[0] = FixedFeeRecipient(replacementRecipient, 1_000);
        vm.prank(operator);
        feeCore.setFeeConfig(replacement);

        vm.prank(user);
        feeCore.cancelRedeem(requestId, 4 ether);

        IEarnFees fees = IEarnFees(feeCore.earnFees());
        assertEq(fees.claimableEarnShares(originalRecipient), 0);
        assertEq(fees.claimableEarnShares(replacementRecipient), 0);
        assertEq(feeShare.balanceOf(receiver), 4 ether);
        assertFalse(feeCore.pendingRedeem(requestId).open);

        feeEngine.setRate(1.3 ether);
        feeCore.accrueFees();
        assertEq(fees.claimableEarnShares(originalRecipient), 0);
        assertGt(fees.claimableEarnShares(replacementRecipient), 0);
        assertTrue(feeCore.isAccountingAligned());
    }

    /// @dev A snapshot is void when fees were disabled at or after its request time, so a request filed in the same
    ///      second as a disable and re-enable keeps its snapshot but is never charged; one filed a second later is.
    function testSameSecondReactivationWaivesRequestFiledAfterIt() public {
        address originalRecipient = address(0xFEE);
        address replacementRecipient = address(0xBEEF);
        (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsync(originalRecipient);
        IEarnFees fees = IEarnFees(feeCore.earnFees());

        vm.startPrank(user);
        feeAsset.approve(address(feeCore), type(uint256).max);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.deposit(10 ether, user, 10 ether);
        vm.stopPrank();

        FeeConfig memory replacement;
        replacement.fixedFeeCount = 1;
        replacement.fixedFees[0] = FixedFeeRecipient(replacementRecipient, 1_000);
        vm.startPrank(operator);
        feeCore.disableFees();
        feeCore.setFeeConfig(replacement);
        vm.stopPrank();

        vm.prank(user);
        bytes32 sameSecond = feeCore.requestRedeem(2 ether, "", receiver);
        assertTrue(fees.pendingFeeSnapshot(sameSecond).open);
        assertFalse(fees.shouldChargeRedeem(sameSecond));

        vm.warp(block.timestamp + 1);
        vm.prank(user);
        bytes32 later = feeCore.requestRedeem(2 ether, "", receiver);
        assertTrue(fees.shouldChargeRedeem(later));

        // The active pool's own growth is charged first, so only the cancellations' queued growth is compared.
        feeEngine.setRate(1.2 ether);
        feeCore.accrueFees();
        uint256 activeFees = fees.claimableEarnShares(replacementRecipient);
        vm.startPrank(user);
        feeCore.cancelRedeem(sameSecond, 2 ether);
        assertEq(fees.claimableEarnShares(replacementRecipient), activeFees);
        feeCore.cancelRedeem(later, 1);
        vm.stopPrank();
        assertGt(fees.claimableEarnShares(replacementRecipient), activeFees);
        assertEq(fees.claimableEarnShares(originalRecipient), 0);
        assertTrue(feeCore.isAccountingAligned());
    }

    function testAsyncRequestRejectsExcessiveFloorLossBeforeBurning() public {
        CoreMockToken coarseAsset = new CoreMockToken("Coarse Asset", "CAST", 6);
        CoreMockToken coarseShare = new CoreMockToken("Coarse Earn Share", "CSH", 18);
        CoarseAsyncEngine coarseEngine = new CoarseAsyncEngine(coarseAsset);
        EarnVault coarseCore = EarnVaultTestDeployer.deploy(
            address(coarseEngine), address(coarseShare), operator, earnVaultTestNoFees()
        );
        coarseEngine.setCore(coarseCore);

        address remainingHolder = address(0xCAFE);
        coarseAsset.mint(user, 2_990_000);
        vm.startPrank(user);
        coarseAsset.approve(address(coarseCore), type(uint256).max);
        coarseShare.approve(address(coarseCore), type(uint256).max);
        assertEq(coarseCore.deposit(2_990_000, user, 299 ether), 299 ether);
        assertTrue(coarseShare.transfer(remainingHolder, 99.1 ether));

        vm.expectRevert(abi.encodeWithSelector(EarnVault.ExcessiveConversionLoss.selector, 199.9 ether, 199 ether));
        coarseCore.requestRedeem(199.9 ether, "", receiver);

        assertEq(coarseShare.balanceOf(user), 199.9 ether);
        assertEq(coarseCore.totalEarnShares(), 299 ether);
        assertEq(coarseCore.engineShares(), 299);

        bytes32 requestId = coarseCore.requestRedeem(199 ether, "", receiver);
        vm.stopPrank();

        EarnVault.PendingRedeem memory pending = coarseCore.pendingRedeem(requestId);
        assertEq(pending.burnedEarnShares, 199 ether);
        assertEq(coarseEngine.requestShares(requestId), 199);
        assertEq(coarseCore.totalEarnShares(), 100 ether);
        assertEq(coarseCore.engineShares(), 100);
        assertTrue(coarseCore.isAccountingAligned());
    }

    /// @dev A contribution moves the anchor to 200 EarnShare per 201 engine shares, so re-entering
    ///      100 returned engine shares floors to EarnShare that represents only 99 of them.
    function testNonemptyPoolCancellationRejectsExcessiveFloorLoss() public {
        CoreMockToken coarseAsset = new CoreMockToken("Coarse Asset", "CAST", 6);
        CoreMockToken coarseShare = new CoreMockToken("Coarse Earn Share", "CSH", 18);
        CoarseAsyncEngine coarseEngine = new CoarseAsyncEngine(coarseAsset);
        EarnVault coarseCore = EarnVaultTestDeployer.deploy(
            address(coarseEngine), address(coarseShare), operator, earnVaultTestNoFees()
        );
        coarseEngine.setCore(coarseCore);

        coarseAsset.mint(user, 3_010_000);
        vm.startPrank(user);
        coarseAsset.approve(address(coarseCore), type(uint256).max);
        coarseShare.approve(address(coarseCore), type(uint256).max);
        assertEq(coarseCore.deposit(3_000_000, user, 300 ether), 300 ether);
        bytes32 requestId = coarseCore.requestRedeem(100 ether, "", receiver);
        coarseCore.contribute(10_000);
        assertEq(coarseCore.totalEarnShares(), 200 ether);
        assertEq(coarseCore.engineShares(), 201);

        vm.expectRevert(abi.encodeWithSelector(EarnVault.ExcessiveConversionLoss.selector, 100, 99));
        coarseCore.cancelRedeem(requestId, 1);
        vm.stopPrank();

        assertTrue(coarseCore.pendingRedeem(requestId).open);
        assertEq(coarseCore.pendingRedeem(requestId).burnedEarnShares, 100 ether);
        assertEq(coarseEngine.requestShares(requestId), 100);
        assertEq(coarseShare.balanceOf(receiver), 0);
        assertEq(coarseCore.totalEarnShares(), 200 ether);
        assertEq(coarseCore.engineShares(), 201);
        assertTrue(coarseCore.isAccountingAligned());
    }

    function testCoarseAsyncExitPreservesRemainingBackingAndLiveness() public {
        CoreMockToken coarseAsset = new CoreMockToken("Coarse Asset", "CAST", 6);
        CoreMockToken coarseShare = new CoreMockToken("Coarse Earn Share", "CSH", 18);
        CoarseAsyncEngine coarseEngine = new CoarseAsyncEngine(coarseAsset);
        EarnVault coarseCore = EarnVaultTestDeployer.deploy(
            address(coarseEngine), address(coarseShare), operator, earnVaultTestNoFees()
        );
        coarseEngine.setCore(coarseCore);

        coarseAsset.mint(user, 100_020_000);
        vm.startPrank(user);
        coarseAsset.approve(address(coarseCore), type(uint256).max);
        coarseShare.approve(address(coarseCore), type(uint256).max);
        assertEq(coarseCore.deposit(100_010_000, user, 10_001 ether), 10_001 ether);

        bytes32 firstRequest = coarseCore.requestRedeem(10_001 ether - 1, "", receiver);
        assertEq(coarseCore.pendingRedeem(firstRequest).burnedEarnShares, 10_001 ether - 1);
        assertEq(coarseEngine.requestShares(firstRequest), 10_000);

        assertEq(coarseCore.totalEarnShares(), 1);
        assertEq(coarseCore.engineShares(), 1);
        assertEq(coarseCore.rawEngineShares(), 1);
        assertEq(coarseCore.surplusEngineShares(), 0);
        assertEq(coarseCore.convertToEngineShares(1), 1);
        assertTrue(coarseCore.isAccountingAligned());

        // A new principal entry and a second async exit remain usable above the reward ceiling.
        assertEq(coarseCore.deposit(10_000, user, 1), 1);
        bytes32 secondRequest = coarseCore.requestRedeem(2, "", receiver);
        vm.stopPrank();

        assertTrue(coarseCore.pendingRedeem(secondRequest).open);
        assertEq(coarseCore.totalEarnShares(), 0);
        assertEq(coarseCore.engineShares(), 0);
        assertEq(coarseCore.rewardRateBaseline(), 1);
    }

    function testFinalizeClosesOnlyARecordedFeeSnapshot() public {
        address feeRecipient = address(0xFEE);
        (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsync(feeRecipient);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());

        vm.startPrank(user);
        feeAsset.approve(address(feeCore), type(uint256).max);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.deposit(10 ether, user, 10 ether);
        bytes32 recorded = feeCore.requestRedeem(4 ether, "", receiver);
        vm.stopPrank();
        assertTrue(feeModule.pendingFeeSnapshot(recorded).open);

        // With fees off, a new request records no snapshot.
        FeeConfig memory noFees;
        vm.prank(operator);
        feeCore.setFeeConfig(noFees);
        vm.prank(user);
        bytes32 unrecorded = feeCore.requestRedeem(2 ether, "", user);
        assertFalse(feeModule.pendingFeeSnapshot(unrecorded).open);

        // The request that recorded a snapshot still closes it after fees were turned off.
        vm.expectCall(address(feeModule), abi.encodeCall(IEarnFees.closeRedeemRequest, (recorded)), 1);
        feeAsset.mint(address(feeEngine), 4 ether);
        feeEngine.solve(recorded, 4 ether);
        assertFalse(feeModule.pendingFeeSnapshot(recorded).open);
        assertFalse(feeCore.pendingRedeem(recorded).open);
        assertEq(feeAsset.balanceOf(receiver), 4 ether);

        // The request without one finalizes without calling EarnFees.
        uint256 assetsBefore = feeAsset.balanceOf(user);
        vm.expectCall(address(feeModule), abi.encodeCall(IEarnFees.closeRedeemRequest, (unrecorded)), 0);
        feeAsset.mint(address(feeEngine), 2 ether);
        feeEngine.solve(unrecorded, 2 ether);
        assertFalse(feeCore.pendingRedeem(unrecorded).open);
        assertEq(feeAsset.balanceOf(user), assetsBefore + 2 ether);
        assertEq(feeCore.openRedeemRequestCount(), 0);
        assertTrue(feeCore.isAccountingAligned());
    }

    function testRequestAboveRecordBoundReverts() public {
        uint256 bound88 = type(uint88).max;
        asset.mint(user, bound88 + 2);
        _deposit(bound88 + 2);

        vm.startPrank(user);
        share.approve(address(core), type(uint256).max);
        vm.expectRevert(EarnVault.ExceedsMaxEarnShares.selector);
        core.requestRedeem(bound88 + 1, "", receiver);

        bytes32 requestId = core.requestRedeem(bound88, "", receiver);
        vm.stopPrank();
        assertEq(core.pendingRedeem(requestId).burnedEarnShares, bound88);
        assertEq(engine.requestShares(requestId), bound88);
        assertTrue(core.isAccountingAligned());
    }

    /// @dev 2M whole six-decimal EarnShare under a 10% fixed fee. Engine rates move every share's value at once,
    ///      in steps of 10 ** 12 per asset unit per whole EarnShare (one fee step).
    function testChargedCancellationAndLaterChargeMatchAnUninterruptedPool() public {
        address feeRecipient = address(0xFEE);
        uint256 principal = 2_000_000e6;

        // Without a request, three steps of growth charge 10% of it once.
        (,, CoreMockAsyncEngine refEngine, EarnVault refCore) = _newFeeAsyncWithDecimals(feeRecipient, 6);
        _depositInto(refCore, principal);
        refEngine.setRate(1 ether + 3e12);
        refCore.accrueFees();
        uint256 refFeeValue = _valueOf(refCore, IEarnFees(refCore.earnFees()).claimableEarnShares(feeRecipient));
        assertApproxEqAbs(refFeeValue, 600_000, 2);

        // Half the pool queues and grows half a step: the cancellation charges that growth, while the active pool's
        // half step still waits above the mark.
        (, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) =
            _newFeeAsyncWithDecimals(feeRecipient, 6);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());
        _depositInto(feeCore, principal);
        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(principal / 2, "", receiver);
        feeEngine.setRate(1 ether + 0.5e12);
        vm.prank(user);
        feeCore.cancelRedeem(requestId, 1);
        assertApproxEqAbs(_valueOf(feeCore, feeModule.claimableEarnShares(feeRecipient)), 50_000, 2);
        assertGt(feeShare.balanceOf(receiver), 0);

        // The same growth as the uninterrupted pool then charges the rest once: the queued growth is not charged
        // again.
        feeEngine.setRate(1 ether + 3e12);
        feeCore.accrueFees();
        uint256 feeValue = _valueOf(feeCore, feeModule.claimableEarnShares(feeRecipient));
        assertApproxEqAbs(feeValue, refFeeValue, 3);
        assertTrue(feeCore.isAccountingAligned());
    }

    function testTinyCancellationDoesNotRaiseTheMarkForLaterDeposits() public {
        (,, CoreMockAsyncEngine feeEngine, EarnVault feeCore) = _newFeeAsyncWithDecimals(address(0xFEE), 6);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());
        feeEngine.setRate(1.1 ether);
        _depositInto(feeCore, 11e6);

        // One unit rounds up to two asset units for the request, but the pool's mark is still 1.1.
        vm.startPrank(user);
        bytes32 requestId = feeCore.requestRedeem(1, "", user);
        assertEq(feeModule.pendingFeeSnapshot(requestId).highWaterValue, 2);
        feeCore.requestRedeem(10e6 - 1, "", user);
        assertEq(feeCore.totalEarnShares(), 0);
        feeCore.cancelRedeem(requestId, 1);
        vm.stopPrank();
        assertEq(feeModule.highWaterMark(), 1.1e24);

        // The fixed fee is 10% of the next 110,000 in growth.
        _depositInto(feeCore, 1_100_000e6 - 1);
        assertEq(feeCore.totalAssets(), 1_100_000e6);
        feeEngine.setRate(1.21 ether);
        (uint256 feeAssets,) = feeCore.accrueFees();
        assertEq(feeAssets, 11_000e6);
    }

    function testRequestThenCancelDoesNotEscapeWaitingFees() public {
        address feeRecipient = address(0xFEE);
        uint256 principal = 2_000_000e6;

        // Without a request, 0.9 of a step waits and a later step charges 10% of all 1.9 steps.
        (,, CoreMockAsyncEngine refEngine, EarnVault refCore) = _newFeeAsyncWithDecimals(feeRecipient, 6);
        _depositInto(refCore, principal);
        refEngine.setRate(1 ether + 0.9e12);
        refCore.accrueFees();
        refEngine.setRate(1 ether + 1.9e12);
        refCore.accrueFees();
        uint256 refFeeValue = _valueOf(refCore, IEarnFees(refCore.earnFees()).claimableEarnShares(feeRecipient));
        assertApproxEqAbs(refFeeValue, 380_000, 2);

        // Most of the pool requests and cancels at once while 0.9 of a step waits: the cancellation charges that
        // waiting growth, so the pool pays the same in total.
        (,, CoreMockAsyncEngine feeEngine, EarnVault feeCore) = _newFeeAsyncWithDecimals(feeRecipient, 6);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());
        _depositInto(feeCore, principal);
        feeEngine.setRate(1 ether + 0.9e12);
        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(principal * 9 / 10, "", receiver);
        vm.prank(user);
        feeCore.cancelRedeem(requestId, 1);
        feeEngine.setRate(1 ether + 1.9e12);
        feeCore.accrueFees();
        uint256 feeValue = _valueOf(feeCore, feeModule.claimableEarnShares(feeRecipient));
        assertApproxEqAbs(feeValue, refFeeValue, 3);
        assertTrue(feeCore.isAccountingAligned());
    }

    /// @dev Four units over whole EarnShare make the returned value lose 0.8 of a unit to the engine's floor while the
    ///      active value divides exactly, so the value-based re-entry is the smaller one, and it does not divide evenly.
    function testChargedCancellationRoundsValueBasedReentryDown() public {
        address feeRecipient = address(0xFEE);
        (, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) = _newFeeAsync(feeRecipient);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());
        _depositInto(feeCore, 10 ether + 4);
        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(4 ether + 4, "", receiver);

        // The active pool's growth is charged first, so the cancellation re-enters a settled pool.
        feeEngine.setRate(1.2 ether);
        feeCore.accrueFees();
        uint256 activeFeeShares = feeModule.claimableEarnShares(feeRecipient);
        (uint256 byValue, uint256 byShares, bool valueRounds,) = _reentryQuotes(feeCore, feeEngine, requestId);
        assertTrue(valueRounds);
        assertLt(byValue, byShares);

        vm.prank(user);
        feeCore.cancelRedeem(requestId, 1);
        uint256 feeShares = feeModule.claimableEarnShares(feeRecipient) - activeFeeShares;
        assertEq(feeShare.balanceOf(receiver) + feeShares, byValue);
        assertEq(feeShares, 67_796_610_169_491_524);
        assertEq(feeShare.balanceOf(receiver), 4_000_000_000_000_000_004);
        assertTrue(feeCore.isAccountingAligned());
    }

    /// @dev Four units over whole EarnShare make the active value lose 0.8 of a unit to the engine's floor while the
    ///      returned value divides exactly, so the share-based re-entry is the smaller one, and it does not divide evenly.
    function testChargedCancellationRoundsShareBasedReentryDown() public {
        address feeRecipient = address(0xFEE);
        (, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore) = _newFeeAsync(feeRecipient);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());
        _depositInto(feeCore, 10 ether + 4);
        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(9 ether, "", receiver);

        feeEngine.setRate(1.2 ether);
        feeCore.accrueFees();
        uint256 activeFeeShares = feeModule.claimableEarnShares(feeRecipient);
        (uint256 byValue, uint256 byShares,, bool sharesRound) = _reentryQuotes(feeCore, feeEngine, requestId);
        assertTrue(sharesRound);
        assertLt(byShares, byValue);

        vm.prank(user);
        feeCore.cancelRedeem(requestId, 1);
        uint256 feeShares = feeModule.claimableEarnShares(feeRecipient) - activeFeeShares;
        assertEq(feeShare.balanceOf(receiver) + feeShares, byShares);
        assertEq(feeShares, 152_542_372_881_355_931);
        assertEq(feeShare.balanceOf(receiver), 8_999_999_999_999_999_988);
        assertTrue(feeCore.isAccountingAligned());
    }

    function testStaleCancellationLeavesFeeBaselinesForTheNextFreshCheckpoint() public {
        address feeRecipient = address(0xFEE);
        address excessRecipient = address(0xE1);
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(feeRecipient, 1_000);
        config.excess = ExcessReturnFee(true, excessRecipient, 0, 5_000);
        CoreMockToken feeAsset = new CoreMockToken("Fee Asset", "FAST", 18);
        CoreMockToken feeShare = new CoreMockToken("Fee Share", "FSH", 18);
        StaleAsyncEngine staleEngine = new StaleAsyncEngine(feeAsset);
        EarnVault feeCore = EarnVaultTestDeployer.deploy(address(staleEngine), address(feeShare), operator, config);
        staleEngine.setCore(feeCore);
        feeAsset.mint(user, 100 ether);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());

        _depositInto(feeCore, 10 ether);
        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(4 ether, "", receiver);
        assertTrue(feeModule.shouldChargeRedeem(requestId));
        uint256 mark = feeModule.highWaterMark();
        uint256 target = feeModule.targetBase();
        uint256 targetStartedAt = feeModule.targetStartedAt();
        assertEq(mark, 1 ether * 1e18);

        // The pool grows 20% while its valuation is stale, so the cancellation charges nothing and re-enters at the
        // anchor, a step above the mark.
        vm.warp(block.timestamp + 1 days);
        staleEngine.setRate(1.2 ether);
        staleEngine.setFresh(false);
        assertFalse(feeModule.shouldChargeRedeem(requestId));
        vm.prank(user);
        feeCore.cancelRedeem(requestId, 4 ether);
        assertEq(feeShare.balanceOf(receiver), 4 ether);
        assertEq(feeModule.claimableEarnShares(feeRecipient), 0);

        // An uncharged cancellation moves neither baseline, so the stale growth is charged once the valuation is fresh.
        assertEq(feeModule.highWaterMark(), mark);
        assertEq(feeModule.targetBase(), target);
        assertEq(feeModule.targetStartedAt(), targetStartedAt);
        staleEngine.setFresh(true);
        (uint256 feeAssets,) = feeCore.accrueFees();
        assertEq(feeAssets, 1.1 ether);
        assertTrue(feeCore.isAccountingAligned());
    }

    /// @notice A request recorded without a fee snapshot that re-enters a live pool has nothing for EarnFees to
    ///         settle, so the cancellation leaves EarnFees out.
    function testSnapshotlessCancellationIntoALivePoolSkipsEarnFees() public {
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(address(0xFEE), 1_000);
        CoreMockToken feeAsset = new CoreMockToken("Fee Asset", "FAST", 18);
        CoreMockToken feeShare = new CoreMockToken("Fee Share", "FSH", 18);
        StaleAsyncEngine staleEngine = new StaleAsyncEngine(feeAsset);
        EarnVault feeCore = EarnVaultTestDeployer.deploy(address(staleEngine), address(feeShare), operator, config);
        staleEngine.setCore(feeCore);
        feeAsset.mint(user, 100 ether);

        _depositInto(feeCore, 10 ether);
        staleEngine.setFresh(false);
        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(4 ether, "", receiver);
        staleEngine.setFresh(true);
        assertFalse(IEarnFees(feeCore.earnFees()).shouldChargeRedeem(requestId));

        vm.expectCall(feeCore.earnFees(), abi.encodeWithSelector(IEarnFees.settleCancelledRedeem.selector), 0);
        vm.prank(user);
        feeCore.cancelRedeem(requestId, 4 ether);
        assertEq(feeShare.balanceOf(receiver), 4 ether);
    }

    function testCancellationAfterPendingBaselineRestartRatchetsFeeBaselines() public {
        address feeRecipient = address(0xFEE);
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(feeRecipient, 1_000);
        CoreMockToken feeAsset = new CoreMockToken("Fee Asset", "FAST", 18);
        CoreMockToken feeShare = new CoreMockToken("Fee Share", "FSH", 18);
        StaleAsyncEngine staleEngine = new StaleAsyncEngine(feeAsset);
        EarnVault feeCore = EarnVaultTestDeployer.deploy(address(staleEngine), address(feeShare), operator, config);
        staleEngine.setCore(feeCore);
        feeAsset.mint(user, 100 ether);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());

        _depositInto(feeCore, 10 ether);
        vm.startPrank(user);
        feeShare.approve(address(feeCore), type(uint256).max);
        bytes32 requestId = feeCore.requestRedeem(10 ether, "", receiver);
        vm.stopPrank();

        // A stale cancellation into the empty pool defers the baselines, and a stale request leaves only one unit.
        staleEngine.setFresh(false);
        vm.prank(user);
        feeCore.cancelRedeem(requestId, 10 ether);
        assertTrue(feeModule.feeBaselinesPending());
        vm.startPrank(receiver);
        feeShare.approve(address(feeCore), type(uint256).max);
        requestId = feeCore.requestRedeem(10 ether - 1, "", receiver);
        vm.stopPrank();
        assertEq(feeCore.totalEarnShares(), 1);

        // The fresh cancellation's checkpoint restarts the baselines at the one unit, whose value rounds down.
        staleEngine.setRate(1.2 ether);
        staleEngine.setFresh(true);
        vm.prank(receiver);
        feeCore.cancelRedeem(requestId, 9.9 ether);
        assertFalse(feeModule.feeBaselinesPending());

        (uint256 feeAssets, uint256 feeEarnShares) = feeCore.accrueFees();
        assertEq(feeAssets, 0);
        assertEq(feeEarnShares, 0);
        assertEq(feeModule.claimableEarnShares(feeRecipient), 0);
        assertTrue(feeCore.isAccountingAligned());
    }

    /// @notice A deposit whose checkpoint restarts pending baselines over one unit, whose value rounds down, raises
    ///         them to the pooled value, so the next checkpoint charges none of its principal and later growth is.
    function testDepositAfterPendingBaselineRestartRatchetsFeeBaselines() public {
        address feeRecipient = address(0xFEE);
        address excessRecipient = address(0xE1);
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(feeRecipient, 1_000);
        config.excess = ExcessReturnFee(true, excessRecipient, 0, 5_000);
        CoreMockToken feeAsset = new CoreMockToken("Fee Asset", "FAST", 18);
        CoreMockToken feeShare = new CoreMockToken("Fee Share", "FSH", 18);
        StaleAsyncEngine staleEngine = new StaleAsyncEngine(feeAsset);
        EarnVault feeCore = EarnVaultTestDeployer.deploy(address(staleEngine), address(feeShare), operator, config);
        staleEngine.setCore(feeCore);
        feeAsset.mint(user, 200 ether);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());

        _depositInto(feeCore, 10 ether);
        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(10 ether, "", receiver);

        // A stale cancellation into the empty pool defers the baselines, and a stale request leaves only one unit.
        staleEngine.setFresh(false);
        vm.prank(user);
        feeCore.cancelRedeem(requestId, 10 ether);
        assertTrue(feeModule.feeBaselinesPending());
        vm.startPrank(receiver);
        feeShare.approve(address(feeCore), type(uint256).max);
        feeCore.requestRedeem(10 ether - 1, "", receiver);
        vm.stopPrank();
        assertEq(feeCore.totalEarnShares(), 1);

        // The deposit's checkpoint restarts the baselines at the one unit, valued at 1 rather than 1.2.
        staleEngine.setRate(1.2 ether);
        staleEngine.setFresh(true);
        _depositInto(feeCore, 120 ether);
        assertFalse(feeModule.feeBaselinesPending());
        assertApproxEqAbs(feeModule.highWaterMark(), 1.2 ether * 1e18, 1e18);
        assertEq(feeModule.targetBase(), feeModule.highWaterMark());

        (uint256 feeAssets, uint256 feeEarnShares) = feeCore.accrueFees();
        assertEq(feeAssets, 0);
        assertEq(feeEarnShares, 0);

        // 10 ether of growth pays 10% fixed, then half of the 9 ether left above the target.
        staleEngine.setRate(1.3 ether);
        (feeAssets,) = feeCore.accrueFees();
        assertApproxEqAbs(feeAssets, 5.5 ether, 200);
        assertTrue(feeCore.isAccountingAligned());
    }

    /// @notice A fresh cancellation into an empty pool that has no value keeps the baselines pending, so the
    ///         recovered value is where they start rather than growth above a zero mark.
    function testEmptyPoolCancellationWithoutValueKeepsBaselinesPending() public {
        address feeRecipient = address(0xFEE);
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(feeRecipient, 1_000);
        CoreMockToken feeAsset = new CoreMockToken("Fee Asset", "FAST", 18);
        CoreMockToken feeShare = new CoreMockToken("Fee Share", "FSH", 18);
        StaleAsyncEngine staleEngine = new StaleAsyncEngine(feeAsset);
        EarnVault feeCore = EarnVaultTestDeployer.deploy(address(staleEngine), address(feeShare), operator, config);
        staleEngine.setCore(feeCore);
        feeAsset.mint(user, 200 ether);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());

        _depositInto(feeCore, 10 ether);
        vm.prank(user);
        bytes32 requestId = feeCore.requestRedeem(10 ether, "", receiver);

        // A stale cancellation into the empty pool defers the baselines, and a stale request empties it again.
        staleEngine.setFresh(false);
        vm.prank(user);
        feeCore.cancelRedeem(requestId, 10 ether);
        assertTrue(feeModule.feeBaselinesPending());
        vm.prank(receiver);
        feeShare.approve(address(feeCore), type(uint256).max);
        vm.prank(receiver);
        requestId = feeCore.requestRedeem(10 ether, "", receiver);
        assertEq(feeCore.totalEarnShares(), 0);
        uint256 mark = feeModule.highWaterMark();

        // Fresh, but the pool is worth nothing: the baselines stay pending and unchanged.
        staleEngine.setFresh(true);
        staleEngine.setRate(0);
        vm.prank(receiver);
        feeCore.cancelRedeem(requestId, 10 ether);
        assertTrue(feeModule.feeBaselinesPending());
        assertEq(feeModule.highWaterMark(), mark);

        // The value recovers. The next checkpoint starts the baselines there and charges nothing.
        staleEngine.setRate(1 ether);
        (uint256 feeAssets, uint256 feeEarnShares) = feeCore.accrueFees();
        assertEq(feeAssets, 0);
        assertEq(feeEarnShares, 0);
        assertFalse(feeModule.feeBaselinesPending());
    }

    /// @notice A request filed while the baselines are pending takes no fee snapshot, since those baselines belong
    ///         to an earlier pool. Its cancellation then cannot restore them, and growth from the recovered value is
    ///         charged.
    function testRequestWhileBaselinesPendingTakesNoSnapshot() public {
        _assertRequeueWhilePendingChargesLaterGrowth(true);
        _assertRequeueWhilePendingChargesLaterGrowth(false);
    }

    /// @notice A principal entry that a fresh valuation prices while the baselines are pending starts them at its
    ///         value, so growth before the next checkpoint is charged rather than absorbed into a new mark.
    function testPrincipalEntryWhileBaselinesPendingStartsThem() public {
        _assertEntryWhilePendingStartsBaselines(true);
        _assertEntryWhilePendingStartsBaselines(false);
    }

    /// @dev Two pools: the first leaves through a snapshotless request, the second at twice the price leaves its
    ///      mark behind. Cancelling the first request into the empty pool keeps that foreign mark pending, either at
    ///      a fresh zero value or on a stale valuation. The sole holder then requeues everything.
    function _assertRequeueWhilePendingChargesLaterGrowth(bool freshReopen) internal {
        (StaleAsyncEngine staleEngine, EarnVault feeCore, IEarnFees feeModule) = _newStaleFeeVault();
        address other = address(0xCAFE);
        CoreMockToken(feeCore.asset()).mint(other, 100 ether);
        vm.startPrank(other);
        CoreMockToken(feeCore.asset()).approve(address(feeCore), type(uint256).max);
        CoreMockToken(feeCore.earnShare()).approve(address(feeCore), type(uint256).max);
        vm.stopPrank();

        _depositInto(feeCore, 10 ether);
        staleEngine.setFresh(false);
        vm.prank(user);
        bytes32 first = feeCore.requestRedeem(10 ether, "", receiver);
        staleEngine.setFresh(true);
        staleEngine.setRate(2 ether);
        vm.prank(other);
        feeCore.deposit(20 ether, other, 1);
        uint256 otherShares = CoreMockToken(feeCore.earnShare()).balanceOf(other);
        vm.prank(other);
        feeCore.requestRedeem(otherShares, "", other);
        assertEq(feeCore.totalEarnShares(), 0);

        if (freshReopen) staleEngine.setRate(0);
        else staleEngine.setFresh(false);
        vm.prank(user);
        feeCore.cancelRedeem(first, 1);
        assertTrue(feeModule.feeBaselinesPending());

        staleEngine.setFresh(true);
        staleEngine.setRate(0);
        vm.startPrank(receiver);
        CoreMockToken(feeCore.earnShare()).approve(address(feeCore), type(uint256).max);
        bytes32 requeued = feeCore.requestRedeem(10 ether, "", receiver);
        vm.stopPrank();
        assertFalse(feeModule.pendingFeeSnapshot(requeued).open);

        // The value recovers to 0.5 per EarnShare, where the baselines start.
        staleEngine.setRate(0.5 ether);
        vm.prank(receiver);
        feeCore.cancelRedeem(requeued, 1);
        assertFalse(feeModule.feeBaselinesPending());
        (uint256 feeAssets,) = feeCore.accrueFees();
        assertEq(feeAssets, 0);

        // Growth from 0.5 to 1 on 10 EarnShares pays 10% of 5.
        staleEngine.setRate(1 ether);
        (feeAssets,) = feeCore.accrueFees();
        assertApproxEqAbs(feeAssets, 0.5 ether, 10);
        assertTrue(feeCore.isAccountingAligned());
    }

    /// @dev Two snapshotless requests empty the pool. The one-unit request re-enters first and keeps the baselines
    ///      pending, either at a fresh zero value or on a stale valuation. The rest re-enters on a fresh valuation.
    function _assertEntryWhilePendingStartsBaselines(bool freshReopen) internal {
        (StaleAsyncEngine staleEngine, EarnVault feeCore, IEarnFees feeModule) = _newStaleFeeVault();
        _depositInto(feeCore, 2 ether);
        staleEngine.setFresh(false);
        vm.startPrank(user);
        bytes32 small = feeCore.requestRedeem(1, "", user);
        bytes32 big = feeCore.requestRedeem(2 ether - 1, "", user);
        vm.stopPrank();
        assertEq(feeCore.totalEarnShares(), 0);

        if (freshReopen) {
            staleEngine.setFresh(true);
            staleEngine.setRate(0.5 ether);
        }
        vm.prank(user);
        feeCore.cancelRedeem(small, 1);
        assertTrue(feeModule.feeBaselinesPending());

        staleEngine.setFresh(true);
        staleEngine.setRate(0.5 ether);
        vm.prank(user);
        feeCore.cancelRedeem(big, 1);
        assertFalse(feeModule.feeBaselinesPending());
        assertApproxEqAbs(feeModule.highWaterMark(), 0.5 ether * 1e18, 1e18);

        // The pool grows from 1 to 1.5, which pays 10% of 0.5.
        staleEngine.setRate(0.75 ether);
        (uint256 feeAssets,) = feeCore.accrueFees();
        assertApproxEqAbs(feeAssets, 0.05 ether, 10);
        assertTrue(feeCore.isAccountingAligned());
    }

    function _newStaleFeeVault()
        internal
        returns (StaleAsyncEngine staleEngine, EarnVault feeCore, IEarnFees feeModule)
    {
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(address(0xFEE), 1_000);
        CoreMockToken feeAsset = new CoreMockToken("Fee Asset", "FAST", 18);
        CoreMockToken feeShare = new CoreMockToken("Fee Share", "FSH", 18);
        staleEngine = new StaleAsyncEngine(feeAsset);
        feeCore = EarnVaultTestDeployer.deploy(address(staleEngine), address(feeShare), operator, config);
        staleEngine.setCore(feeCore);
        feeAsset.mint(user, 100 ether);
        feeModule = IEarnFees(feeCore.earnFees());
    }

    function testRequestWorthMoreThanTheSnapshotBoundReverts() public {
        address feeRecipient = address(0xFEE);
        (CoreMockToken feeAsset,, CoreMockAsyncEngine feeEngine, EarnVault feeCore) = _newFeeAsync(feeRecipient);
        IEarnFees feeModule = IEarnFees(feeCore.earnFees());

        // At 1,000 asset units per EarnShare unit, a request within the 2 ** 88 EarnShare bound can be worth more
        // than the 2 ** 96 asset units its snapshot records.
        feeEngine.setRate(1_000 ether);
        uint256 earnShares = 1 << 87;
        feeAsset.mint(user, earnShares * 1_000);
        _depositInto(feeCore, earnShares * 1_000);
        assertEq(feeCore.totalEarnShares(), earnShares);
        assertEq(feeModule.highWaterMark(), 1_000 ether * 1e18);

        uint256 largest = uint256(type(uint96).max) / 1_000;
        vm.startPrank(user);
        vm.expectRevert(EarnFees.InvalidFeeConfiguration.selector);
        feeCore.requestRedeem(largest + 1, "", receiver);
        bytes32 requestId = feeCore.requestRedeem(largest, "", receiver);
        vm.stopPrank();

        IEarnFees.PendingFeeSnapshot memory pending = feeModule.pendingFeeSnapshot(requestId);
        assertEq(pending.burnedEarnShares, largest);
        assertEq(pending.highWaterValue, largest * 1_000);
        assertTrue(feeCore.isAccountingAligned());
    }

    function _deposit(uint256 assets) internal {
        vm.startPrank(user);
        asset.approve(address(core), type(uint256).max);
        core.deposit(assets, user, assets);
        vm.stopPrank();
    }

    /// @dev The active pool's value of `earnShares`; the async mock engine has no synchronous exit to preview.
    function _valueOf(EarnVault feeCore, uint256 earnShares) internal view returns (uint256) {
        return earnShares * feeCore.totalAssets() / feeCore.totalEarnShares();
    }

    /// @dev A cancellation's two re-entry quotes for `requestId` against the settled active pool, each rounded down,
    ///      and whether each division leaves a remainder.
    function _reentryQuotes(EarnVault feeCore, CoreMockAsyncEngine feeEngine, bytes32 requestId)
        internal
        view
        returns (uint256 byValue, uint256 byShares, bool valueRounds, bool sharesRound)
    {
        uint256 supply = feeCore.totalEarnShares();
        uint256 activeAssets = feeCore.totalAssets();
        uint256 returnedShares = feeEngine.requestShares(requestId);
        uint256 returnedValue = feeEngine.valueOf(returnedShares);
        uint256 anchorEngineShares = feeCore.anchorEngineShares();
        uint256 anchorEarnShares = feeCore.anchorEarnShares();
        byValue = Math.mulDiv(returnedValue, supply, activeAssets);
        byShares = Math.mulDiv(returnedShares, anchorEarnShares, anchorEngineShares);
        valueRounds = mulmod(returnedValue, supply, activeAssets) != 0;
        sharesRound = mulmod(returnedShares, anchorEarnShares, anchorEngineShares) != 0;
    }

    function _depositInto(EarnVault feeCore, uint256 assets) internal {
        vm.startPrank(user);
        CoreMockToken(feeCore.asset()).approve(address(feeCore), type(uint256).max);
        CoreMockToken(feeCore.earnShare()).approve(address(feeCore), type(uint256).max);
        feeCore.deposit(assets, user, 1);
        vm.stopPrank();
    }

    function _newFeeAsync(address feeRecipient)
        internal
        returns (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore)
    {
        return _newFeeAsyncWithDecimals(feeRecipient, 18);
    }

    function _newFeeAsyncWithDecimals(address feeRecipient, uint8 decimals)
        internal
        returns (CoreMockToken feeAsset, CoreMockToken feeShare, CoreMockAsyncEngine feeEngine, EarnVault feeCore)
    {
        FeeConfig memory config;
        config.fixedFeeCount = 1;
        config.fixedFees[0] = FixedFeeRecipient(feeRecipient, 1_000);
        feeAsset = new CoreMockToken("Fee Asset", "FAST", decimals);
        feeShare = new CoreMockToken("Fee Share", "FSH", decimals);
        feeEngine = new CoreMockAsyncEngine(feeAsset);
        feeCore = EarnVaultTestDeployer.deploy(address(feeEngine), address(feeShare), operator, config);
        feeEngine.setCore(feeCore);
        feeAsset.mint(user, 100 ether);
    }
}
