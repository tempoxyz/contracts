// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;
import { IFactory } from "bridge-spender/src/lib/IFactory.sol";
import { ISpenderHandler, SpenderStatus } from "bridge-spender/src/ISpenderHandler.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ZoneMessenger } from "tempo-zones/tempo/ZoneMessenger.sol";
import { SpenderTempoSpend } from "../../../../src/spend/providers/bridge/SpenderTempoSpend.sol";
import { WithdrawalReceiver } from "../../../../src/zone/actions/WithdrawalReceiver.sol";
import { ActionPortal } from "./ActionPortal.sol";
import { ZONE_MESSENGER_ADDRESS } from "tempo-zones/interfaces/IZone.sol";
import { ActionFixture } from "./ActionFixture.sol";
import { IZoneAction } from "../../../../src/interfaces/zone/IZoneAction.sol";

contract ActionsTest is ActionFixture {
    function test_stableAndSharesUseDifferentTokensAndPayThroughClone() public {
        vm.expectEmit(true, true, true, true, spender);
        emit SpenderTempoSpend.TempoSpendExecuted(REF, address(stable), settlement, address(coin), PAY, PAY, 0, 0);
        _pay();
        assertEq(coin.balanceOf(settlement), PAY);
        assertEq(portal.net(), AMOUNT - PAY - FEE);
        assertEq(coin.balanceOf(address(stable)), 0);
        assertEq(coin.allowance(address(stable), spender), 0);
        assertEq(coin.allowance(address(stable), address(portal)), 0);
        uint256 cost = earnVault.previewWithdraw(PAY);
        assertNotEq(cost, PAY);
        uint256 before = earnShare.balanceOf(address(portal));
        vm.expectEmit(true, true, true, true, spender);
        emit SpenderTempoSpend.TempoSpendExecuted(REF, address(shares), settlement, address(usd), PAY, 0, PAY, cost);
        portal.relay(address(shares), address(earnShare), AMOUNT, address(earnShare), ORG, _data(sharesId, PAY, PAY));
        assertEq(usd.balanceOf(settlement), PAY);
        assertEq(portal.net(), AMOUNT - cost - FEE);
        assertEq(earnShare.balanceOf(address(portal)), before - cost - FEE);
        assertEq(earnShare.balanceOf(address(shares)), 0);
        assertEq(earnShare.balanceOf(spender), 0);
        assertEq(earnShare.allowance(address(shares), address(portal)), 0);
        assertEq(earnShare.allowance(address(shares), spender), 0);
        assertEq(earnShare.allowance(spender, address(earnVault)), type(uint256).max);
    }

    function test_depositRedeemPreservesDonationsAndExitIsIndependent() public {
        _mintUsd(address(this), 21e6);
        usd.approve(address(earnVault), 21e6);
        earnVault.deposit(21e6, address(entry), 1);
        uint256 donation = earnShare.balanceOf(address(entry));
        uint256 before = earnShare.balanceOf(address(portal));
        portal.relay(address(entry), address(usd), AMOUNT, address(earnShare), ORG, _data(entryId, AMOUNT, 1));
        uint128 credit = portal.net();
        assertEq(earnShare.balanceOf(address(portal)), before + credit);
        assertEq(earnShare.balanceOf(address(entry)), donation);
        assertEq(usd.allowance(address(entry), address(earnVault)), 0);
        gate.revoke(address(entry), address(portal), ORG, entryId);
        portal.relay(address(exit), address(earnShare), credit, address(usd), 0, _data(0, 1, 1));
        assertGt(portal.net(), PAY);
        assertEq(earnShare.balanceOf(address(portal)), before);
        assertEq(earnShare.allowance(address(exit), address(earnVault)), 0);
        assertEq(earnShare.balanceOf(address(entry)), donation);
        assertTrue(earnVault.isAccountingAligned());
    }

    function test_rejectsOrdinaryEvenWhenExactAndBothModesOpen() public {
        bytes memory data = _data(stableId, PAY, PAY);
        portal.configure(false, true, ActionPortal.Fault.None);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), PAY, address(0), ORG, data);
        portal.configure(true, false, ActionPortal.Fault.None);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), PAY, address(0), ORG, data);
        assertEq(coin.balanceOf(settlement), 0);
        portal.configure(false, false, ActionPortal.Fault.None);
        portal.relay(address(stable), address(coin), PAY, address(0), ORG, data);
        assertEq(coin.balanceOf(settlement), PAY);
        assertEq(portal.head(), 0);
    }

    function test_scopeIsReceiverPortalAndNonzeroOrgNotJustOrgNumber() public {
        ActionPortal other = _portal(2);
        coin.mint(address(other), 4 * AMOUNT);
        bytes32 second = gate.admit(address(stable), address(other), ORG, "b");
        bytes memory data = _data(stableId, PAY, PAY);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        other.relay(address(stable), address(coin), AMOUNT, address(coin), ORG, data);
        other.relay(address(stable), address(coin), AMOUNT, address(coin), ORG, _data(second, PAY, PAY));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), AMOUNT, address(coin), 0, data);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), AMOUNT, address(coin), ORG + 1, data);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), AMOUNT, address(coin), ORG, _data(entryId, PAY, PAY));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), AMOUNT, address(coin), ORG + 1, _data(0, PAY, PAY));
        gate.revoke(address(stable), address(portal), ORG, stableId);
        bytes32 next = gate.admit(address(stable), address(portal), ORG, "b");
        _rejectPayment(data);
        stableId = next;
        _pay();
        assertEq(coin.balanceOf(settlement), 2 * PAY);
        assertEq(portal.nonce(), 1);
        assertEq(other.nonce(), 1);
    }

    function _rejectPayment(bytes memory data) private {
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), AMOUNT, address(coin), ORG, data);
    }

    function test_untrustedAndMisdirectedCallsCannotConsumeDonations() public {
        bytes memory data = _data(stableId, PAY, PAY);
        vm.expectRevert(WithdrawalReceiver.InvalidSource.selector);
        stable.onWithdrawalReceived(1, address(portal), 0, address(coin), AMOUNT, data);
        vm.startPrank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(WithdrawalReceiver.InvalidSource.selector);
        stable.onWithdrawalReceived(1, address(this), 0, address(coin), AMOUNT, data);
        vm.expectRevert(WithdrawalReceiver.InvalidSource.selector);
        stable.onWithdrawalReceived(1, address(0), 0, address(coin), AMOUNT, data);
        vm.expectRevert(WithdrawalReceiver.InvalidInput.selector);
        stable.onWithdrawalReceived(1, address(portal), 0, address(usd), AMOUNT, data);
        vm.expectRevert(WithdrawalReceiver.InvalidInput.selector);
        stable.onWithdrawalReceived(1, address(portal), 0, address(coin), 0, data);
        vm.stopPrank();

        (bool raw,) =
            StdPrecompiles.TIP403_REGISTRY.validateReceivePolicy(address(coin), address(portal), address(stable));
        (bool callback,) =
            StdPrecompiles.TIP403_REGISTRY.validateReceivePolicy(address(coin), ZONE_MESSENGER_ADDRESS, address(stable));
        (bool wrongToken,) =
            StdPrecompiles.TIP403_REGISTRY.validateReceivePolicy(address(usd), ZONE_MESSENGER_ADDRESS, address(stable));
        assertFalse(raw);
        assertTrue(callback);
        assertFalse(wrongToken);
    }

    function test_rejectsBadEncodingExpiredOrAmbiguousTerms() public {
        bytes memory valid = _data(stableId, PAY, PAY);
        _rejectPayment("");
        _rejectPayment(abi.encodePacked(valid, bytes1(0)));
        _rejectPayment(_data(stableId, 0, 0));
        _rejectPayment(_data(stableId, PAY, 0));
        _rejectPayment(_data(stableId, PAY, PAY + 1));
        _rejectPayment(_data(stableId, AMOUNT + 1, AMOUNT + 1));
        _rejectPayment(abi.encode(stableId, block.timestamp, FEE, bytes32(0), PAY, PAY));
        _rejectPayment(abi.encode(stableId, block.timestamp, FEE, REF, type(uint256).max, PAY));
        _rejectPayment(abi.encode(stableId, block.timestamp, uint256(1) << 128, REF, PAY, PAY));
        _rejectPayment(abi.encode(stableId, block.timestamp, FEE - 1, REF, PAY, PAY));
        vm.warp(block.timestamp + 60);
        portal.relay(address(stable), address(coin), AMOUNT, address(coin), ORG, valid);
        vm.warp(block.timestamp + 1);
        _rejectPayment(valid);
        assertEq(coin.balanceOf(settlement), PAY);
    }

    function test_currentProgramControlsAndPinnedCodePath() public {
        bytes memory data = _data(stableId, PAY, PAY);
        vm.prank(bridgePauser);
        bridgeFactory.pause();
        _rejectPayment(data);
        vm.startPrank(bridgeGovernor);
        bridgeFactory.unpause();
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, false);
        vm.stopPrank();
        _rejectPayment(data);
        vm.startPrank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, true);
        bridgeFactory.updateSpenderHandlerStatus("TS", SpenderStatus.Disabled);
        vm.stopPrank();
        _rejectPayment(data);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderHandlerStatus("TS", SpenderStatus.Gated);
        _rejectPayment(data);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderHandlerAllowlist("TS", SPENDER_ID, true);
        _pay();
        ISpenderHandler replacement = ISpenderHandler(address(new SpenderTempoSpend(IFactory(address(bridgeFactory)))));
        vm.prank(bridgeAdmin);
        bridgeFactory.setSpenderHandler("TS", replacement);
        _rejectPayment(data);
        ISpenderHandler original = ISpenderHandler(stable.handler());
        vm.prank(bridgeAdmin);
        bridgeFactory.setSpenderHandler("TS", original);
        _pay();
        vm.prank(bridgeAdmin);
        bridgeFactory.initializeV2();
        _rejectPayment(data);
        assertEq(coin.balanceOf(settlement), 2 * PAY);
    }

    function test_shareCapAndGovernanceCannotSpillIntoStable() public {
        uint128 cost = uint128(earnVault.previewWithdraw(PAY));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(
            address(shares), address(earnShare), AMOUNT, address(earnShare), ORG, _data(sharesId, PAY, cost - 1)
        );
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(shares), address(earnShare), AMOUNT, address(earnShare), ORG, _data(sharesId, PAY, AMOUNT));
        portal.relay(address(shares), address(earnShare), AMOUNT, address(earnShare), ORG, _data(sharesId, PAY, cost));
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        assertEq(earnShare.allowance(spender, address(earnVault)), 0);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(shares), address(earnShare), AMOUNT, address(earnShare), ORG, _data(sharesId, PAY, PAY));
        _pay();
        assertEq(coin.balanceOf(settlement), PAY);
        assertEq(usd.balanceOf(settlement), PAY);
    }

    function test_failureAfterPullRestoresPaymentAndVaultAndNextActionWorks() public {
        uint256 supply = earnShare.totalSupply();
        uint256 backing = earnVault.engineShares();
        uint256 before = earnShare.balanceOf(address(portal));
        portal.configure(false, false, ActionPortal.Fault.AfterPull);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(shares), address(earnShare), AMOUNT, address(earnShare), ORG, _data(sharesId, PAY, PAY));
        assertEq(usd.balanceOf(settlement), 0);
        assertEq(earnShare.totalSupply(), supply);
        assertEq(earnVault.engineShares(), backing);
        assertEq(earnShare.balanceOf(address(portal)), before);
        assertEq(earnShare.allowance(address(shares), spender), 0);
        assertEq(portal.head(), 0);
        portal.configure(false, false, ActionPortal.Fault.None);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), AMOUNT, address(earnShare), ORG, _data(stableId, PAY, PAY));
        _pay();
        assertEq(portal.nonce(), 1);
        assertEq(coin.balanceOf(settlement), PAY);
    }

    function test_minimumIsAfterFeeAndRawShareDonationsCannotCoverIt() public {
        _mintUsd(address(this), AMOUNT);
        usd.approve(address(earnVault), AMOUNT);
        uint128 minted = uint128(earnVault.deposit(AMOUNT, address(entry), 1));
        uint128 min = minted - FEE;
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(entry), address(usd), AMOUNT, address(earnShare), ORG, _data(entryId, AMOUNT, min + 1));
        portal.relay(address(entry), address(usd), AMOUNT, address(earnShare), ORG, _data(entryId, AMOUNT, min));
        assertEq(portal.net(), min);
        assertEq(earnShare.balanceOf(address(entry)), minted);
    }

    function test_changeBoundaryAndReceipt() public {
        uint128 reserve = portal.calculateBouncebackFee();
        uint128 gross = reserve + FEE;
        bytes memory data = _data(stableId, PAY, PAY);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), PAY + gross - 1, address(coin), ORG, data);
        bytes32 hash = keccak256(abi.encode(address(coin), uint64(1), reserve, bytes32(0)));
        vm.expectEmit(true, true, true, true, address(stable));
        emit IZoneAction.ActionSettled(
            address(portal), REF, address(coin), PAY + gross, PAY, address(coin), gross, FEE, hash
        );
        portal.relay(address(stable), address(coin), PAY + gross, address(coin), ORG, data);
        assertEq(portal.head(), hash);

        vm.mockCall(address(portal), abi.encodeCall(portal.calculateBouncebackFee, ()), abi.encode(uint128(0)));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(stable), address(coin), PAY + FEE, address(coin), ORG, data);
    }

    function test_changeRequiresQueueEvidenceAndFullEscrow() public {
        bytes memory data = _data(stableId, PAY, PAY);
        portal.configure(false, false, ActionPortal.Fault.MissingHash);
        _rejectPayment(data);
        portal.configure(false, false, ActionPortal.Fault.ShortCredit);
        _rejectPayment(data);
        assertEq(coin.balanceOf(settlement), 0);
        assertEq(portal.head(), 0);
        assertEq(portal.nonce(), 0);
    }

    function testFuzz_changeUsesOnlyThisWithdrawal(uint128 raw, uint128 pad) public {
        uint128 pay = uint128(bound(raw, 1, 100e6));
        uint128 change = uint128(bound(pad, 0, 2 * FEE));
        bytes memory data = _data(stableId, pay, pay);
        if (change == 0) {
            portal.relay(address(stable), address(coin), pay, address(0), ORG, data);
            assertEq(coin.balanceOf(settlement), pay);
            assertEq(portal.head(), 0);
        } else if (change < FEE + portal.calculateBouncebackFee()) {
            vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
            portal.relay(address(stable), address(coin), pay + change, address(coin), ORG, data);
            assertEq(coin.balanceOf(settlement), 0);
        } else {
            portal.relay(address(stable), address(coin), pay + change, address(coin), ORG, data);
            assertEq(portal.net(), change - FEE);
            assertEq(coin.balanceOf(settlement), pay);
        }
    }
}
