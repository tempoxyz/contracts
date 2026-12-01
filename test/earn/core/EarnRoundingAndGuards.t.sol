// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Targeted checks of rounding directions and guards the stateful suites reach rarely: the reward-rate limit rounds the
// rate up, a queued request's high-water snapshot rounds up, a cancellation's fee EarnShare split rounds each
// non-last recipient down, and the vault refuses an empty contribution, an engine deposit that credits no shares, and
// finalizing a request that is not open.
import { Test, Vm } from "forge-std/Test.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { EarnFees } from "../../../src/earn/core/EarnFees.sol";
import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { FeeConfig, FixedFeeRecipient } from "../../../src/interfaces/earn/EarnFeeTypes.sol";
import { IEarnFees } from "../../../src/interfaces/earn/IEarnFees.sol";
import { IEarnEngine } from "../../../src/interfaces/earn/engines/IEarnEngine.sol";
import { IEarnEngineRedeem } from "../../../src/interfaces/earn/engines/IEarnEngineRedeem.sol";
import { CoreMockAsyncEngine, CoreMockToken, earnVaultTestNoFees } from "../helpers/EarnVaultMocks.sol";
import { EarnVaultTestDeployer } from "../helpers/EarnVaultTestDeployer.sol";
import { ProportionalMockEngine } from "./EarnVaultInvariant.t.sol";

/// @dev An engine whose deposits can be switched to take the assets and credit no engine shares, reporting none.
contract SwallowingEngine {
    CoreMockToken public immutable assetToken;
    bool public swallow;
    mapping(address => uint256) public balanceOf;

    constructor(CoreMockToken asset_) {
        assetToken = asset_;
    }

    function setSwallow(bool value) external {
        swallow = value;
    }

    function asset() external view returns (address) {
        return address(assetToken);
    }

    function shareScale() external view returns (uint256) {
        return 10 ** uint256(assetToken.decimals());
    }

    function deposit(uint256 assets) external returns (uint256 shares) {
        require(assetToken.transferFrom(msg.sender, address(this), assets), "TRANSFER");
        if (swallow) return 0;
        shares = assets;
        balanceOf[msg.sender] += shares;
    }

    function redeem(uint256 shares, address receiver, uint256) external returns (uint256) {
        balanceOf[msg.sender] -= shares;
        require(assetToken.transfer(receiver, shares), "TRANSFER");
        return shares;
    }

    function previewRedeem(uint256 shares) external pure returns (uint256) {
        return shares;
    }

    function totalShares() external view returns (uint256) {
        return balanceOf[msg.sender];
    }

    function valueOf(uint256 shares) external pure returns (uint256) {
        return shares;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IEarnEngine).interfaceId
            || interfaceId == type(IEarnEngineRedeem).interfaceId;
    }
}

contract EarnRoundingAndGuardsTest is Test {
    address internal constant OPERATOR = address(0xAD);
    address internal constant FIXED_A = address(0xF1);
    address internal constant FIXED_B = address(0xF2);
    address internal user = makeAddr("user");
    address internal receiver = makeAddr("receiver");

    // Reward-rate limit.

    /// @dev Three whole EarnShare make the rate a third of an engine-share unit above the limit after one more unit,
    ///      which only a rate rounded up rejects.
    function testRewardRateLimitRejectsAFractionAboveTheLimit() public {
        (CoreMockToken asset, EarnVault core) = _proportionalVault();
        _deposit(asset, core, 3 ether);
        uint256 limit = core.rewardRateBaseline() * core.MAX_REWARD_RATE_MULTIPLIER();

        asset.mint(user, 1_000 ether);
        vm.startPrank(user);
        asset.approve(address(core), type(uint256).max);
        core.contribute(99 * 3 ether);
        assertEq(core.normalizedRewardRate(), limit);

        vm.expectRevert(abi.encodeWithSelector(EarnVault.RewardRateLimitExceeded.selector, limit + 1, 1 ether));
        core.contribute(1);
        vm.stopPrank();
    }

    function testNormalizedRewardRateRoundsUp() public {
        (CoreMockToken asset, EarnVault core) = _proportionalVault();
        _deposit(asset, core, 3 ether);
        asset.mint(user, 1);
        vm.startPrank(user);
        asset.approve(address(core), 1);
        core.contribute(1);
        vm.stopPrank();
        // (3e18 + 1) engine shares over 3 whole EarnShare.
        assertEq(core.normalizedRewardRate(), 1 ether + 1);
    }

    // Guards.

    function testContributeRejectsZeroAssets() public {
        (CoreMockToken asset, EarnVault core) = _proportionalVault();
        _deposit(asset, core, 1 ether);
        vm.prank(user);
        vm.expectRevert(EarnVault.ZeroAmount.selector);
        core.contribute(0);
    }

    /// @dev An engine that takes the assets and credits no shares reports a matching zero, so only the measured
    ///      share increase can refuse it.
    function testContributeRejectsAnEngineDepositThatCreditsNoShares() public {
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        SwallowingEngine engine = new SwallowingEngine(asset);
        EarnVault core = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
        _deposit(asset, core, 1 ether);

        engine.setSwallow(true);
        asset.mint(user, 1 ether);
        vm.startPrank(user);
        asset.approve(address(core), 1 ether);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        core.contribute(1 ether);
        vm.stopPrank();
        assertEq(asset.balanceOf(user), 1 ether);
    }

    function testFinalizeRejectsARequestThatIsNotOpen() public {
        (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault core) = _asyncVault(earnVaultTestNoFees());
        _deposit(asset, core, 10 ether);
        vm.startPrank(user);
        bytes32 settled = core.requestRedeem(2 ether, "", receiver);
        bytes32 open = core.requestRedeem(3 ether, "", receiver);
        vm.stopPrank();
        engine.solve(settled, 2 ether);
        assertEq(core.openRedeemRequestCount(), 1);

        asset.mint(address(core), 1 ether);
        vm.startPrank(address(engine));
        vm.expectRevert(abi.encodeWithSelector(EarnVault.RequestNotOpen.selector, settled));
        core.finalizeRedeem(settled, address(asset), 1 ether);
        bytes32 unknown = keccak256("unknown");
        vm.expectRevert(abi.encodeWithSelector(EarnVault.RequestNotOpen.selector, unknown));
        core.finalizeRedeem(unknown, address(asset), 0);
        vm.stopPrank();

        assertEq(core.openRedeemRequestCount(), 1);
        assertTrue(core.pendingRedeem(open).open);
        assertEq(asset.balanceOf(receiver), 2 ether);
    }

    // Fee snapshots and splits.

    /// @dev The snapshot values the burned EarnShare at the high-water mark rounded up, so growth while queued is
    ///      charged only above at least the mark's whole value.
    function testFuzzRequestSnapshotRoundsHighWaterValueUp(uint256 burned, uint256 growth) public {
        (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault core) = _asyncVault(_twoFixedFees());
        EarnFees fees = EarnFees(core.earnFees());
        _deposit(asset, core, 10 ether);
        engine.setRate(1 ether + bound(growth, 1e15, 0.5 ether));
        core.accrueFees();

        burned = bound(burned, 1 ether, 9 ether);
        vm.prank(user);
        bytes32 requestId = core.requestRedeem(burned, "", receiver);

        uint256 mark = fees.highWaterMark();
        uint256 scale = fees.earnShareScale() * 1e18;
        IEarnFees.PendingFeeSnapshot memory pending = fees.pendingFeeSnapshot(requestId);
        assertEq(pending.burnedEarnShares, burned);
        assertEq(pending.highWaterValue, Math.mulDiv(mark, burned, scale, Math.Rounding.Ceil));
    }

    function testRequestSnapshotRoundsAFractionalHighWaterValueUp() public {
        (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault core) = _asyncVault(_twoFixedFees());
        EarnFees fees = EarnFees(core.earnFees());
        _deposit(asset, core, 10 ether);
        engine.setRate(1.1 ether);
        core.accrueFees();

        uint256 burned = 3 ether + 7;
        vm.prank(user);
        bytes32 requestId = core.requestRedeem(burned, "", receiver);

        uint256 mark = fees.highWaterMark();
        uint256 scale = fees.earnShareScale() * 1e18;
        assertNotEq(mulmod(mark, burned, scale), 0);
        uint256 value = fees.pendingFeeSnapshot(requestId).highWaterValue;
        assertEq(value, mark * burned / scale + 1);
        assertGe(value * scale, mark * burned);
    }

    /// @dev A charged cancellation splits its fee EarnShare by fee assets: every recipient but the last rounds down
    ///      and the last takes the rest, so no recipient is credited ahead of its share.
    function testFuzzCancellationSplitsFeeEarnSharesRoundingDown(uint256 queued, uint256 growth) public {
        (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault core) = _asyncVault(_twoFixedFees());
        EarnFees fees = EarnFees(core.earnFees());
        _deposit(asset, core, 10 ether);
        queued = bound(queued, 1 ether, 9 ether);
        vm.prank(user);
        bytes32 requestId = core.requestRedeem(queued, "", receiver);
        vm.warp(block.timestamp + 1);
        engine.setRate(1 ether + bound(growth, 1e15, 0.5 ether));
        core.accrueFees();

        uint256 totalBefore = fees.totalClaimableEarnShares();
        uint256[2] memory claimableBefore = [fees.claimableEarnShares(FIXED_A), fees.claimableEarnShares(FIXED_B)];
        vm.recordLogs();
        vm.prank(user);
        core.cancelRedeem(requestId, 1);
        (uint256[2] memory feeAssets, uint256[2] memory earnShares) = _cancellationAllocations(vm.getRecordedLogs());
        assertEq(fees.claimableEarnShares(FIXED_A), claimableBefore[0] + earnShares[0]);
        assertEq(fees.claimableEarnShares(FIXED_B), claimableBefore[1] + earnShares[1]);

        uint256 total = earnShares[0] + earnShares[1];
        assertGt(feeAssets[0], 0);
        assertGt(feeAssets[1], 0);
        assertEq(fees.totalClaimableEarnShares(), totalBefore + total);
        assertEq(earnShares[0], Math.mulDiv(total, feeAssets[0], feeAssets[0] + feeAssets[1]));
    }

    function testCancellationRoundsAFractionalFeeSplitDown() public {
        (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault core) = _asyncVault(_twoFixedFees());
        _deposit(asset, core, 10 ether);
        vm.prank(user);
        bytes32 requestId = core.requestRedeem(4 ether + 1234567, "", receiver);
        vm.warp(block.timestamp + 1);
        engine.setRate(1.2 ether);
        core.accrueFees();

        vm.recordLogs();
        vm.prank(user);
        core.cancelRedeem(requestId, 1);
        (uint256[2] memory feeAssets, uint256[2] memory earnShares) = _cancellationAllocations(vm.getRecordedLogs());

        uint256 total = earnShares[0] + earnShares[1];
        assertNotEq(mulmod(total, feeAssets[0], feeAssets[0] + feeAssets[1]), 0);
        assertEq(earnShares[0], total * feeAssets[0] / (feeAssets[0] + feeAssets[1]));
    }

    // Helpers.

    /// @dev The two allocations a cancellation's own charge credited: the allocation events after the last checkpoint.
    function _cancellationAllocations(Vm.Log[] memory logs)
        internal
        pure
        returns (uint256[2] memory feeAssets, uint256[2] memory earnShares)
    {
        bytes32 accrued = EarnFees.FeesAccrued.selector;
        bytes32 allocated = EarnFees.FeeEarnSharesAllocated.selector;
        uint256 start;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == accrued) start = i + 1;
        }
        uint256 found;
        for (uint256 i = start; i < logs.length; i++) {
            if (logs[i].topics[0] != allocated) continue;
            address recipient = address(uint160(uint256(logs[i].topics[2])));
            require(recipient == FIXED_A || recipient == FIXED_B, "configured recipient");
            uint256 slot = recipient == FIXED_A ? 0 : 1;
            (feeAssets[slot], earnShares[slot]) = abi.decode(logs[i].data, (uint256, uint256));
            found += 1;
        }
        require(found == 2, "two allocations");
    }

    function _twoFixedFees() internal pure returns (FeeConfig memory config) {
        config.fixedFeeCount = 2;
        config.fixedFees[0] = FixedFeeRecipient(FIXED_A, 1_000);
        config.fixedFees[1] = FixedFeeRecipient(FIXED_B, 500);
    }

    function _proportionalVault() internal returns (CoreMockToken asset, EarnVault core) {
        asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        ProportionalMockEngine engine = new ProportionalMockEngine(asset, 18);
        core = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
    }

    function _asyncVault(FeeConfig memory config)
        internal
        returns (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault core)
    {
        asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        engine = new CoreMockAsyncEngine(asset);
        core = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, config);
        engine.setCore(core);
        vm.prank(user);
        share.approve(address(core), type(uint256).max);
    }

    function _deposit(CoreMockToken asset, EarnVault core, uint256 assets) internal {
        asset.mint(user, assets);
        vm.startPrank(user);
        asset.approve(address(core), assets);
        core.deposit(assets, user, 1);
        vm.stopPrank();
    }
}
