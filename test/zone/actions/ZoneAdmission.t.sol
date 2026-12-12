// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test } from "forge-std/Test.sol";
import { ZoneAdmission } from "../../../src/zone/actions/ZoneAdmission.sol";

contract ZoneAdmissionTest is Test {
    address private constant RECEIVER = address(1);
    address private constant PORTAL = address(2);
    ZoneAdmission private gate;

    function setUp() public {
        gate = new ZoneAdmission(address(this));
    }

    function test_zeroIssuer() public {
        vm.expectRevert(ZoneAdmission.InvalidAdmission.selector);
        new ZoneAdmission(address(0));
    }

    function test_onlyIssuerAndNoWildcards() public {
        vm.expectRevert(ZoneAdmission.InvalidAdmission.selector);
        gate.admit(address(0), PORTAL, 1, "a");
        vm.expectRevert(ZoneAdmission.InvalidAdmission.selector);
        gate.admit(RECEIVER, address(0), 1, "a");
        vm.expectRevert(ZoneAdmission.InvalidAdmission.selector);
        gate.admit(RECEIVER, PORTAL, 0, "a");
        vm.expectRevert(ZoneAdmission.InvalidAdmission.selector);
        gate.admit(RECEIVER, PORTAL, 1, 0);
        vm.expectRevert(ZoneAdmission.InvalidAdmission.selector);
        gate.revoke(RECEIVER, PORTAL, 1, 0);
        vm.prank(RECEIVER);
        vm.expectRevert(ZoneAdmission.NotIssuer.selector);
        gate.admit(RECEIVER, PORTAL, 1, "a");
        bytes32 id = gate.admit(RECEIVER, PORTAL, 1, "a");
        vm.prank(RECEIVER);
        vm.expectRevert(ZoneAdmission.NotIssuer.selector);
        gate.revoke(RECEIVER, PORTAL, 1, id);
        vm.expectRevert(ZoneAdmission.InvalidAdmission.selector);
        gate.admit(RECEIVER, PORTAL, 1, "b");
        assertEq(gate.active(RECEIVER, PORTAL, 1), id);
    }

    function testFuzz_reactivationNeverReusesApproval(uint64 org, bytes32 salt) public {
        vm.assume(org != 0 && salt != 0);
        bytes32 old = gate.admit(RECEIVER, PORTAL, org, salt);
        gate.revoke(RECEIVER, PORTAL, org, old);
        assertEq(gate.active(RECEIVER, PORTAL, org), 0);
        bytes32 fresh = gate.admit(RECEIVER, PORTAL, org, salt);
        assertNotEq(fresh, old);
        vm.expectRevert(ZoneAdmission.InvalidAdmission.selector);
        gate.revoke(RECEIVER, PORTAL, org, old);
        assertEq(gate.active(RECEIVER, PORTAL, org), fresh);
        assertEq(gate.active(RECEIVER, PORTAL, org ^ 1), 0);
        assertEq(gate.active(RECEIVER, address(3), org), 0);
        assertEq(gate.active(address(3), PORTAL, org), 0);
    }
}
