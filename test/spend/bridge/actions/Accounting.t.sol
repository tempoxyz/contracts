// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { ZoneMessenger } from "tempo-zones/tempo/ZoneMessenger.sol";
import { IActionAdmission } from "../../../../src/interfaces/zone/IZoneAction.sol";
import { ZoneAction } from "../../../../src/zone/actions/ZoneAction.sol";
import { ActionFixture } from "./ActionFixture.sol";

/// @dev An independent app that reports an output but does no work.
contract NoEffect is ZoneAction {
    constructor(address input) ZoneAction(input, input, IActionAdmission(address(0)), address(0), new address[](0)) { }

    function _execute(uint128, bytes32, bytes calldata args) internal pure override returns (uint256, uint128) {
        return (abi.decode(args, (uint128)), 0);
    }
}

contract AccountingTest is ActionFixture {
    function test_noOpOrMissingEffectCannotSettle() public {
        NoEffect app = new NoEffect(address(coin));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(app), address(coin), AMOUNT, address(coin), 0, _data(0, AMOUNT, 0));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(app), address(coin), AMOUNT, address(coin), 0, _data(0, PAY, 0));
        assertEq(portal.nonce(), 0);
    }

    function test_reportedResidualApprovalPreventsSettlement() public {
        vm.mockCall(address(coin), abi.encodeCall(ITIP20.allowance, (address(stable), spender)), abi.encode(uint256(1)));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        _pay();
        assertEq(coin.balanceOf(settlement), 0);
    }
}
