// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { Order, Route } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { Spend } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpender.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { EndpointFixture, PayWithRebate } from "./EndpointFixture.sol";

contract WrongDestination {
    function publicCall(bytes calldata data) external {
        Spend memory s = abi.decode(data[4:], (Spend));
        require(ITIP20(s.token).transferFrom(msg.sender, address(0xbad), s.amount));
    }
}

contract BridgeCardEndpointTest is EndpointFixture {
    function test_noUnknownProgramsOrUncheckedCardRoutes() public {
        Route memory r = _route(first, address(usd), address(usd));
        IEarnVault none = IEarnVault(address(0));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, SPENDER_ID, settlement, address(usd), none, 0);
        r.checker = checker;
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

    function test_confirmationBoundToActualTagAmountRouteAndCiphertext() public {
        Order memory o = _order(stable, PAYMENT);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        cards.confirm(stable, REF);
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, o);
        bytes32 digest = _confirm(o, AMOUNT);
        _rejected();
        first.relay(address(cards), address(usd), AMOUNT, ORG, "another withdrawal", abi.encode(o));
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT + 1, o);
        o.encrypted.tag = bytes16("other recipient");
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, o);
        o.encrypted.tag = 0;
        o.id = _program(first, false, "v2");
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, o);
        o.id = stable;
        assertTrue(cards.confirmed(stable, digest));
        _deliver(first, address(cards), address(usd), AMOUNT, o);
        assertFalse(cards.confirmed(stable, digest));
        assertEq(usd.balanceOf(settlement), PAYMENT);
        assertEq(first.net(), AMOUNT - PAYMENT - FEE);
        assertEq(usd.allowance(address(cards), spender), 0);
        assertEq(usd.allowance(address(cards), address(first)), 0);
    }

    function test_referenceStaysSpentAcrossPortalsVersionsAndFundingModes() public {
        Order memory o = _order(stable, PAYMENT);
        _confirm(o, AMOUNT);
        _deliver(first, address(cards), address(usd), AMOUNT, o);
        assertTrue(cards.settled(SPENDER_ID, REF));

        o.id = _program(second, true, "new version");
        _confirm(o, AMOUNT);
        _rejected();
        _deliver(second, address(cards), address(earnShare), AMOUNT, o);
        assertEq(usd.balanceOf(settlement), PAYMENT);
        o.ref = "another authorization";
        _confirm(o, AMOUNT);
        _deliver(second, address(cards), address(earnShare), AMOUNT, o);
        assertEq(usd.balanceOf(settlement), 2 * PAYMENT);
        assertEq(earnShare.allowance(address(cards), spender), 0);
        assertEq(earnShare.balanceOf(address(cards)), 0);
        assertEq(earnShare.balanceOf(spender), 0);
    }

    function test_revocationAppliesToQueuedPayments() public {
        Order memory o = _order(shares, PAYMENT);
        _confirm(o, AMOUNT);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, false);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, o);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, true);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, o);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(1), address(earnVault)));
        cards.disable(shares);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, o);
        vm.prank(checker);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        cards.confirm(shares, TAG);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_recheckHandlerAndDelegator() public {
        Order memory o = _order(stable, PAYMENT);
        vm.mockCall(address(bridgeFactory), abi.encodeCall(bridgeFactory.implementation, ()), abi.encode(address(this)));
        _cardError(o, AMOUNT, ZoneEndpoint.InvalidRoute.selector);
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
        _cardError(o, AMOUNT, ZoneEndpoint.InvalidRoute.selector);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_correctPaymentCannotMaskAnIncorrectDebit() public {
        Order memory o = _order(stable, PAYMENT);
        _confirm(o, AMOUNT);
        usd.grantRole(ISSUER_ROLE, spender);
        vm.etch(spender, type(PayWithRebate).runtimeCode);
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, o);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_cloneMustPayTheLiteralDestination() public {
        Order memory o = _order(stable, PAYMENT);
        _confirm(o, AMOUNT);
        vm.etch(spender, type(WrongDestination).runtimeCode);
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, o);
        assertEq(usd.balanceOf(address(0xbad)), 0);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_cannotOmitChangeForSharesOrAResidualStableBalance() public {
        Order memory o = _order(stable, PAYMENT);
        o.minNet = o.feeCap = 0;
        _cardError(o, AMOUNT, ZoneEndpoint.InvalidOrder.selector);
        o.id = shares;
        _cardError(o, AMOUNT, ZoneEndpoint.InvalidOrder.selector);
        o.id = stable;
        o.quote = AMOUNT;
        o.feeCap = 1;
        _cardError(o, AMOUNT, ZoneEndpoint.InvalidOrder.selector);
        o.feeCap = 0;
        vm.mockCall(address(first), abi.encodeCall(first.isAccessEnforced, ()), abi.encode(true));
        _cardError(o, AMOUNT, ZoneEndpoint.InvalidOrder.selector);
    }

    function test_cardReservesAndPaymentMustFitTheWithdrawal() public {
        Order memory o = _order(stable, PAYMENT);
        o.minNet = AMOUNT - FEE + 1;
        _cardError(o, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
        o.minNet--;
        _cardError(o, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
        // An empty budget must be rejected without asking a vault for a price.
        o.id = shares;
        vm.expectCall(address(earnVault), abi.encodeWithSelector(earnVault.previewWithdraw.selector), 0);
        _cardError(o, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
        o.id = stable;
        o.minNet = 1;
        o.quote = 0;
        _cardError(o, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
    }

    function _cardError(Order memory o, uint128 amount, bytes4 reason) private {
        _confirm(o, amount);
        address token = o.id == stable ? address(usd) : address(earnShare);
        _expectReceiverError(address(cards), token, amount, abi.encode(o), reason);
    }

    function test_signedCapCannotGrowWhenLiveReturnFeeDrops() public {
        uint128 cost = uint128(earnVault.previewWithdraw(PAYMENT));
        Order memory o = _order(shares, PAYMENT);
        o.minNet = AMOUNT - cost - FEE;
        o.feeCap = FEE + 1;
        _confirm(o, AMOUNT);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, o);
        assertEq(usd.balanceOf(settlement), 0);
        o.feeCap = FEE;
        _confirm(o, AMOUNT);
        _deliver(first, address(cards), address(earnShare), AMOUNT, o);
        assertEq(first.net(), o.minNet);
    }

    function test_badChangeOrShortPortalCreditRollsBackProgramAndReceipt() public {
        Order memory o = _order(stable, PAYMENT);
        uint128 tiny = PAYMENT + FEE + 1;
        _confirm(o, tiny);
        _rejected();
        _deliver(first, address(cards), address(usd), tiny, o);
        assertEq(usd.balanceOf(settlement), 0);
        uint256 beforeFunds = usd.balanceOf(address(first));
        first.setShortCredit();
        bytes32 digest = _confirm(o, AMOUNT);
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, o);
        assertFalse(cards.settled(SPENDER_ID, REF));
        assertTrue(cards.confirmed(stable, digest));
        assertEq(usd.balanceOf(address(first)), beforeFunds);
        assertEq(usd.balanceOf(settlement), 0);
        assertEq(usd.allowance(address(cards), spender), 0);
    }
}
