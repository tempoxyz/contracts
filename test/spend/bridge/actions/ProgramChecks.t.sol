// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ZoneMessenger } from "tempo-zones/tempo/ZoneMessenger.sol";

import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IActionAdmission } from "../../../../src/interfaces/zone/IZoneAction.sol";
import { BridgeAction } from "../../../../src/spend/providers/bridge/BridgeAction.sol";
import {
    IBridgeSpenderClone,
    IBridgeSpenderFactory
} from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { Spend } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpender.sol";
import { WithdrawalReceiver } from "../../../../src/zone/actions/WithdrawalReceiver.sol";
import { ActionFixture } from "./ActionFixture.sol";

/// @dev Pulls the right amount but pays the wrong party. The clone's success alone is insufficient.
contract WrongPayee {
    function publicCall(bytes calldata data) external {
        Spend memory s = abi.decode(data[4:], (Spend));
        require(ITIP20(s.token).transferFrom(msg.sender, address(0xbad), s.amount));
    }
}

contract ProgramChecksTest is ActionFixture {
    function build(bytes32 id, address to, address token, IEarnVault vault, IActionAdmission admission)
        external
        returns (BridgeAction)
    {
        BridgeAction.Program memory cfg = BridgeAction.Program(IBridgeSpenderFactory(address(bridgeFactory)), id, to);
        return new BridgeAction(cfg, token, vault, admission);
    }

    function test_aliasCloneOrNonspecificPayeeCannotBecomeAnAction() public {
        bytes32 aliasId = keccak256("alias");
        address[] memory targets = new address[](1);
        targets[0] = settlement;
        vm.prank(bridgeManager);
        bridgeFactory.createSpenderWithExistingContract(aliasId, targets, spender);

        IEarnVault none = IEarnVault(address(0));
        vm.expectRevert(BridgeAction.InvalidProgram.selector);
        this.build(aliasId, settlement, address(coin), none, gate);
        vm.expectRevert(BridgeAction.InvalidProgram.selector);
        this.build(SPENDER_ID, settlement, address(coin), none, IActionAdmission(address(0)));
        vm.expectRevert(WithdrawalReceiver.InvalidInput.selector);
        this.build(SPENDER_ID, settlement, address(venue), none, gate);
        // The issuer list is necessary but cannot override literal receiver checks.
        uint256 snapshot = vm.snapshotState();
        address next = address(this.build(SPENDER_ID, settlement, address(coin), none, gate));
        assertTrue(vm.revertToStateAndDelete(snapshot));
        vm.startPrank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, next, true);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, spender, true);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, address(portal), true);
        vm.stopPrank();
        vm.expectRevert(BridgeAction.InvalidProgram.selector);
        this.build(SPENDER_ID, next, address(coin), none, gate);
        vm.expectRevert(BridgeAction.InvalidProgram.selector);
        this.build(SPENDER_ID, spender, address(coin), none, gate);
        vm.expectRevert(BridgeAction.InvalidProgram.selector);
        this.build(SPENDER_ID, address(portal), address(coin), none, gate);
    }

    function test_unapprovedVaultAndInvalidAssetFailAtConstruction() public {
        IEarnVault v = IEarnVault(address(earnVault));
        vm.expectRevert(BridgeAction.InvalidFunding.selector);
        this.build(SPENDER_ID, settlement, address(usd), v, gate);
        vm.expectRevert(BridgeAction.InvalidFunding.selector);
        this.build(SPENDER_ID, settlement, address(coin), v, gate);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(v)));
        vm.expectRevert(BridgeAction.InvalidFunding.selector);
        this.build(SPENDER_ID, settlement, address(earnShare), v, gate);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(1), address(v)));
        vm.mockCall(address(v), abi.encodeCall(v.asset, ()), abi.encode(address(venue)));
        vm.expectRevert(BridgeAction.InvalidFunding.selector);
        this.build(SPENDER_ID, settlement, address(earnShare), v, gate);
    }

    function test_badEngineOrSelfReferentialVault() public {
        IEarnVault v = IEarnVault(address(earnVault));
        vm.mockCall(address(v), abi.encodeCall(v.asset, ()), abi.encode(address(earnShare)));
        vm.expectRevert(BridgeAction.InvalidFunding.selector);
        this.build(SPENDER_ID, settlement, address(earnShare), v, gate);
        vm.mockCall(address(v), abi.encodeCall(v.asset, ()), abi.encode(address(usd)));
        vm.mockCall(address(v), abi.encodeCall(v.engine, ()), abi.encode(settlement));
        vm.expectRevert(BridgeAction.InvalidFunding.selector);
        this.build(SPENDER_ID, settlement, address(earnShare), v, gate);
    }

    function test_excessiveQuoteNeverReachesClone() public {
        vm.expectCall(spender, abi.encodeWithSelector(IBridgeSpenderClone.publicCall.selector), uint64(0));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(shares), address(earnShare), AMOUNT, address(earnShare), ORG, _data(sharesId, PAY, 1));
    }

    function test_rejectsReroutedOrMissingImplementations() public {
        IEarnVault none = IEarnVault(address(0));
        vm.mockCall(
            address(bridgeFactory),
            abi.encodeCall(bridgeFactory.getSpenderAddress, (SPENDER_ID)),
            abi.encode(address(this))
        );
        vm.expectCall(spender, abi.encodeWithSelector(IBridgeSpenderClone.publicCall.selector), uint64(0));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        _pay();
        vm.mockCall(
            address(bridgeFactory), abi.encodeCall(bridgeFactory.getSpenderAddress, (SPENDER_ID)), abi.encode(spender)
        );
        vm.mockCall(address(bridgeFactory), abi.encodeCall(bridgeFactory.implementation, ()), abi.encode(address(0)));
        vm.expectRevert(BridgeAction.InvalidProgram.selector);
        this.build(SPENDER_ID, settlement, address(coin), none, gate);
    }

    function test_noRepricingIntoAnotherEngine() public {
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.engine, ()), abi.encode(address(this)));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(shares), address(earnShare), AMOUNT, address(earnShare), ORG, _data(sharesId, PAY, PAY));
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_wrongPayeeRevertsEvenWithExactPullAndUnchangedCloneBalance() public {
        vm.etch(spender, type(WrongPayee).runtimeCode);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        _pay();
        assertEq(coin.balanceOf(address(0xbad)), 0);
        assertEq(coin.allowance(address(stable), spender), 0);
    }

    function test_onlySharePathReceivesCloneChange() public view {
        (bool accepted,) =
            StdPrecompiles.TIP403_REGISTRY.validateReceivePolicy(address(earnShare), spender, address(shares));
        (bool denied,) = StdPrecompiles.TIP403_REGISTRY.validateReceivePolicy(address(coin), spender, address(stable));
        assertTrue(accepted);
        assertFalse(denied);
    }
}
