// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ISpenderHandler } from "bridge-spender/src/ISpenderHandler.sol";
import { IFactory } from "bridge-spender/src/lib/IFactory.sol";
import { Vm } from "forge-std/Vm.sol";
import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { CardTerms, IZoneEndpoint, Instruction, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { Spend } from "../../src/spend/providers/bridge/interfaces/IBridgeSpender.sol";
import { BridgeCardEndpoint } from "../../src/endpoints/BridgeCardEndpoint.sol";
import { SpenderTempoSpend } from "../../src/spend/providers/bridge/SpenderTempoSpend.sol";
import { IBridgeSpenderFactory } from "../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";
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

/// @dev Takes the quoted shares and pays the exact amount from its own issuance. Can also take one share more than
///      was approved, or leave a unit of the payment token with the payer.
contract PayFromShares {
    enum Fault {
        None,
        ExtraShare,
        CashLeft
    }

    Vm private constant _VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    Fault private immutable _fault;

    constructor(Fault fault) {
        _fault = fault;
    }

    function publicGetCall(bytes calldata) external pure returns (bytes memory) {
        return abi.encode(true);
    }

    function publicCall(bytes calldata data) external {
        Spend memory s = abi.decode(data[4:], (Spend));
        ITIP20 share = ITIP20(IEarnVault(s.vault).earnShare());
        require(share.transferFrom(msg.sender, address(0xbad), s.maxShares));
        ITIP20Token(s.token).mint(s.destination, s.amount);
        if (_fault == Fault.CashLeft) ITIP20Token(s.token).mint(msg.sender, 1);
        if (_fault == Fault.ExtraShare) {
            _VM.prank(msg.sender);
            require(share.transfer(address(0xbad), 1));
        }
    }
}

contract BridgeCardEndpointTest is EndpointFixture {
    function test_cloneCannotKeepTheDebit() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        usd.grantRole(ISSUER_ROLE, spender);
        vm.etch(spender, type(PayFromStock).runtimeCode);
        _cardError(ins, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
    }

    function test_sharePaymentCostsAtMostItsQuoteAndLeavesNoCash() public {
        Instruction memory ins = _instruction(shares, PAYMENT);
        uint256 cost = earnVault.previewWithdraw(PAYMENT);
        usd.grantRole(ISSUER_ROLE, spender);
        _etchShareClone(PayFromShares.Fault.ExtraShare);
        _cardError(ins, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
        _etchShareClone(PayFromShares.Fault.CashLeft);
        _cardError(ins, AMOUNT, ZoneEndpoint.IncorrectAmount.selector);
        _etchShareClone(PayFromShares.Fault.None);
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(first.net(), AMOUNT - cost - FEE);
        assertEq(usd.balanceOf(settlement), PAYMENT);
        _assertEmpty(address(cards));
    }

    function _etchShareClone(PayFromShares.Fault fault) private {
        vm.etch(spender, address(new PayFromShares(fault)).code);
    }

    function test_noUnknownProgramsOrUnauthorizedDestinations() public {
        Route memory r = _route(first, address(usd), address(usd));
        IEarnVault none = IEarnVault(address(0));
        IPropAMMVenue noPool = IPropAMMVenue(address(0));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(SPENDER_ID, recovery, address(none), address(noPool))));
        bytes32 aliasId = keccak256("alias");
        address[] memory targets = new address[](1);
        targets[0] = settlement;
        vm.prank(bridgeManager);
        bridgeFactory.createSpenderWithExistingContract(aliasId, targets, spender);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(aliasId, settlement, address(none), address(noPool))));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(SPENDER_ID, settlement, address(earnVault), address(noPool))));
        // Program zero would share its references with every unregistered route ID.
        vm.prank(bridgeManager);
        bridgeFactory.createSpender(bytes32(0), targets);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(bytes32(0), settlement, address(none), address(noPool))));
    }

    function test_noHandlerBuiltForAnotherFactory() public {
        // The fixture registered the unsalted route, which would be refused whatever the handler says.
        Route memory r = _salted(_route(first, address(usd), address(usd)), "v2");
        IEarnVault none = IEarnVault(address(0));
        IPropAMMVenue noPool = IPropAMMVenue(address(0));
        SpenderTempoSpend other = new SpenderTempoSpend(IFactory(makeAddr("other factory")));
        vm.prank(bridgeAdmin);
        bridgeFactory.setSpenderHandler(PREFIX_TEMPO_SPEND, ISpenderHandler(address(other)));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(SPENDER_ID, settlement, address(none), address(noPool))));
        // A handler without the getter is refused too.
        address noGetter = address(new PayFromStock());
        vm.prank(bridgeAdmin);
        bridgeFactory.setSpenderHandler(PREFIX_TEMPO_SPEND, ISpenderHandler(noGetter));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(SPENDER_ID, settlement, address(none), address(noPool))));
    }

    /// @dev The right factory counts only as a successful call's single, clean address word.
    function test_handlerMustReturnItsFactoryAsOneAddress() public {
        address handler = address(bridgeFactory.getSpenderHandlerWithCheckedPermissions(PREFIX_TEMPO_SPEND, spender));
        bytes memory query = abi.encodeWithSignature("FACTORY()");
        bytes memory valid = abi.encode(address(bridgeFactory));
        bytes[4] memory invalid = [
            bytes(""),
            abi.encodePacked(address(bridgeFactory)),
            bytes.concat(valid, bytes32(0)),
            abi.encode(uint256(uint160(address(bridgeFactory))) | 1 << 160)
        ];
        for (uint256 i; i < invalid.length; ++i) {
            vm.mockCall(handler, query, invalid[i]);
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            _program(first, false, "v2");
        }
        vm.mockCallRevert(handler, query, valid);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _program(first, false, "v2");
        vm.mockCall(handler, query, valid);
        assertNotEq(_program(first, false, "v2"), 0);
    }

    function test_theProgramCloneMustBeDeployed() public {
        bytes memory code = spender.code;
        vm.etch(spender, "");
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _program(first, false, "v2");
        vm.etch(spender, code);
        assertNotEq(_program(first, false, "v2"), 0);
    }

    function test_routeMustMatchTheInputAndTheReferenceIsUsedOnce() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        bytes memory data = _data(ins);
        // Another input token is another route's business.
        _expectReceiverError(address(cards), address(earnShare), AMOUNT, data, ZoneEndpoint.InvalidRoute.selector);
        // The instruction, not the withdrawal tag, identifies the payment. Its reference makes it single use.
        first.relay(address(cards), address(usd), AMOUNT, ORG, "any withdrawal", data);
        _expectReceiverError(address(cards), address(usd), AMOUNT, data, ZoneEndpoint.AlreadySettled.selector);
        assertEq(usd.balanceOf(settlement), PAYMENT);
        assertEq(first.net(), AMOUNT - PAYMENT - FEE);
        assertLe(usd.allowance(address(cards), spender), 1);
        assertLe(usd.allowance(address(cards), address(first)), 1);
    }

    function test_referenceStaysSpentAcrossPortalsRoutesAndFundingModes() public {
        Instruction memory ins = _instruction(stable, PAYMENT);
        _deliver(first, address(cards), address(usd), AMOUNT, ins);
        assertTrue(cards.isSettled(stable, REF));

        ins.route = _program(second, true, "another route");
        _expectReceiverError(
            second, ORG, address(cards), address(earnShare), AMOUNT, _data(ins), ZoneEndpoint.AlreadySettled.selector
        );
        assertEq(usd.balanceOf(settlement), PAYMENT);
        ins.ref = "another authorization";
        _deliver(second, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(usd.balanceOf(settlement), 2 * PAYMENT);
        assertLe(earnShare.allowance(address(cards), spender), 1);
        assertEq(earnShare.balanceOf(address(cards)), 0);
        assertEq(earnShare.balanceOf(spender), 0);
    }

    /// @dev References belong to the program. Only Settled says which route used one.
    function test_anotherOrgConsumesACardReference() public {
        Route memory r = _route(second, address(usd), address(usd));
        r.org = ORG + 1;
        bytes32 peer = cards.register(r, abi.encode(CardTerms(SPENDER_ID, settlement, address(0), address(0))));
        vm.recordLogs();
        second.relay(address(cards), address(usd), AMOUNT, ORG + 1, TAG, _data(_instruction(peer, 1)));

        Instruction memory ins = _instruction(stable, PAYMENT);
        _cardError(ins, AMOUNT, ZoneEndpoint.AlreadySettled.selector);
        _rejected();
        _deliver(first, address(cards), address(usd), AMOUNT, ins);
        assertTrue(cards.isSettled(peer, REF));
        assertTrue(cards.isSettled(stable, REF));
        assertEq(usd.balanceOf(settlement), 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 settled;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(cards) || logs[i].topics[0] != IZoneEndpoint.Settled.selector) continue;
            assertEq(logs[i].topics[1], peer);
            ++settled;
        }
        assertEq(settled, 1);

        ins.ref = "a fresh reference";
        _deliver(first, address(cards), address(usd), AMOUNT, ins);
        assertEq(usd.balanceOf(settlement), 1 + PAYMENT);
    }

    function test_revocationAppliesToQueuedPayments() public {
        Instruction memory ins = _instruction(shares, PAYMENT);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, false);
        _cardError(ins, AMOUNT, ZoneEndpoint.InvalidRoute.selector);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, true);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        _cardError(ins, AMOUNT, ZoneEndpoint.InvalidRoute.selector);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(1), address(earnVault)));
        cards.unregister(shares);
        _cardError(ins, AMOUNT, ZoneEndpoint.InvalidRoute.selector);
        assertEq(usd.balanceOf(settlement), 0);
    }

    function test_theProgramIdMustStillNameItsClone() public {
        assertEq(cards.cloneOf(SPENDER_ID), spender);
        assertEq(bridgeFactory.getSpenderAddress(SPENDER_ID), spender);
        vm.mockCall(
            address(bridgeFactory),
            abi.encodeCall(bridgeFactory.getSpenderAddress, (SPENDER_ID)),
            abi.encode(address(this))
        );
        _cardError(_instruction(stable, PAYMENT), AMOUNT, ZoneEndpoint.InvalidRoute.selector);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _program(first, false, "v2");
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
        _expectReceiverError(address(cards), token, amount, _data(ins), reason);
    }

    /// @dev Settles exactly when the payment and the reserve fit the input, the live fee fits its cap and the
    ///      change covers the Portal's fees. Everything not used comes back.
    function testFuzz_cardBudget(
        uint128 amount,
        uint128 payment,
        uint128 minNet,
        uint128 feeCap,
        uint128 fee,
        bool fromVault
    ) public {
        // A route sets no limit of its own. The Portal holds more than this of either token.
        amount = uint128(bound(amount, 1, 500e6));
        payment = uint128(bound(payment, 0, amount));
        minNet = uint128(bound(minNet, 0, amount));
        feeCap = uint128(bound(feeCap, 0, 50_000));
        fee = uint128(bound(fee, 0, 50_000));
        first.setFees(fee, 500);
        Instruction memory ins = _instruction(fromVault ? shares : stable, payment);
        ins.minNet = minNet;
        ins.feeCap = feeCap;
        uint256 used = payment == 0 || !fromVault ? payment : earnVault.previewWithdraw(payment);
        bool fits = payment != 0 && minNet != 0 && fee <= feeCap && amount >= used + minNet + feeCap
            && amount >= used + fee + 500;
        address token = fromVault ? address(earnShare) : address(usd);
        uint256 held = ITIP20(token).balanceOf(address(first));
        if (!fits) _rejected();
        _deliver(first, address(cards), token, amount, ins);
        assertEq(cards.isSettled(ins.route, REF), fits);
        assertEq(usd.balanceOf(settlement), fits ? payment : 0);
        assertEq(first.credited(token, address(this)), fits ? amount - used - fee : 0);
        assertEq(ITIP20(token).balanceOf(address(first)), fits ? held - used - fee : held);
        _assertEmpty(address(cards));
    }

    function test_capCannotGrowWhenLiveReturnFeeDrops() public {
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
        assertLe(usd.allowance(address(cards), spender), 1);
    }
}
