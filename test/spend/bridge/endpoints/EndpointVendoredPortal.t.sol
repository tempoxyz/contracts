// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { BridgeCardEndpoint } from "../../../../src/spend/providers/bridge/BridgeCardEndpoint.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { Funding, PullOutcome } from "../harness/SpendRail.sol";
import { EndpointRail } from "../rails/EndpointRail.sol";

/// @dev The card endpoint behind the vendored Portal, Messenger and queue, with withdrawals signed by a card key.
///      This Portal predates returnToZone.
contract EndpointVendoredPortalTest is EndpointRail {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address private _changeTo;

    function setUp() public {
        _deployTempo();
        _railSetUp();
        _railEnroll(alice, 1000e6);
        _railEnroll(bob, 1000e6);
        _changeTo = alice;
    }

    function _funding() internal pure override returns (Funding) {
        return Funding.Stablecoin;
    }

    function _closedLoop() internal pure override returns (bool) {
        return true;
    }

    /// @dev The key encrypts the return for whichever account it likes.
    function _callback(address, uint256 amount, bytes32 actionId, uint256 maxShares)
        internal
        override
        returns (bytes memory)
    {
        return super._callback(_changeTo, amount, actionId, maxShares);
    }

    function test_returnsCannotBeActivatedOnAPortalWithoutReturnToZone() public {
        BridgeCardEndpoint endpoint = BridgeCardEndpoint(gateway);
        vm.expectRevert(ZoneEndpoint.ReturnsUnavailable.selector);
        endpoint.activateReturns(address(portal));
        assertFalse(endpoint.returnsActive(address(portal)));
        // Change keeps arriving as an encrypted deposit.
        uint256 before = _zoneBalance(address(usd), alice);
        assertEq(uint8(_railPull(alice, 40e6, "after the refused switch")), uint8(PullOutcome.Settled));
        uint256 withdrawalFee = zoneOutbox.calculateWithdrawalFee(CALLBACK_GAS);
        assertEq(_zoneBalance(address(usd), alice), before - 40e6 - portal.calculateDepositFee() - withdrawalFee);
    }

    /// @dev A key with only card scopes pays one unit and moves the rest of the input to another account. The Portal
    ///      accepts any recipient, and the endpoint cannot read it.
    function test_aCardKeyCanSendChangeToAnotherAccountBeforeReturnsAreActive() public {
        uint256 input = 500e6;
        uint256 aliceBefore = _zoneBalance(address(usd), alice);
        uint256 bobBefore = _zoneBalance(address(usd), bob);
        uint256 paidBefore = usd.balanceOf(settlement);
        _changeTo = bob;
        PullOutcome outcome = _requestPrivateSpend(alice, address(usd), input, _callback(alice, 1, "redirected", 0));
        assertEq(uint8(outcome), uint8(PullOutcome.Settled));
        assertEq(usd.balanceOf(settlement), paidBefore + 1);
        assertEq(_zoneBalance(address(usd), bob), bobBefore + input - 1 - portal.calculateDepositFee());
        assertEq(
            _zoneBalance(address(usd), alice), aliceBefore - input - zoneOutbox.calculateWithdrawalFee(CALLBACK_GAS)
        );
    }
}
