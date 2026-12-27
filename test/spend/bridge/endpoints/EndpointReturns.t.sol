// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { IZoneEndpoint, Instruction } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { IOrgPortal, ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { IExactInputMarket } from "../../../zone/endpoints/TransportHarness.sol";
import { DirectPoolFixture } from "./DirectPoolFixture.sol";
import { Delivery } from "./EndpointFixture.sol";

/// @dev TIP-1167 switch: the operator moves returns from the encrypted deposit to returnToZone, per Portal, once.
contract EndpointReturnsTest is DirectPoolFixture, IExactInputMarket {
    address internal holder = makeAddr("holder");
    address internal other = makeAddr("another account");

    /// @dev One unit pays the card, and the rest goes to the account in the ciphertext. Only the switch stops it.
    function test_theSignerPicksWhoGetsTheChangeUntilReturnsAreActive() public {
        Instruction memory ins = _instruction(stable, 1);
        ins.encrypted.ciphertext = _sealedTo(other);
        _withdraw(holder, address(cards), address(usd), AMOUNT, ins);
        uint256 change = AMOUNT - 1 - FEE;
        assertEq(usd.balanceOf(settlement), 1);
        assertEq(first.credited(address(usd), other), change);
        assertEq(first.credited(address(usd), holder), 0);

        first.setSupportsReturns();
        cards.activateReturns(address(first));
        ins.ref = "after activation";
        _withdraw(holder, address(cards), address(usd), AMOUNT, ins);
        assertEq(usd.balanceOf(settlement), 2);
        assertEq(first.credited(address(usd), other), change);
        assertEq(first.credited(address(usd), holder), change);
    }

    function test_everyFlowReturnsToTheSenderOnceActive() public {
        IPropAMMVenue pool = _directPool();
        bytes32[2] memory converted = [_convertedPosition(pool, true, 0), _convertedPosition(pool, false, 0)];
        bytes32 convertedCard = _convertedProgram(pool, 0);
        first.setSupportsReturns();
        earn.activateReturns(address(first));
        cards.activateReturns(address(first));
        address share = address(earnShare);

        _withdraw(holder, address(earn), address(usd), AMOUNT, _elsewhere(entry, 0));
        uint256 minted = first.credited(share, holder);
        assertGt(minted, 0);
        _withdraw(holder, address(earn), address(unit), AMOUNT, _elsewhere(converted[0], 0));
        assertEq(first.credited(share, holder), 2 * minted);

        uint256 assets = earnVault.previewRedeem(minted);
        _withdraw(holder, address(earn), share, uint128(minted), _elsewhere(exit, 0));
        assertEq(first.credited(address(usd), holder), assets - FEE);
        _withdraw(holder, address(earn), share, uint128(minted), _elsewhere(converted[1], 0));
        assertEq(first.credited(address(unit), holder), assets - FEE);

        _withdraw(holder, address(cards), address(usd), AMOUNT, _elsewhere(stable, PAYMENT));
        assertEq(first.credited(address(usd), holder), assets - FEE + AMOUNT - PAYMENT - FEE);
        uint256 change = AMOUNT - earnVault.previewWithdraw(PAYMENT) - FEE;
        Instruction memory ins = _elsewhere(shares, PAYMENT);
        ins.ref = "from shares";
        _withdraw(holder, address(cards), share, AMOUNT, ins);
        assertEq(first.credited(share, holder), 2 * minted + change);
        ins = _elsewhere(convertedCard, PAYMENT);
        ins.ref = "converted";
        _withdraw(holder, address(cards), share, AMOUNT, ins);
        assertEq(first.credited(share, holder), 2 * minted + 2 * change);

        assertEq(usd.balanceOf(settlement), 2 * PAYMENT);
        assertEq(unit.balanceOf(settlement), PAYMENT);
        assertEq(first.credited(address(usd), other), 0);
        assertEq(first.credited(address(unit), other), 0);
        assertEq(first.credited(share, other), 0);
        assertEq(first.recovery(), address(0));
        _assertEmpty(address(earn));
        _assertEmpty(address(cards));
    }

    /// @dev Both kinds of return leave room for the bounce fee, which minNet and feeCap do not include.
    function test_changeBelowThePortalsFeesBouncesBeforeAndAfterActivation() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        uint128 smallest = PAYMENT + FEE + first.calculateBouncebackFee();
        for (uint256 i; i < 2; ++i) {
            ins.ref = bytes32(i + 1);
            _expectReceiverError(
                address(cards), address(usd), smallest - 1, _data(ins), Delivery.DepositTooSmall.selector
            );
            _deliver(first, address(cards), address(usd), smallest, ins);
            assertEq(first.net(), first.calculateBouncebackFee());
            if (i == 0) {
                first.setSupportsReturns();
                cards.activateReturns(address(first));
            }
        }
        assertTrue(first.returned());
        assertEq(usd.balanceOf(settlement), 2 * PAYMENT);
    }

    /// @dev The Outbox rule covers new requests only, which is why activation waits for older ones to drain.
    function test_anUndrainedWithdrawalReturnsToTheFallbackItNamed() public {
        vm.prank(holder);
        uint64 undrained = first.request(other);
        first.setSupportsReturns();
        cards.activateReturns(address(first));
        vm.prank(holder);
        vm.expectRevert(Delivery.InvalidFallbackRecipient.selector);
        first.request(other);

        Instruction memory ins = _instruction(stable, PAYMENT);
        ins.encrypted.ciphertext = _sealedTo(holder);
        first.deliver(undrained, address(cards), address(usd), AMOUNT, ORG, TAG, _data(ins));
        assertEq(first.credited(address(usd), other), AMOUNT - PAYMENT - FEE);
        assertEq(first.credited(address(usd), holder), 0);
    }

    function _withdraw(address from, address endpoint, address token, uint128 amount, Instruction memory ins) private {
        vm.prank(from);
        first.relay(endpoint, token, amount, ORG, TAG, _data(ins));
    }

    function _elsewhere(bytes32 id, uint128 payment) private view returns (Instruction memory ins) {
        ins = _instruction(id, payment);
        ins.encrypted.ciphertext = _sealedTo(other);
    }

    function test_returnsStayEncryptedUntilThePortalHasReturnToZone() public {
        vm.expectRevert(ZoneEndpoint.ReturnsUnavailable.selector);
        earn.activateReturns(address(first));
        assertFalse(earn.returnsActive(address(first)));
        _deliver(first, address(earn), address(usd), AMOUNT, _instruction(entry, 0));
        assertFalse(first.returned());
        assertEq(first.recovery(), recovery);
    }

    function test_operatorActivatesAPortalOnceAndOnlyThatPortal() public {
        first.setSupportsReturns();
        second.setSupportsReturns();
        vm.prank(stray);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        earn.activateReturns(address(first));
        vm.expectEmit(address(earn));
        emit IZoneEndpoint.ReturnsActivated(address(first));
        earn.activateReturns(address(first));
        assertTrue(earn.returnsActive(address(first)));
        assertFalse(earn.returnsActive(address(second)));
        assertFalse(cards.returnsActive(address(first)));
        vm.expectRevert(ZoneEndpoint.ReturnsUnavailable.selector);
        earn.activateReturns(address(first));
    }

    function test_activeReturnsCreditTheSenderAndIgnoreTheCiphertext() public {
        first.setSupportsReturns();
        earn.activateReturns(address(first));
        Instruction memory ins = _instruction(entry, 0);
        ins.encrypted.ciphertext = "";
        _deliver(first, address(earn), address(usd), AMOUNT, ins);
        assertTrue(first.returned());
        assertEq(first.recovery(), address(0));
        assertGt(first.net(), 0);
        assertTrue(earn.isSettled(entry, REF));
        assertEq(earnShare.balanceOf(address(earn)), 0);
        assertEq(earnShare.allowance(address(earn), address(first)), 0);
    }

    function test_cardChangeUsesTheActivatedPortal() public {
        first.setSupportsReturns();
        cards.activateReturns(address(first));
        _deliver(first, address(cards), address(usd), AMOUNT, _instruction(stable, PAYMENT));
        assertTrue(first.returned());
        assertEq(usd.balanceOf(settlement), PAYMENT);
        assertEq(first.net(), AMOUNT - PAYMENT - FEE);
        assertEq(usd.allowance(address(cards), address(first)), 0);
    }

    function test_onlyARegisteredPortalWithTheExactErrorActivates() public {
        vm.expectRevert(ZoneEndpoint.ReturnsUnavailable.selector);
        earn.activateReturns(address(this));

        bytes memory probe = abi.encodeCall(IOrgPortal.returnToZone, (address(0), 0));
        vm.mockCallRevert(address(first), probe, abi.encodeWithSelector(ZoneEndpoint.Unauthorized.selector));
        vm.expectRevert(ZoneEndpoint.ReturnsUnavailable.selector);
        earn.activateReturns(address(first));

        vm.mockCallRevert(address(first), probe, abi.encodePacked(IOrgPortal.NoActiveCallback.selector, uint256(1)));
        vm.expectRevert(ZoneEndpoint.ReturnsUnavailable.selector);
        earn.activateReturns(address(first));

        vm.mockCall(address(first), probe, abi.encode(bytes32(uint256(1))));
        vm.expectRevert(ZoneEndpoint.ReturnsUnavailable.selector);
        earn.activateReturns(address(first));
        assertFalse(earn.returnsActive(address(first)));
    }

    function test_noActivationFromInsideACallback() public {
        first.setSupportsReturns();
        bytes32 id = transport.registerMarket(_route(first, address(usd), address(unit)), this, 0);
        unit.mint(address(this), AMOUNT);
        _deliver(first, address(transport), address(usd), AMOUNT, _instruction(id, 0));
        assertFalse(transport.returnsActive(address(first)));
        assertFalse(first.returned());
    }

    function exactInputPrepaid(address, address output, uint128 amount, uint128, bytes32) external returns (uint128) {
        (bool ok, bytes memory reason) =
            address(transport).call(abi.encodeCall(transport.activateReturns, (address(first))));
        require(!ok && bytes4(reason) == ZoneEndpoint.Unauthorized.selector);
        require(ITIP20(output).transfer(msg.sender, amount));
        return amount;
    }
}
