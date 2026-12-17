// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { ZONE_MESSENGER_ADDRESS } from "../../../../src/interfaces/external/tempo/IZone.sol";
import { Order, Route } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { IExactInputMarket } from "../../../zone/endpoints/TransportHarness.sol";
import { EndpointFixture } from "./EndpointFixture.sol";

/// @dev The return value and the output actually transferred can disagree in either direction.
contract BadFill is IExactInputMarket {
    uint128 private immutable _reported;
    uint128 private immutable _paid;

    constructor(uint128 reported, uint128 paid) {
        _reported = reported;
        _paid = paid;
    }

    function exactInputPrepaid(address, address output, uint128, uint128, bytes32) external returns (uint128) {
        require(ITIP20(output).transfer(msg.sender, _paid));
        return _reported;
    }
}

/// @dev A new integration that returns a result but forgets to use the withdrawal.
contract IdleEndpoint is ZoneEndpoint {
    constructor() ZoneEndpoint(msg.sender) { }

    function configure(Route calldata r, address extra) external onlyOperator returns (bytes32) {
        return _install(r, extra, 0, 0);
    }

    function _execute(Route memory r, uint128 amount, Order memory) internal override returns (uint256) {
        if (r.input != r.output) ITIP20Token(r.output).mint(address(this), amount);
        return amount;
    }

    function _record(Route memory, uint128, Order memory, uint256, bytes32) internal override { }
}

contract EndpointTest is EndpointFixture, IExactInputMarket {
    function test_noResultCanLeaveTheInputBehind() public {
        IdleEndpoint idle = new IdleEndpoint();
        Route memory r = _route(first, address(usd), address(unit));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        idle.configure(r, checker);
        unit.grantRole(ISSUER_ROLE, address(idle));
        Order memory o = _order(idle.configure(r, address(0)), 0);
        _rejected();
        _deliver(first, address(idle), address(usd), AMOUNT, o);
        assertEq(usd.balanceOf(address(idle)), 0);
        assertEq(unit.balanceOf(address(first)), 0);
        r.output = r.input;
        o.id = idle.configure(r, address(0));
        o.minNet = o.feeCap = 0;
        _expectReceiverError(address(idle), address(usd), AMOUNT, abi.encode(o), ZoneEndpoint.IncorrectAmount.selector);
    }

    function test_paymentWithoutADepositHashIsNotASettlement() public {
        first.setMissingHash();
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, _order(buy, 0));
        assertFalse(transport.settled(buy, REF));
        assertEq(usd.balanceOf(address(market)), 0);
    }

    function test_sourceAuthenticationPrecedesDecodingAndOrgLookup() public {
        vm.expectRevert(ZoneEndpoint.InvalidSource.selector);
        transport.onWithdrawalReceived(1, address(first), TAG, address(usd), AMOUNT, "");
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneEndpoint.InvalidSource.selector);
        transport.onWithdrawalReceived(2, address(first), TAG, address(usd), AMOUNT, "");
    }

    function test_callbackSizeLimitIsInclusiveAndIndependentOfPortalDecoding() public {
        Order memory o = _order(stable, PAYMENT);
        o.encrypted.ciphertext = new bytes(544);
        assertEq(abi.encode(o).length, 1024);
        _expectReceiverError(address(cards), address(usd), AMOUNT, abi.encode(o), ZoneEndpoint.NotConfirmed.selector);
        o.encrypted.ciphertext = new bytes(545);
        _expectReceiverError(address(cards), address(usd), AMOUNT, abi.encode(o), ZoneEndpoint.InvalidOrder.selector);
    }

    function test_marketIsPrepaidWithoutPullAuthorityOrReentry() public {
        bytes32 id = transport.registerMarket(_route(first, address(usd), address(unit)), this, 0);
        unit.mint(address(this), AMOUNT);
        uint256 before = usd.balanceOf(address(this));
        _deliver(first, address(transport), address(usd), AMOUNT, _order(id, 0));
        assertEq(usd.balanceOf(address(this)), before + AMOUNT);
        assertEq(first.net(), AMOUNT - FEE);
        assertFalse(transport.disabled(buy));
        assertEq(usd.allowance(address(transport), address(this)), 0);
    }

    function test_aVaultMustConsumeItsEntireAllowance() public {
        // The vault delivers the right amount, but the token still reports spending authority.
        vm.mockCall(
            address(usd), abi.encodeCall(ITIP20.allowance, (address(earn), address(earnVault))), abi.encode(uint256(1))
        );
        _expectReceiverError(
            address(earn),
            address(usd),
            AMOUNT,
            abi.encode(_order(entry, AMOUNT)),
            ZoneEndpoint.UnexpectedAllowance.selector
        );
        assertFalse(earn.settled(entry, REF));
    }

    function test_marketMustReceiveTheFullTransferBeforeItCanFill() public {
        bytes memory payment = abi.encodeCall(ITIP20.transfer, (address(market), AMOUNT));
        vm.mockCall(address(usd), payment, abi.encode(true));
        _expectReceiverError(
            address(transport), address(usd), AMOUNT, abi.encode(_order(buy, 0)), ZoneEndpoint.IncorrectAmount.selector
        );
        vm.mockCall(address(usd), payment, abi.encode(false));
        _expectReceiverError(
            address(transport), address(usd), AMOUNT, abi.encode(_order(buy, 0)), ZoneEndpoint.IncorrectAmount.selector
        );
    }

    function test_inventoryOnlyFillsForThePayingEndpoint() public {
        vm.expectRevert();
        market.exactInputPrepaid(address(usd), address(unit), AMOUNT, 0, REF);
    }

    function exactInputPrepaid(address input, address output, uint128 amount, uint128, bytes32)
        external
        returns (uint128)
    {
        require(ITIP20(input).allowance(msg.sender, address(this)) == 0);
        (bool pulled,) = input.call(abi.encodeCall(ITIP20.transferFrom, (msg.sender, address(second), amount)));
        require(!pulled);
        // The configured operator is also the venue in this test.
        (bool ok, bytes memory reason) = address(transport).call(abi.encodeCall(transport.disable, (buy)));
        require(!ok && bytes4(reason) == ZoneEndpoint.Unauthorized.selector);
        (ok, reason) = address(transport)
            .call(abi.encodeCall(transport.onWithdrawalReceived, (1, address(first), TAG, address(usd), AMOUNT, "")));
        require(!ok && bytes4(reason) == ZoneEndpoint.Unauthorized.selector);
        require(ITIP20(output).transfer(msg.sender, amount));
        return amount;
    }

    function test_fullWidthOutputFitsThePortal() public {
        ITIP20Token other = _createToken("Whole", "ALL");
        uint128 maximum = type(uint128).max;
        BadFill fill = new BadFill(maximum, maximum);
        other.mint(address(fill), maximum);
        bytes32 id = transport.registerMarket(_route(first, address(usd), address(other)), fill, 0);
        _deliver(first, address(transport), address(usd), AMOUNT, _order(id, 0));
        assertEq(first.net(), maximum - FEE);
    }

    function test_separatePortalAndDirectionSurviveDepositRetirement() public {
        bytes32 other = _position(second, true, 0);
        _deliver(first, address(earn), address(usd), AMOUNT, _order(entry, AMOUNT));
        uint128 minted = first.net();
        assertGt(minted, 0);
        assertEq(first.recovery(), recovery);
        earn.disable(entry);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _position(first, true, 0);
        assertNotEq(_position(first, true, "v2"), entry);
        Order memory old = _order(entry, AMOUNT);
        old.ref = "stale";
        _rejected();
        _deliver(first, address(earn), address(usd), AMOUNT, old);
        _deliver(first, address(earn), address(earnShare), minted, _order(exit, 1));
        assertGt(first.net(), 0);
        _deliver(second, address(earn), address(usd), AMOUNT, _order(other, AMOUNT));
        assertEq(second.net(), minted);
        assertEq(usd.balanceOf(address(earn)), 0);
        assertEq(earnShare.balanceOf(address(earn)), 0);
        assertEq(usd.allowance(address(earn), address(earnVault)), 0);
        assertEq(earnShare.allowance(address(earn), address(earnVault)), 0);
        assertEq(usd.allowance(address(earn), address(first)), 0);
        assertEq(earnShare.allowance(address(earn), address(second)), 0);
    }

    function test_authenticateMessengerPortalOrgAndToken() public {
        bytes memory data = abi.encode(_order(buy, 0));
        vm.expectRevert(ZoneEndpoint.InvalidSource.selector);
        transport.onWithdrawalReceived(1, address(first), TAG, address(usd), AMOUNT, data);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneEndpoint.InvalidSource.selector);
        transport.onWithdrawalReceived(2, address(first), TAG, address(usd), AMOUNT, data);
        _rejected();
        second.relay(address(transport), address(usd), AMOUNT, ORG, TAG, data);
        _rejected();
        first.relay(address(transport), address(usd), AMOUNT, 0, TAG, data);
        _rejected();
        first.relay(address(transport), address(usd), AMOUNT, ORG + 1, TAG, data);
        _rejected();
        first.relay(address(transport), address(earnShare), AMOUNT, ORG, TAG, data);
        first.setIdentity(false);
        _rejected();
        first.relay(address(transport), address(usd), AMOUNT, ORG, TAG, data);
        assertEq(usd.balanceOf(address(market)), 0);
        assertFalse(transport.settled(buy, REF));
    }

    function test_registrationOnlyAppendsAndRetirementIsPermanent() public {
        Route memory active = transport.route(buy);
        Route memory next = transport.route(buy);
        next.maxInput = AMOUNT;
        next.recovery = checker;
        bytes32 replacement = transport.registerMarket(next, market, 0);
        assertNotEq(replacement, buy);
        assertEq(abi.encode(transport.route(buy)), abi.encode(active));
        assertEq(abi.encode(transport.route(replacement)), abi.encode(next));
        transport.disable(buy);
        assertTrue(transport.disabled(buy));
        assertFalse(transport.disabled(replacement));
        assertEq(abi.encode(transport.route(buy)), abi.encode(active));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.registerMarket(active, market, 0);
    }

    function test_returnTrustIsSharedOnlyWithinTheSamePortalAndToken() public {
        Route memory r = _route(first, address(usd), address(unit));
        r.org = ORG + 1;
        bytes32 peer = transport.registerMarket(r, market, "peer");
        r.checker = checker;
        vm.expectRevert(ZoneEndpoint.IncompatibleReturns.selector);
        transport.registerMarket(r, market, "checked");
        r.portal = address(second);
        bytes32 checked = transport.registerMarket(r, market, "second");
        transport.disable(checked);
        r.portal = address(first);
        transport.disable(buy);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.disable(buy);
        vm.expectRevert(ZoneEndpoint.IncompatibleReturns.selector);
        transport.registerMarket(r, market, "checked");
        transport.disable(peer);
        vm.expectRevert(ZoneEndpoint.IncompatibleReturns.selector);
        transport.registerMarket(r, market, "checked");
        r.checker = address(0);
        transport.registerMarket(r, market, "open");
        r.portal = address(second);
        r.checker = address(this);
        vm.expectRevert(ZoneEndpoint.IncompatibleReturns.selector);
        transport.registerMarket(r, market, "another");
        r.checker = address(0);
        vm.expectRevert(ZoneEndpoint.IncompatibleReturns.selector);
        transport.registerMarket(r, market, "open");
    }

    function test_noZeroOrgOrUserControlledConfig() public {
        Route memory r = _route(first, address(usd), address(unit));
        r.org = 0;
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.registerMarket(r, market, "not a wildcard");
        vm.startPrank(checker);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.disable(buy);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.registerMarket(r, market, "x");
        vm.stopPrank();
    }

    function test_noncanonicalExpiredOversizeAndOverCapBounce() public {
        Order memory o = _order(buy, 0);
        bytes memory data = abi.encode(o);
        assertEq(data.length, 544);
        _rejected();
        first.relay(address(transport), address(usd), AMOUNT, ORG, TAG, bytes.concat(data, hex"01"));
        _rejected();
        first.relay(address(transport), address(usd), AMOUNT, ORG, TAG, bytes.concat(data, new bytes(481)));
        _rejected();
        _deliver(first, address(transport), address(usd), 101e6, o);
        vm.warp(o.expiry + 1);
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, o);
    }

    function test_maxInputAndExpiryAreInclusiveButTheReferenceAndInputCannotBeEmpty() public {
        Order memory o = _order(buy, 0);
        _expectReceiverError(address(transport), address(usd), 0, abi.encode(o), ZoneEndpoint.InvalidOrder.selector);
        o.ref = 0;
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, o);
        o.ref = REF;
        o.quote = PAYMENT;
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, o);
        o.quote = 0;
        vm.warp(o.expiry);
        _deliver(first, address(transport), address(usd), 100e6, o);
        assertEq(first.net(), 10e6 - FEE);
    }

    function test_wrongPortalOrTokenRejectedBeforeUsingAnyBalance() public {
        bytes memory data = abi.encode(_order(buy, 0));
        _expectReceiverError(address(transport), address(earnShare), AMOUNT, data, ZoneEndpoint.InvalidRoute.selector);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.onWithdrawalReceived(2, address(second), TAG, address(usd), AMOUNT, data);
    }

    function test_replacementEngineAssetAndShareStopPendingOrders() public {
        bytes memory data = abi.encode(_order(entry, 1));
        address v = address(earnVault);
        vm.mockCall(v, abi.encodeCall(earnVault.engine, ()), abi.encode(address(this)));
        _expectReceiverError(address(earn), address(usd), AMOUNT, data, ZoneEndpoint.InvalidRoute.selector);
        vm.mockCall(v, abi.encodeCall(earnVault.engine, ()), abi.encode(address(engine)));
        vm.mockCall(v, abi.encodeCall(earnVault.asset, ()), abi.encode(address(unit)));
        _expectReceiverError(address(earn), address(usd), AMOUNT, data, ZoneEndpoint.InvalidRoute.selector);
        vm.mockCall(v, abi.encodeCall(earnVault.asset, ()), abi.encode(address(usd)));
        vm.mockCall(v, abi.encodeCall(earnVault.earnShare, ()), abi.encode(address(unit)));
        _expectReceiverError(address(earn), address(usd), AMOUNT, data, ZoneEndpoint.InvalidRoute.selector);
    }

    function test_rawTransferCannotFundASettlement() public {
        _mintUsd(address(transport), AMOUNT);
        vm.prank(address(first));
        assertTrue(usd.transfer(address(transport), AMOUNT));
        assertEq(usd.balanceOf(address(transport)), 0);
        assertEq(usd.balanceOf(address(market)), 0);
        assertFalse(transport.settled(buy, REF));
    }

    function test_usesActualNetNotGrossAndRestoresCustody() public {
        Order memory o = _order(buy, 0);
        o.minNet = AMOUNT / 10 - FEE + 1;
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, o);
        o.minNet--;
        o.feeCap = FEE - 1;
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, o);
        o.feeCap = FEE;
        _deliver(first, address(transport), address(usd), AMOUNT, o);
        assertEq(first.net(), o.minNet);
        assertEq(usd.balanceOf(address(market)), AMOUNT);
        assertEq(unit.balanceOf(address(first)), o.minNet);
        assertEq(usd.allowance(address(transport), address(market)), 0);
        assertEq(unit.allowance(address(transport), address(first)), 0);
        assertEq(usd.balanceOf(address(transport)), 0);
        assertEq(unit.balanceOf(address(transport)), 0);
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, o);
    }

    function testFuzz_wrongOutputCannotUseDonations(uint64 reported, uint64 paid) public {
        vm.assume(reported != paid);
        BadFill venue_ = new BadFill(reported, paid);
        unit.mint(address(venue_), uint256(paid) + 1);
        bytes32 id = transport.registerMarket(_route(first, address(usd), address(unit)), venue_, 0);
        vm.prank(address(market));
        unit.transfer(ZONE_MESSENGER_ADDRESS, 1e6);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        unit.transfer(address(transport), 1e6);
        uint256 beforeAmount = usd.balanceOf(address(first));
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, _order(id, 0));
        assertEq(unit.balanceOf(address(transport)), 1e6);
        assertEq(usd.balanceOf(address(first)), beforeAmount);
        assertEq(usd.allowance(address(transport), address(venue_)), 0);
    }
}
