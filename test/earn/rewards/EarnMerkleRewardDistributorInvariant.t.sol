// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Stateful payout invariants for the Merkle reward distributor.
// forge-lint: disable-start(multi-contract-file)
import { IEarnVault } from "../../../src/interfaces/earn/IEarnVault.sol";
import { EarnMerkleRewardDistributor } from "../../../src/earn/rewards/EarnMerkleRewardDistributor.sol";
import { Test } from "forge-std/Test.sol";
import { FaultyMockToken, RewardVaultMock } from "../helpers/EarnVaultMocks.sol";
import { RevertRecordingHandler } from "../helpers/RevertRecordingHandler.sol";

/// @dev Publishes growing cumulative roots over three indexes and pays them by claim and multiproof batch. Each
///      root's four leaves are indexes 0, 1 and 2 plus a second copy of index 0's leaf, so batches repeat an index.
///      The handler owns the distributor, and each index pays its own recipient.
contract EarnMerkleRewardDistributorHandler is RevertRecordingHandler {
    uint256 internal constant indexCount = 3;
    uint256 internal constant maxStep = 1_000 ether;
    address internal constant funder = address(0xF00D);

    FaultyMockToken public immutable asset;
    FaultyMockToken public immutable share;
    EarnMerkleRewardDistributor public immutable distributor;

    address[indexCount] public recipients;
    /// @dev Each index's cumulative entitlement in the latest published root.
    uint256[indexCount] public entitlement;
    bool[indexCount] public blocked;
    /// @dev EarnShares ever credited to the distributor.
    uint256 public credited;
    uint256 public publishedRoots;
    /// @dev Whether a payout differed from the unpaid entitlement of its index.
    bool public payoutMismatch;
    uint256 private settlementCount;

    constructor(FaultyMockToken asset_, FaultyMockToken share_, RewardVaultMock vault) {
        asset = asset_;
        share = share_;
        distributor = new EarnMerkleRewardDistributor(
            IEarnVault(address(vault)),
            address(0x7EA5),
            keccak256("invariant-campaign"),
            uint40(block.timestamp + 365 days),
            address(this)
        );
        recipients[0] = address(0xA11CE);
        recipients[1] = address(0xB0B);
        recipients[2] = address(0xCA201);
        vm.prank(funder);
        asset.approve(address(distributor), type(uint256).max);
    }

    /// @dev Raises each entitlement by up to `maxStep` and publishes the root. Mode 0 credits the shortfall
    ///      directly, mode 1 funds it with one extra asset through the EarnVault, and mode 2 funds nothing, which
    ///      must be refused while the balance does not cover the unpaid total.
    function publish(uint256 stepA, uint256 stepB, uint256 stepC, uint8 mode) external {
        uint256[indexCount] memory next;
        next[0] = entitlement[0] + bound(stepA, 0, maxStep);
        next[1] = entitlement[1] + bound(stepB, 0, maxStep);
        next[2] = entitlement[2] + bound(stepC, 0, maxStep);
        uint256 total = next[0] + next[1] + next[2];
        bytes32 root = _root(_leaves(next));
        bytes32 statement = keccak256(abi.encode("statement", publishedRoots + 1));
        uint64 version = distributor.rootVersion();
        uint256 unpaid = total - distributor.totalPaid();
        uint256 balance = share.balanceOf(address(distributor));
        uint256 shortfall = unpaid > balance ? unpaid - balance : 0;

        mode %= 3;
        if (mode == 0) {
            if (shortfall != 0) {
                share.mint(address(distributor), shortfall);
                credited += shortfall;
            }
            try distributor.publishRoot(version, root, total, statement) { }
            catch (bytes memory reason) {
                _expectOnly(reason);
                return;
            }
        } else if (mode == 1) {
            uint256 assets = shortfall + 1;
            asset.mint(funder, assets);
            try distributor.fundAndPublishRoot(
                keccak256(abi.encode("settlement", ++settlementCount)),
                version,
                funder,
                assets,
                assets,
                root,
                total,
                statement
            ) {
                credited += assets;
            } catch (bytes memory reason) {
                _expectOnly(reason);
                return;
            }
        } else {
            try distributor.publishRoot(version, root, total, statement) {
                if (shortfall != 0) payoutMismatch = true;
            } catch (bytes memory reason) {
                _expectOnly(
                    reason, shortfall != 0 ? EarnMerkleRewardDistributor.InsufficientFunding.selector : bytes4(0)
                );
                return;
            }
        }
        entitlement = next;
        publishedRoots++;
    }

    function claim(uint8 slotSeed) external {
        if (publishedRoots == 0) return;
        uint256 slot = slotSeed % 4;
        bytes32[4] memory leaves = _leaves(entitlement);
        bytes32[] memory proof = new bytes32[](2);
        proof[0] = leaves[slot ^ 1];
        proof[1] = slot < 2 ? _hashPair(leaves[2], leaves[3]) : _hashPair(leaves[0], leaves[1]);
        uint256 index = _index(slot);
        address recipient = recipients[index];
        uint256 amount = entitlement[index];
        uint256 paidBefore = distributor.cumulativePaid(index);
        uint256 balanceBefore = share.balanceOf(recipient);

        try distributor.claim(index, recipient, amount, proof) returns (uint256 paid) {
            if (
                amount <= paidBefore || blocked[index] || paid != amount - paidBefore
                    || share.balanceOf(recipient) != balanceBefore + paid
            ) payoutMismatch = true;
        } catch (bytes memory reason) {
            bytes4 expected;
            if (amount <= paidBefore) expected = EarnMerkleRewardDistributor.NothingOwed.selector;
            else if (blocked[index]) expected = EarnMerkleRewardDistributor.TokenCallFailed.selector;
            _expectOnly(reason, expected);
        }
    }

    /// @dev Pushes all four leaves, which carry index 0 twice.
    function pushAll() external {
        uint256[] memory slots = new uint256[](4);
        for (uint256 i; i < 4; ++i) {
            slots[i] = i;
        }
        _push(slots, new bytes32[](0), _flags(3, true, true));
    }

    /// @dev Pushes one subtree's pair of leaves with the other subtree's root as proof.
    function pushPair(bool right) external {
        bytes32[4] memory leaves = _leaves(entitlement);
        uint256[] memory slots = new uint256[](2);
        slots[0] = right ? 2 : 0;
        slots[1] = right ? 3 : 1;
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = right ? _hashPair(leaves[0], leaves[1]) : _hashPair(leaves[2], leaves[3]);
        _push(slots, proof, _flags(2, true, false));
    }

    function pushOne(uint8 slotSeed) external {
        bytes32[4] memory leaves = _leaves(entitlement);
        uint256 slot = slotSeed % 4;
        uint256[] memory slots = new uint256[](1);
        slots[0] = slot;
        bytes32[] memory proof = new bytes32[](2);
        proof[0] = leaves[slot ^ 1];
        proof[1] = slot < 2 ? _hashPair(leaves[2], leaves[3]) : _hashPair(leaves[0], leaves[1]);
        _push(slots, proof, _flags(2, false, false));
    }

    function setBlocked(uint8 recipientSeed, bool value) external {
        uint256 index = recipientSeed % indexCount;
        blocked[index] = value;
        share.setBlockedRecipient(recipients[index], value);
    }

    function _push(uint256[] memory slots, bytes32[] memory proof, bool[] memory flags) private {
        if (publishedRoots == 0) return;
        uint256 length = slots.length;
        uint256[] memory indexes = new uint256[](length);
        address[] memory batchRecipients = new address[](length);
        uint256[] memory amounts = new uint256[](length);
        bool[indexCount] memory inBatch;
        for (uint256 i; i < length; ++i) {
            uint256 index = _index(slots[i]);
            indexes[i] = index;
            batchRecipients[i] = recipients[index];
            amounts[i] = entitlement[index];
            inBatch[index] = true;
        }
        uint256[indexCount] memory paidBefore;
        uint256[indexCount] memory balanceBefore;
        for (uint256 i; i < indexCount; ++i) {
            paidBefore[i] = distributor.cumulativePaid(i);
            balanceBefore[i] = share.balanceOf(recipients[i]);
        }

        try distributor.pushBatch(distributor.rootVersion(), indexes, batchRecipients, amounts, proof, flags) returns (
            uint256 paidCount, uint256 paidEarnShares, uint256 skippedCount
        ) {
            uint256 expectedCount;
            uint256 expectedShares;
            for (uint256 i; i < indexCount; ++i) {
                uint256 owed =
                    inBatch[i] && !blocked[i] && entitlement[i] > paidBefore[i] ? entitlement[i] - paidBefore[i] : 0;
                if (owed != 0) expectedCount++;
                expectedShares += owed;
                if (
                    share.balanceOf(recipients[i]) != balanceBefore[i] + owed
                        || distributor.cumulativePaid(i) != paidBefore[i] + owed
                ) payoutMismatch = true;
            }
            if (
                paidCount != expectedCount || paidEarnShares != expectedShares || skippedCount != length - expectedCount
            ) {
                payoutMismatch = true;
            }
        } catch (bytes memory reason) {
            _expectOnly(reason);
        }
    }

    function _index(uint256 slot) private pure returns (uint256) {
        return slot == 3 ? 0 : slot;
    }

    function _leaves(uint256[indexCount] memory amounts) private view returns (bytes32[4] memory leaves) {
        for (uint256 slot; slot < 4; ++slot) {
            uint256 index = _index(slot);
            leaves[slot] = distributor.leaf(index, recipients[index], amounts[index]);
        }
    }

    function _root(bytes32[4] memory leaves) private pure returns (bytes32) {
        return _hashPair(_hashPair(leaves[0], leaves[1]), _hashPair(leaves[2], leaves[3]));
    }

    function _hashPair(bytes32 left, bytes32 right) private pure returns (bytes32) {
        return left < right ? keccak256(bytes.concat(left, right)) : keccak256(bytes.concat(right, left));
    }

    function _flags(uint256 length, bool first, bool rest) private pure returns (bool[] memory flags) {
        flags = new bool[](length);
        flags[0] = first;
        for (uint256 i = 1; i < length; ++i) {
            flags[i] = rest;
        }
    }
}

contract EarnMerkleRewardDistributorInvariantTest is Test {
    FaultyMockToken private share;
    EarnMerkleRewardDistributor private distributor;
    EarnMerkleRewardDistributorHandler private handler;

    function setUp() public {
        vm.warp(1_000_000);
        FaultyMockToken asset = new FaultyMockToken("Reward", "RWD", 6);
        share = new FaultyMockToken("Reward", "RWD", 6);
        handler = new EarnMerkleRewardDistributorHandler(asset, share, new RewardVaultMock(asset, share));
        distributor = handler.distributor();

        bytes4[] memory selectors = new bytes4[](6);
        selectors[0] = EarnMerkleRewardDistributorHandler.publish.selector;
        selectors[1] = EarnMerkleRewardDistributorHandler.claim.selector;
        selectors[2] = EarnMerkleRewardDistributorHandler.pushAll.selector;
        selectors[3] = EarnMerkleRewardDistributorHandler.pushPair.selector;
        selectors[4] = EarnMerkleRewardDistributorHandler.pushOne.selector;
        selectors[5] = EarnMerkleRewardDistributorHandler.setBlocked.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function invariant_actionsRevertOnlyWithExpectedErrors() public view {
        assertFalse(handler.revertedUnexpectedly(), vm.toString(handler.unexpectedRevertReason()));
    }

    /// @dev Every payout, a repeated index within one batch included, pays exactly its index's unpaid entitlement.
    function invariant_payoutsPayOnlyUnpaidEntitlement() public view {
        assertFalse(handler.payoutMismatch());
    }

    function invariant_paidNeverExceedsLatestEntitlement() public view {
        for (uint256 i; i < 3; ++i) {
            uint256 received = share.balanceOf(handler.recipients(i));
            assertEq(received, distributor.cumulativePaid(i));
            assertLe(received, handler.entitlement(i));
        }
    }

    function invariant_balanceCoversOutstandingLiability() public view {
        uint256 total = distributor.rootTotalEntitlement();
        assertEq(total, handler.entitlement(0) + handler.entitlement(1) + handler.entitlement(2));
        assertGe(share.balanceOf(address(distributor)), total - distributor.totalPaid());
    }

    function invariant_earnSharesAreConserved() public view {
        uint256 received;
        for (uint256 i; i < 3; ++i) {
            received += share.balanceOf(handler.recipients(i));
        }
        assertEq(distributor.totalPaid(), received);
        assertEq(share.balanceOf(address(distributor)) + received, handler.credited());
    }
}
