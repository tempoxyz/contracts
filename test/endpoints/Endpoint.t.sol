// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { ITIP403Registry } from "tempo-std/interfaces/ITIP403Registry.sol";
import { ZONE_MESSENGER_ADDRESS } from "../../src/interfaces/external/tempo/IZone.sol";
import { IZoneEndpoint, Instruction, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";
import { IExactInputMarket, TransportHarness } from "./TransportHarness.sol";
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
    uint256 public bonus;

    constructor() ZoneEndpoint(msg.sender) { }

    function setBonus(uint256 b) external {
        bonus = b;
    }

    function configure(Route calldata r) external onlyOperator returns (bytes32) {
        return _install(r, 0);
    }

    function terms(bytes32) external pure returns (bytes memory) { }

    function _configure(bytes32, Route calldata, bytes calldata) internal pure override {
        revert InvalidRoute();
    }

    function _clear(bytes32) internal override { }

    function _execute(Route memory r, uint128 amount, Instruction memory) internal override returns (uint256) {
        if (r.input != r.output) ITIP20Token(r.output).mint(address(this), amount);
        return amount + bonus;
    }
}

contract EndpointTest is EndpointFixture, IExactInputMarket {
    address private constant NOMINEE = address(0x4E0);

    function test_noResultCanLeaveTheInputBehind() public {
        IdleEndpoint idle = new IdleEndpoint();
        Route memory r = _route(first, address(usd), address(unit));
        unit.grantRole(ISSUER_ROLE, address(idle));
        Instruction memory ins = _instruction(idle.configure(r), 0);
        _rejected();
        _deliver(first, address(idle), address(usd), AMOUNT, ins);
        assertEq(usd.balanceOf(address(idle)), 0);
        assertEq(unit.balanceOf(address(first)), 0);
    }

    function test_aResultAboveUint128IsRefused() public {
        IdleEndpoint idle = new IdleEndpoint();
        bytes32 id = idle.configure(_route(first, address(usd), address(usd)));
        idle.setBonus(uint256(type(uint128).max) + 1 - AMOUNT);
        bytes memory data = _data(_instruction(id, 0));
        _expectReceiverError(address(idle), address(usd), AMOUNT, data, ZoneEndpoint.IncorrectAmount.selector);
    }

    function test_paymentWithoutADepositHashIsNotASettlement() public {
        first.setMissingHash();
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, _instruction(buy, 0));
        assertFalse(transport.isSettled(buy, REF));
        assertEq(usd.balanceOf(address(market)), 0);
    }

    function test_sourceAuthenticationPrecedesDecodingAndOrgLookup() public {
        vm.expectRevert(ZoneEndpoint.InvalidSource.selector);
        transport.onWithdrawalReceived(1, address(first), TAG, address(usd), AMOUNT, "");
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneEndpoint.InvalidSource.selector);
        transport.onWithdrawalReceived(2, address(first), TAG, address(usd), AMOUNT, "");
    }

    function test_marketIsPrepaidWithoutPullAuthorityOrReentry() public {
        bytes32 id = transport.registerMarket(_route(first, address(usd), address(unit)), this, 0);
        unit.mint(address(this), AMOUNT);
        uint256 before = usd.balanceOf(address(this));
        transport.transferOperator(NOMINEE);
        _deliver(first, address(transport), address(usd), AMOUNT, _instruction(id, 0));
        assertEq(usd.balanceOf(address(this)), before + AMOUNT);
        assertEq(first.net(), AMOUNT - FEE);
        assertEq(transport.route(buy).portal, address(first));
        assertLe(usd.allowance(address(transport), address(this)), 1);
        // Outside the callback the nominee can accept.
        assertEq(transport.pendingOperator(), NOMINEE);
        vm.prank(NOMINEE);
        transport.acceptOperator();
    }

    function test_earnInstructionsCarryNoPayment() public {
        Instruction memory ins = _instruction(entry, 1);
        _expectReceiverError(address(earn), address(usd), AMOUNT, _data(ins), ZoneEndpoint.InvalidInstruction.selector);
    }

    function test_marketMustReceiveTheFullTransferBeforeItCanFill() public {
        bytes memory payment = abi.encodeCall(ITIP20.transfer, (address(market), AMOUNT));
        bytes memory data = _data(_instruction(buy, 0));
        vm.mockCall(address(usd), payment, abi.encode(true));
        _expectReceiverError(address(transport), address(usd), AMOUNT, data, ZoneEndpoint.IncorrectAmount.selector);
        vm.mockCall(address(usd), payment, abi.encode(false));
        _expectReceiverError(address(transport), address(usd), AMOUNT, data, ZoneEndpoint.IncorrectAmount.selector);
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
        (bool ok, bytes memory reason) = address(transport).call(abi.encodeCall(transport.unregister, (buy)));
        require(!ok && bytes4(reason) == ZoneEndpoint.Unauthorized.selector);
        vm.prank(NOMINEE);
        (ok, reason) = address(transport).call(abi.encodeCall(transport.acceptOperator, ()));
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
        _deliver(first, address(transport), address(usd), AMOUNT, _instruction(id, 0));
        assertEq(first.net(), maximum - FEE);
    }

    function test_separatePortalAndDirectionSurviveUnregisteringADeposit() public {
        bytes32 other = _position(second, true, 0);
        _deliver(first, address(earn), address(usd), AMOUNT, _instruction(entry, 0));
        uint128 minted = first.net();
        assertGt(minted, 0);
        assertEq(first.recovery(), recovery);
        earn.unregister(entry);
        Instruction memory old = _instruction(entry, 0);
        old.ref = "stale";
        _expectReceiverError(address(earn), address(usd), AMOUNT, _data(old), ZoneEndpoint.InvalidRoute.selector);
        // The same terms restore the same ID, and a reference it used stays used.
        assertEq(_position(first, true, 0), entry);
        _expectReceiverError(
            address(earn), address(usd), AMOUNT, _data(_instruction(entry, 0)), ZoneEndpoint.AlreadySettled.selector
        );
        _deliver(first, address(earn), address(earnShare), minted, _instruction(exit, 0));
        assertGt(first.net(), 0);
        _deliver(second, address(earn), address(usd), AMOUNT, _instruction(other, 0));
        assertEq(second.net(), minted);
        assertEq(usd.balanceOf(address(earn)), 0);
        assertEq(earnShare.balanceOf(address(earn)), 0);
        assertLe(usd.allowance(address(earn), address(earnVault)), 1);
        assertLe(earnShare.allowance(address(earn), address(earnVault)), 1);
        assertLe(usd.allowance(address(earn), address(first)), 1);
        assertLe(earnShare.allowance(address(earn), address(second)), 1);
    }

    function test_authenticateMessengerPortalOrgAndToken() public {
        bytes memory data = _data(_instruction(buy, 0));
        vm.expectRevert(ZoneEndpoint.InvalidSource.selector);
        transport.onWithdrawalReceived(1, address(first), TAG, address(usd), AMOUNT, data);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneEndpoint.InvalidSource.selector);
        transport.onWithdrawalReceived(2, address(first), TAG, address(usd), AMOUNT, data);
        bytes4 source = ZoneEndpoint.InvalidSource.selector;
        bytes4 terms = ZoneEndpoint.InvalidRoute.selector;
        _expectReceiverError(second, ORG, address(transport), address(usd), AMOUNT, data, terms);
        _expectReceiverError(first, 0, address(transport), address(usd), AMOUNT, data, source);
        _expectReceiverError(first, ORG + 1, address(transport), address(usd), AMOUNT, data, source);
        _expectReceiverError(first, ORG, address(transport), address(earnShare), AMOUNT, data, terms);
        first.setIdentity(false);
        _expectReceiverError(first, ORG, address(transport), address(usd), AMOUNT, data, source);
        // The Messenger turns each refusal into a bounce.
        _rejected();
        first.relay(address(transport), address(usd), AMOUNT, ORG, TAG, data);
        assertEq(usd.balanceOf(address(market)), 0);
        assertFalse(transport.isSettled(buy, REF));
    }

    function test_registrationNeverRewritesAnIdAndUnregisterDeletesIt() public {
        Route memory active = transport.route(buy);
        Route memory next = transport.route(buy);
        next.recovery = stray;
        bytes32 replacement = transport.registerMarket(next, market, 0);
        assertNotEq(replacement, buy);
        assertEq(abi.encode(transport.route(buy)), abi.encode(active));
        assertEq(abi.encode(transport.route(replacement)), abi.encode(next));
        vm.expectEmit(address(transport));
        emit IZoneEndpoint.Unregistered(buy);
        transport.unregister(buy);
        assertEq(transport.route(buy).portal, address(0));
        assertEq(abi.encode(transport.route(replacement)), abi.encode(next));
        assertEq(transport.registerMarket(active, market, 0), buy);
        assertEq(abi.encode(transport.route(buy)), abi.encode(active));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.registerMarket(active, market, 0);
    }

    function test_operatorTransferIsTwoStep() public {
        address next = makeAddr("multisig");
        vm.prank(next);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.acceptOperator();
        vm.prank(next);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.transferOperator(next);
        vm.expectEmit(address(transport));
        emit IZoneEndpoint.PendingOperatorSet(next);
        transport.transferOperator(next);
        assertEq(transport.operator(), address(this));
        assertEq(transport.pendingOperator(), next);
        vm.prank(stray);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.acceptOperator();
        vm.expectEmit(address(transport));
        emit IZoneEndpoint.OperatorTransferred(address(this), next);
        vm.expectEmit(address(transport));
        emit IZoneEndpoint.PendingOperatorSet(address(0));
        vm.prank(next);
        transport.acceptOperator();
        assertEq(transport.operator(), next);
        assertEq(transport.pendingOperator(), address(0));
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.unregister(buy);
        vm.startPrank(next);
        transport.unregister(buy);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.transferOperator(address(0));
        transport.transferOperator(address(this));
        // Nominating itself cancels the transfer and leaves none pending.
        vm.expectEmit(address(transport));
        emit IZoneEndpoint.PendingOperatorSet(address(0));
        transport.transferOperator(next);
        vm.stopPrank();
        assertEq(transport.pendingOperator(), address(0));
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.acceptOperator();
    }

    function test_settlementNamesTheRouteAndDepositHash() public {
        Route memory r = _route(first, address(usd), address(unit));
        r.org = ORG + 1;
        bytes32 peer = transport.registerMarket(r, market, "peer");
        uint128 gross = AMOUNT / 10;
        bytes32 hash = keccak256(abi.encode(address(unit), gross, recovery));
        vm.expectEmit(address(transport));
        emit IZoneEndpoint.Settled(buy, REF, hash, AMOUNT, gross);
        _deliver(first, address(transport), address(usd), AMOUNT, _instruction(buy, 0));
        // The same reference on another route is a separate settlement, told apart by its ID.
        Instruction memory ins = _instruction(peer, 0);
        vm.expectEmit(address(transport));
        emit IZoneEndpoint.Settled(peer, REF, hash, AMOUNT, gross);
        first.relay(address(transport), address(usd), AMOUNT, ORG + 1, TAG, _data(ins));
    }

    function test_noZeroOrgOrUserControlledConfig() public {
        Route memory r = _route(first, address(usd), address(unit));
        r.org = 0;
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.registerMarket(r, market, "not a wildcard");
        vm.startPrank(stray);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.unregister(buy);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.registerMarket(r, market, "x");
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.transferOperator(stray);
        vm.stopPrank();
    }

    function test_zeroNetMinimumAndExpiredBounce() public {
        Instruction memory ins = _instruction(buy, 0);
        assertEq(_data(ins).length, 544);
        // Every callback returns to the Zone, so an instruction must name a positive net return.
        ins.minNet = 0;
        _expectReceiverError(
            address(transport), address(usd), AMOUNT, _data(ins), ZoneEndpoint.InvalidInstruction.selector
        );
        ins.minNet = 1;
        vm.warp(ins.expiry + 1);
        _expectReceiverError(
            address(transport), address(usd), AMOUNT, _data(ins), ZoneEndpoint.InvalidInstruction.selector
        );
    }

    function test_expiryIsInclusiveButTheReferenceAndInputCannotBeEmpty() public {
        Instruction memory ins = _instruction(buy, 0);
        _expectReceiverError(address(transport), address(usd), 0, _data(ins), ZoneEndpoint.InvalidInstruction.selector);
        ins.ref = 0;
        _expectReceiverError(
            address(transport), address(usd), AMOUNT, _data(ins), ZoneEndpoint.InvalidInstruction.selector
        );
        ins.ref = REF;
        ins.payment = PAYMENT;
        _expectReceiverError(
            address(transport), address(usd), AMOUNT, _data(ins), ZoneEndpoint.InvalidInstruction.selector
        );
        ins.payment = 0;
        vm.warp(ins.expiry);
        _deliver(first, address(transport), address(usd), 100e6, ins);
        assertEq(first.net(), 10e6 - FEE);
    }

    function test_wrongPortalOrTokenRejectedBeforeUsingAnyBalance() public {
        bytes memory data = _data(_instruction(buy, 0));
        _expectReceiverError(address(transport), address(earnShare), AMOUNT, data, ZoneEndpoint.InvalidRoute.selector);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.onWithdrawalReceived(2, address(second), TAG, address(usd), AMOUNT, data);
    }

    /// @dev A callback reads the asset and share stored at registration. Balances, not the vault's getters, decide.
    function test_vaultGettersAreNotReread() public {
        address v = address(earnVault);
        vm.mockCall(v, abi.encodeCall(earnVault.asset, ()), abi.encode(address(unit)));
        vm.mockCall(v, abi.encodeCall(earnVault.earnShare, ()), abi.encode(address(unit)));
        _deliver(first, address(earn), address(usd), AMOUNT, _instruction(entry, 0));
        assertTrue(earn.isSettled(entry, REF));
    }

    function test_rawTransferCannotFundASettlement() public {
        _mintUsd(address(transport), AMOUNT);
        vm.prank(address(first));
        assertTrue(usd.transfer(address(transport), AMOUNT));
        assertEq(usd.balanceOf(address(transport)), 0);
        assertEq(usd.balanceOf(address(market)), 0);
        assertFalse(transport.isSettled(buy, REF));
    }

    function test_usesActualNetNotGrossAndRestoresCustody() public {
        Instruction memory ins = _instruction(buy, 0);
        bytes4 reason = ZoneEndpoint.IncorrectAmount.selector;
        ins.minNet = AMOUNT / 10 - FEE + 1;
        _expectReceiverError(address(transport), address(usd), AMOUNT, _data(ins), reason);
        ins.minNet--;
        ins.feeCap = FEE - 1;
        _expectReceiverError(address(transport), address(usd), AMOUNT, _data(ins), reason);
        ins.feeCap = FEE;
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
        assertEq(first.net(), ins.minNet);
        assertEq(usd.balanceOf(address(market)), AMOUNT);
        assertEq(unit.balanceOf(address(first)), ins.minNet);
        assertLe(usd.allowance(address(transport), address(market)), 1);
        assertLe(unit.allowance(address(transport), address(first)), 1);
        assertEq(usd.balanceOf(address(transport)), 0);
        assertEq(unit.balanceOf(address(transport)), 0);
        _expectReceiverError(address(transport), address(usd), AMOUNT, _data(ins), ZoneEndpoint.AlreadySettled.selector);
    }

    /// @dev The policy opens while a product runs, so each outcome must leave it as the constructor did.
    function test_policyClosesAfterSuccessAndAfterABounce() public {
        address[3] memory endpoints = [address(transport), address(earn), address(cards)];
        bytes32[3] memory ids = [buy, entry, stable];
        _mintUsd(stray, 100e6);
        for (uint256 i; i < endpoints.length; ++i) {
            uint64 atRest = _senderPolicy(endpoints[i]);
            Instruction memory ins = _instruction(ids[i], endpoints[i] == address(cards) ? PAYMENT : 0);
            _assertClosed(endpoints[i], atRest);
            _deliver(first, endpoints[i], address(usd), AMOUNT, ins);
            _assertClosed(endpoints[i], atRest);
            // The policy is already open when this one fails: nothing can cover the minimum.
            ins.ref = "bounced";
            ins.minNet = AMOUNT;
            _rejected();
            _deliver(first, endpoints[i], address(usd), AMOUNT, ins);
            _assertClosed(endpoints[i], atRest);
        }
    }

    function _senderPolicy(address endpoint) private view returns (uint64 id) {
        bool set;
        (set, id,,,,) = StdPrecompiles.TIP403_REGISTRY.receivePolicy(endpoint);
        assertTrue(set);
    }

    function _assertClosed(address endpoint, uint64 atRest) private {
        ITIP403Registry registry = StdPrecompiles.TIP403_REGISTRY;
        assertEq(_senderPolicy(endpoint), atRest);
        assertTrue(registry.isAuthorized(atRest, ZONE_MESSENGER_ADDRESS));
        address[4] memory others = [stray, address(first), address(earnVault), spender];
        for (uint256 i; i < others.length; ++i) {
            assertFalse(registry.isAuthorized(atRest, others[i]));
            (bool open,) = registry.validateReceivePolicy(address(usd), others[i], endpoint);
            assertFalse(open);
        }
        (bool admitted,) = registry.validateReceivePolicy(address(usd), ZONE_MESSENGER_ADDRESS, endpoint);
        assertTrue(admitted);
        uint256 before = usd.balanceOf(endpoint);
        vm.prank(stray);
        usd.transfer(endpoint, 1e6);
        assertEq(usd.balanceOf(endpoint), before);
        assertEq(before, 0);
    }

    function testFuzz_earnRoundTrip(uint256 amount, uint256 yieldBps, uint256 feeBps) public {
        _checkRoundTrip(
            entry, exit, address(usd), bound(amount, 25_000, 100e6), bound(yieldBps, 0, 2_000), bound(feeBps, 0, 2_000)
        );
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
        _deliver(first, address(transport), address(usd), AMOUNT, _instruction(id, 0));
        assertEq(unit.balanceOf(address(transport)), 1e6);
        assertEq(usd.balanceOf(address(first)), beforeAmount);
        assertLe(usd.allowance(address(transport), address(venue_)), 1);
    }

    /// @dev Anyone seeds one unit of a TIP-20 the endpoint holds none of, once, and the endpoint stays closed.
    function test_seedLeavesOneUnitOnceAndKeepsTheEndpointClosed() public {
        _mintUsd(stray, 3);
        vm.startPrank(stray);
        usd.approve(address(earn), 3);
        earn.seed(address(usd));
        vm.expectRevert(ZoneEndpoint.InvalidSeed.selector);
        earn.seed(address(usd));
        vm.expectRevert(ZoneEndpoint.InvalidSeed.selector);
        earn.seed(address(earnVault));
        // A closed endpoint's receive policy diverts a direct transfer instead of crediting it.
        usd.transfer(address(earn), 1);
        vm.stopPrank();
        assertEq(usd.balanceOf(address(earn)), 1);
        (bool admitted,) = StdPrecompiles.TIP403_REGISTRY.validateReceivePolicy(address(usd), stray, address(earn));
        assertFalse(admitted);
    }

    function test_aSeedMustArrive() public {
        bytes memory payment = abi.encodeCall(ITIP20.transferFrom, (address(this), address(earn), 1));
        vm.mockCall(address(usd), payment, abi.encode(true));
        vm.expectRevert(ZoneEndpoint.InvalidSeed.selector);
        earn.seed(address(usd));
        vm.mockCall(address(usd), payment, abi.encode(false));
        vm.expectRevert(ZoneEndpoint.InvalidSeed.selector);
        earn.seed(address(usd));
    }

    /// @dev Seeded endpoints settle every flow as before, keep their seeds and leave one standing unit per spender.
    function test_seededEndpointsSettleAndKeepTheirSeeds() public {
        _seed(address(earn), usd);
        _seed(address(earn), earnShare);
        _seed(address(cards), usd);
        _deliver(first, address(earn), address(usd), AMOUNT, _instruction(entry, 0));
        uint128 minted = first.net();
        assertEq(first.credited(address(earnShare), address(this)), minted);
        _deliver(first, address(earn), address(earnShare), minted, _instruction(exit, 0));
        assertGt(first.credited(address(usd), address(this)), 0);
        uint256 paid = usd.balanceOf(settlement);
        _deliver(first, address(cards), address(usd), AMOUNT, _instruction(stable, PAYMENT));
        assertEq(usd.balanceOf(settlement), paid + PAYMENT);
        assertEq(usd.balanceOf(address(earn)), 1);
        assertEq(earnShare.balanceOf(address(earn)), 1);
        assertEq(usd.balanceOf(address(cards)), 1);
        assertEq(usd.allowance(address(earn), address(earnVault)), 1);
        assertEq(earnShare.allowance(address(earn), address(earnVault)), 1);
        assertEq(usd.allowance(address(cards), spender), 1);
    }

    function _seed(address endpoint, ITIP20Token token) private {
        if (token == earnShare) {
            vm.prank(address(second));
            require(token.transfer(address(this), 1));
        } else {
            token.mint(address(this), 1);
        }
        token.approve(endpoint, 1);
        IZoneEndpoint(endpoint).seed(address(token));
    }
}
