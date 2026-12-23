// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { IZoneEndpoint, Instruction } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { IOrgPortal, ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { IExactInputMarket } from "../../../zone/endpoints/TransportHarness.sol";
import { Delivery, EndpointFixture } from "./EndpointFixture.sol";

/// @dev TIP-1167 switch: the operator moves returns from the encrypted deposit to returnToZone, per Portal, once.
contract EndpointReturnsTest is EndpointFixture, IExactInputMarket {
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
