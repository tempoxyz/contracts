// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { Instruction, Route } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { Spend } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpender.sol";
import { BridgeCardEndpoint } from "../../../../src/spend/providers/bridge/BridgeCardEndpoint.sol";
import { IBridgeSpenderFactory } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { EndpointFixture, PayWithRebate } from "./EndpointFixture.sol";

contract WrongDestination {
    function publicCall(bytes calldata data) external {
        Spend memory s = abi.decode(data[4:], (Spend));
        require(ITIP20(s.token).transferFrom(msg.sender, address(0xbad), s.amount));
    }
}

/// @dev Pays the destination from its own issuance and keeps the endpoint's tokens.
contract PayFromStock {
    function publicCall(bytes calldata data) external {
        Spend memory s = abi.decode(data[4:], (Spend));
        require(ITIP20(s.token).transferFrom(msg.sender, address(this), s.amount));
        ITIP20Token(s.token).mint(s.destination, s.amount);
    }
}

contract BridgeCardEndpointTest is EndpointFixture {
    function test_cloneCannotKeepTheDebit() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        usd.grantRole(ISSUER_ROLE, spender);
        vm.etch(spender, type(PayFromStock).runtimeCode);
        _cardError(ins, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
    }

    function test_noUnknownProgramsOrUncheckedCardRoutes() public {
        Route memory r = _route(first, address(usd), address(usd));
        IEarnVault none = IEarnVault(address(0));
        BridgeCardEndpoint fresh = new BridgeCardEndpoint(address(this), IBridgeSpenderFactory(address(bridgeFactory)));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        fresh.registerProgram(r, SPENDER_ID, settlement, address(usd), none, 0);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, SPENDER_ID, recovery, address(usd), none, 0);
        bytes32 aliasId = keccak256("alias");
        address[] memory targets = new address[](1);
        targets[0] = settlement;
        vm.prank(bridgeManager);
        bridgeFactory.createSpenderWithExistingContract(aliasId, targets, spender);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, aliasId, settlement, address(usd), none, 0);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, SPENDER_ID, settlement, address(usd), IEarnVault(address(earnVault)), 0);
    }

    function test_signatureBoundToAmountRouteAndCiphertextAndUsedOnce() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        bytes memory signed = _signed(address(cards), ins, AMOUNT);
        _rejected();
        first.relay(address(cards), address(usd), AMOUNT + 1, ORG, TAG, signed);
        (, bytes memory signature) = abi.decode(signed, (Instruction, bytes));
        ins.encrypted.tag = bytes16("other recipient");
        _rejected();
        first.relay(address(cards), address(usd), AMOUNT, ORG, TAG, abi.encode(ins, signature));
        ins.encrypted.tag = 0;
        ins.route = _program(first, false, "v2");
        _rejected();
        first.relay(address(cards), address(usd), AMOUNT, ORG, TAG, abi.encode(ins, signature));
        ins.route = stable;
        // The instruction, not the withdrawal tag, is authorized. Its reference makes it single use.
        first.relay(address(cards), address(usd), AMOUNT, ORG, "any withdrawal", signed);
        _rejected();
        first.relay(address(cards), address(usd), AMOUNT, ORG, TAG, signed);
        assertEq(usd.balanceOf(settlement), PAYMENT);
        assertEq(first.net(), AMOUNT - PAYMENT - FEE);
        assertEq(usd.allowance(address(cards), spender), 0);
        assertEq(usd.allowance(address(cards), address(first)), 0);
    }

    function test_referenceStaysSpentAcrossPortalsVersionsAndFundingModes() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        _deliver(first, address(cards), address(usd), AMOUNT, ins);
        assertTrue(cards.isSettled(stable, REF));

        ins.route = _program(second, true, "new version");
        _rejected();
        _deliver(second, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(usd.balanceOf(settlement), PAYMENT);
        ins.ref = "another authorization";
        _deliver(second, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(usd.balanceOf(settlement), 2 * PAYMENT);
        assertEq(earnShare.allowance(address(cards), spender), 0);
        assertEq(earnShare.balanceOf(address(cards)), 0);
        assertEq(earnShare.balanceOf(spender), 0);
    }

    function test_revocationAppliesToQueuedPayments() public {
        Instruction memory ins = _instruction(shares, PAYMENT);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, false);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, true);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(1), address(earnVault)));
        cards.disable(shares);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_recheckHandlerAndDelegator() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        vm.mockCall(address(bridgeFactory), abi.encodeCall(bridgeFactory.implementation, ()), abi.encode(address(this)));
        _cardError(ins, AMOUNT, ZoneEndpoint.InvalidRoute.selector);
        vm.mockCall(
            address(bridgeFactory),
            abi.encodeCall(bridgeFactory.implementation, ()),
            abi.encode(cards.program(stable).delegator)
        );
        vm.mockCall(
            address(bridgeFactory),
            abi.encodeCall(bridgeFactory.getSpenderHandlerWithCheckedPermissions, ("TS", spender)),
            abi.encode(address(this))
        );
        _cardError(ins, AMOUNT, ZoneEndpoint.InvalidRoute.selector);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_correctPaymentCannotMaskAnIncorrectDebit() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        usd.grantRole(ISSUER_ROLE, spender);
        vm.etch(spender, type(PayWithRebate).runtimeCode);
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, ins);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_cloneMustPayTheLiteralDestination() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        vm.etch(spender, type(WrongDestination).runtimeCode);
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, ins);
        assertEq(usd.balanceOf(address(0xbad)), 0);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_everyPaymentReturnsChange() public {
        Instruction memory ins = _instruction(stable, AMOUNT);
        ins.minNet = ins.feeCap = 0;
        _cardError(ins, AMOUNT, ZoneEndpoint.InvalidInstruction.selector);
        ins.route = shares;
        _cardError(ins, AMOUNT, ZoneEndpoint.InvalidInstruction.selector);
    }

    function test_cardReservesAndPaymentMustFitTheWithdrawal() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        ins.minNet = AMOUNT - FEE + 1;
        _cardError(ins, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
        ins.minNet--;
        _cardError(ins, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
        // An empty budget must be rejected without asking a vault for a price.
        ins.route = shares;
        vm.expectCall(address(earnVault), abi.encodeWithSelector(earnVault.previewWithdraw.selector), 0);
        _cardError(ins, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
        ins.route = stable;
        ins.minNet = 1;
        ins.payment = 0;
        _cardError(ins, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
    }

    function _cardError(Instruction memory ins, uint128 amount, bytes4 reason) private {
        address token = ins.route == stable ? address(usd) : address(earnShare);
        _expectReceiverError(address(cards), token, amount, _signed(address(cards), ins, amount), reason);
    }

    function test_signedCapCannotGrowWhenLiveReturnFeeDrops() public {
        uint128 cost = uint128(earnVault.previewWithdraw(PAYMENT));
        Instruction memory ins = _instruction(shares, PAYMENT);
        ins.minNet = AMOUNT - cost - FEE;
        ins.feeCap = FEE + 1;
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(usd.balanceOf(settlement), 0);
        ins.feeCap = FEE;
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(first.net(), ins.minNet);
    }

    function test_badChangeOrShortPortalCreditRollsBackProgramAndReceipt() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        uint128 tiny = PAYMENT + FEE + 1;
        _rejected();
        _deliver(first, address(cards), address(usd), tiny, ins);
        assertEq(usd.balanceOf(settlement), 0);
        uint256 beforeFunds = usd.balanceOf(address(first));
        first.setShortCredit();
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, ins);
        assertFalse(cards.isSettled(stable, REF));
        assertEq(usd.balanceOf(address(first)), beforeFunds);
        assertEq(usd.balanceOf(settlement), 0);
        assertEq(usd.allowance(address(cards), spender), 0);
    }
}
