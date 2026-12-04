// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { VedaEngine } from "../../../../src/earn/engines/veda/VedaEngine.sol";
import { VedaForwardingSolver } from "../../../../src/earn/engines/veda/VedaForwardingSolver.sol";
import { IEarnFees } from "../../../../src/interfaces/earn/IEarnFees.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IBoringQueue } from "../../../../src/interfaces/external/veda/IBoringQueue.sol";
import { OnChainWithdraw, VedaRedeemRequest } from "../../../../src/interfaces/external/veda/VedaTypes.sol";
import { EarnEngineForkTest, IForkToken } from "../../helpers/EarnForkTestBase.sol";

/// @dev The per-asset terms of Veda's BoringOnChainQueue, which the engine's interface does not carry.
interface IBoringQueueTerms {
    function withdrawAssets(address assetOut)
        external
        view
        returns (
            bool allowWithdraws,
            uint24 secondsToMaturity,
            uint24 minimumSecondsToDeadline,
            uint16 minDiscount,
            uint16 maxDiscount,
            uint96 minimumShares
        );
}

/// @notice Veda checks on top of the shared ones, against a live EarnVault whose VedaEngine holds a real
///         BoringVault: a queued request files on Veda's Queue, settles through the engine's
///         VedaForwardingSolver once mature and pays its stored receiver the Queue's fixed amount, and a
///         cancellation returns the queued shares. Immediate exits draw on the BoringVault's buffer, which
///         each test's own deposit fills.
abstract contract VedaEngineForkTest is EarnEngineForkTest {
    /// @dev Holds a request each test leaves open, to check it stays untouched.
    address internal other = makeAddr("fork.other");

    /// @return The VedaForwardingSolver the engine authorizes, which settles its queued requests.
    function _forwarder() internal pure virtual returns (address);

    function test_fork_engineIsWiredToItsBoringVault() public onlyFork {
        VedaEngine engine = VedaEngine(vault.engine());
        assertEq(engine.earnVault(), address(vault), "bound EarnVault");
        assertEq(engine.baseAsset(), asset, "base asset");
        assertEq(address(engine.peripheryRegistry().vault()), address(engine.vault()), "registry BoringVault");
        assertTrue(address(engine.queue()) != address(0), "queue active");
        assertTrue(engine.authorizedForwarder(_forwarder()), "forwarder authorized");
    }

    function test_fork_queuedRedeemSettlesThroughTheForwarder() public onlyFork {
        VedaEngine engine = VedaEngine(vault.engine());
        uint256 openBefore = vault.openRedeemRequestCount();
        uint256 supplyBefore = vault.totalEarnShares();
        // Live requests may be open or earmarked already, so only this test's changes are asserted.
        uint256 unresolvedBefore = engine.unresolvedClaimCount();
        uint256 settledBefore = engine.settled(asset);
        (bytes32 otherId, bytes32 otherBefore) = _otherRequest(engine);
        uint256 earnShares = _deposit();

        (bytes32 requestId, OnChainWithdraw memory request) = _request(engine, user, earnShares, receiver);
        assertEq(vault.openRedeemRequestCount(), openBefore + 2, "requests opened");
        assertEq(vault.totalEarnShares(), supplyBefore, "request burned the EarnShare");
        assertLe(request.amountOfAssets, amount, "queued more than deposited");
        assertTrue(vault.isAccountingAligned(), "aligned with a request open");

        vm.warp(uint256(request.creationTime) + request.secondsToMaturity);
        VedaForwardingSolver forwarder = VedaForwardingSolver(_forwarder());
        vm.prank(forwarder.owner());
        forwarder.setAuthorizedSolver(address(this), true);
        bytes32[] memory requestIds = new bytes32[](1);
        requestIds[0] = requestId;
        uint256 before = IForkToken(asset).balanceOf(receiver);
        assertEq(forwarder.solveAndForward(requestIds, false), 1, "forwarded");

        assertEq(IForkToken(asset).balanceOf(receiver) - before, request.amountOfAssets, "paid the fixed amount");
        (VedaEngine.ClaimStatus status,) = engine.getClaim(requestId);
        assertEq(uint8(status), uint8(VedaEngine.ClaimStatus.Paid), "claim paid");
        assertEq(vault.openRedeemRequestCount(), openBefore + 1, "request closed");
        assertEq(engine.settled(asset), settledBefore, "nothing left earmarked");
        assertEq(engine.unresolvedClaimCount(), unresolvedBefore + 1, "claim resolved");
        assertEq(_requestRecord(engine, otherId), otherBefore, "settlement touched another request");
        assertTrue(vault.isAccountingAligned(), "aligned after settlement");
    }

    function test_fork_cancelledRequestReturnsNoMoreThanItBurned() public onlyFork {
        VedaEngine engine = VedaEngine(vault.engine());
        uint256 openBefore = vault.openRedeemRequestCount();
        uint256 unresolvedBefore = engine.unresolvedClaimCount();
        uint256 heldBefore = IForkToken(share).balanceOf(receiver);
        (bytes32 otherId, bytes32 otherBefore) = _otherRequest(engine);
        uint256 earnShares = _deposit();
        (bytes32 requestId,) = _request(engine, user, earnShares, receiver);

        vm.prank(user);
        vault.cancelRedeem(requestId, 1);

        // A cancellation re-enters the queued shares for the request's receiver.
        uint256 returned = IForkToken(share).balanceOf(receiver) - heldBefore;
        assertGt(returned, 0, "cancellation returned the EarnShare");
        assertLe(returned, earnShares, "cancellation minted more than it burned");
        assertLe(vault.previewRedeem(returned), amount, "cancellation returned more value than deposited");
        (VedaEngine.ClaimStatus status,) = engine.getClaim(requestId);
        assertEq(uint8(status), uint8(VedaEngine.ClaimStatus.Cancelled), "claim cancelled");
        assertEq(vault.openRedeemRequestCount(), openBefore + 1, "request closed");
        assertEq(engine.unresolvedClaimCount(), unresolvedBefore + 1, "claim resolved");
        assertEq(_requestRecord(engine, otherId), otherBefore, "cancellation touched another request");
        assertTrue(vault.isAccountingAligned(), "aligned after cancellation");
    }

    /// @dev Opens a request from another account that the test leaves alone, and fingerprints its records.
    function _otherRequest(VedaEngine engine) internal returns (bytes32 requestId, bytes32 record) {
        _admit(share, other);
        _fund(asset, other, amount);
        vm.startPrank(other);
        IForkToken(asset).approve(address(vault), amount);
        uint256 earnShares = vault.deposit(amount, other, 1);
        IForkToken(share).approve(address(vault), earnShares);
        vm.stopPrank();
        (requestId,) = _request(engine, other, earnShares, other);
        record = _requestRecord(engine, requestId);
    }

    /// @dev Everything stored for one request: the engine's claim, the Queue's record, and its fee snapshot.
    function _requestRecord(VedaEngine engine, bytes32 requestId) internal view returns (bytes32) {
        (VedaEngine.ClaimStatus status, OnChainWithdraw memory claim) = engine.getClaim(requestId);
        return keccak256(
            abi.encode(
                status,
                claim,
                engine.queue().getOnChainWithdraw(requestId),
                IEarnFees(vault.earnFees()).pendingFeeSnapshot(requestId)
            )
        );
    }

    /// @dev Files a request from the owner for the EarnShare on the Queue's own terms, paying the given
    ///      receiver, with its preview as the floor.
    function _request(VedaEngine engine, address owner, uint256 earnShares, address to)
        internal
        returns (bytes32 requestId, OnChainWithdraw memory request)
    {
        IBoringQueue queue = engine.queue();
        (bool allowWithdraws,, uint24 minimumSecondsToDeadline, uint16 minDiscount,, uint96 minimumShares) =
            IBoringQueueTerms(address(queue)).withdrawAssets(asset);
        assertTrue(allowWithdraws, "queue accepts the asset");
        uint128 engineShares = uint128(vault.convertToEngineShares(earnShares));
        assertGe(engineShares, minimumShares, "request below the queue minimum");
        uint128 quoted = queue.previewAssetsOut(asset, engineShares, minDiscount);
        bytes memory engineData = abi.encode(
            VedaRedeemRequest({
                assetOut: asset,
                discountBps: minDiscount,
                secondsToDeadline: minimumSecondsToDeadline,
                minQueuedAssets: quoted
            })
        );
        vm.prank(owner);
        requestId = vault.requestRedeem(earnShares, engineData, to);
        request = queue.getOnChainWithdraw(requestId);
        assertEq(request.user, address(engine), "engine files as the queue user");
        assertEq(request.amountOfShares, engineShares, "queued the converted engine shares");
        assertEq(request.amountOfAssets, quoted, "queue fixed its preview");
    }
}

/// @notice The live EarnVault over a Veda BoringVault on OUSD.
/// @dev forge test --match-path 'test/earn/engines/*/*Fork.t.sol' --fork-url https://rpc.tempo.xyz --hardfork tempo:<active>
contract VedaEngineOUSDLiveForkTest is VedaEngineForkTest {
    function _vault() internal pure override returns (IEarnVault) {
        return IEarnVault(0x5b3cad0FC72839121A2b4A28027ffD5078125E6b);
    }

    function _forwarder() internal pure override returns (address) {
        return 0x37AAD9DF0ec584e1897cF206F2A7cD3E50350ad6;
    }
}

/// @notice The live EarnVault over one Veda BoringVault on USDC.e.
contract VedaEngineUSDCeLiveForkTest is VedaEngineForkTest {
    function _vault() internal pure override returns (IEarnVault) {
        return IEarnVault(0x6C8540f564900f84Ac82D6Eed5Afe57a3A3903A2);
    }

    function _forwarder() internal pure override returns (address) {
        return 0x55Ac17EEFbfac0DD277A52A7B5FfF1BD4Dc0a63A;
    }
}

/// @notice The live EarnVault over a second Veda BoringVault on USDC.e.
contract VedaEngineUSDCeSecondLiveForkTest is VedaEngineForkTest {
    function _vault() internal pure override returns (IEarnVault) {
        return IEarnVault(0x28c11B9c8fe1de3C36727089C7Ff061fA9528BDC);
    }

    function _forwarder() internal pure override returns (address) {
        return 0xf2CE54f614819a06A0B6D10F29270a435e643D7E;
    }
}
