// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { ZONE_MESSENGER_ADDRESS } from "../../../../src/interfaces/external/tempo/IZone.sol";
import { IERC1271 } from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { IZoneEndpoint, Instruction, Route } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { IExactInputMarket, TransportHarness } from "../../../zone/endpoints/TransportHarness.sol";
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

/// @dev A rotatable signer set behind one stable checker address.
contract SignerSet is IERC1271 {
    address private immutable _owner;
    mapping(address signer => bool) public allowed;

    constructor(address owner) {
        _owner = owner;
    }

    function allow(address signer, bool on) external {
        require(msg.sender == _owner);
        allowed[signer] = on;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        (address signer, ECDSA.RecoverError error,) = ECDSA.tryRecover(hash, signature);
        return error == ECDSA.RecoverError.NoError && allowed[signer] ? IERC1271.isValidSignature.selector : bytes4(0);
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
        return _install(r, 0, 0);
    }

    function _execute(Route memory r, uint128 amount, Instruction memory) internal override returns (uint256) {
        if (r.input != r.output) ITIP20Token(r.output).mint(address(this), amount);
        return amount + bonus;
    }
}

contract EndpointTest is EndpointFixture, IExactInputMarket {
    function test_noResultCanLeaveTheInputBehind() public {
        IdleEndpoint idle = new IdleEndpoint();
        _checkPaths(address(idle));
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
        _checkPaths(address(idle));
        bytes32 id = idle.configure(_route(first, address(usd), address(usd)));
        idle.setBonus(uint256(type(uint128).max) + 1 - AMOUNT);
        bytes memory data = _signed(address(idle), _instruction(id, 0), AMOUNT);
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
        _deliver(first, address(transport), address(usd), AMOUNT, _instruction(id, 0));
        assertEq(usd.balanceOf(address(this)), before + AMOUNT);
        assertEq(first.net(), AMOUNT - FEE);
        assertFalse(transport.disabled(buy));
        assertEq(usd.allowance(address(transport), address(this)), 0);
    }

    function test_earnInstructionsCarryNoPayment() public {
        Instruction memory ins = _instruction(entry, 1);
        _expectReceiverError(
            address(earn),
            address(usd),
            AMOUNT,
            _signed(address(earn), ins, AMOUNT),
            ZoneEndpoint.InvalidInstruction.selector
        );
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
            _signed(address(earn), _instruction(entry, 0), AMOUNT),
            ZoneEndpoint.UnexpectedAllowance.selector
        );
        assertFalse(earn.isSettled(entry, REF));
    }

    function test_marketMustReceiveTheFullTransferBeforeItCanFill() public {
        bytes memory payment = abi.encodeCall(ITIP20.transfer, (address(market), AMOUNT));
        bytes memory data = _signed(address(transport), _instruction(buy, 0), AMOUNT);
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
        transport.setChecker(address(first), address(other), checker);
        bytes32 id = transport.registerMarket(_route(first, address(usd), address(other)), fill, 0);
        _deliver(first, address(transport), address(usd), AMOUNT, _instruction(id, 0));
        assertEq(first.net(), maximum - FEE);
    }

    function test_separatePortalAndDirectionSurviveDepositRetirement() public {
        bytes32 other = _position(second, true, 0);
        _deliver(first, address(earn), address(usd), AMOUNT, _instruction(entry, 0));
        uint128 minted = first.net();
        assertGt(minted, 0);
        assertEq(first.recovery(), recovery);
        earn.disable(entry);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _position(first, true, 0);
        assertNotEq(_position(first, true, "v2"), entry);
        Instruction memory old = _instruction(entry, 0);
        old.ref = "stale";
        _rejected();
        _deliver(first, address(earn), address(usd), AMOUNT, old);
        _deliver(first, address(earn), address(earnShare), minted, _instruction(exit, 0));
        assertGt(first.net(), 0);
        _deliver(second, address(earn), address(usd), AMOUNT, _instruction(other, 0));
        assertEq(second.net(), minted);
        assertEq(usd.balanceOf(address(earn)), 0);
        assertEq(earnShare.balanceOf(address(earn)), 0);
        assertEq(usd.allowance(address(earn), address(earnVault)), 0);
        assertEq(earnShare.allowance(address(earn), address(earnVault)), 0);
        assertEq(usd.allowance(address(earn), address(first)), 0);
        assertEq(earnShare.allowance(address(earn), address(second)), 0);
    }

    function test_authenticateMessengerPortalOrgAndToken() public {
        bytes memory data = _signed(address(transport), _instruction(buy, 0), AMOUNT);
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
        assertFalse(transport.isSettled(buy, REF));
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

    function test_everyReturnPathNeedsAChecker() public {
        TransportHarness fresh = new TransportHarness(address(this));
        Route memory r = _route(first, address(usd), address(unit));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        fresh.registerMarket(r, market, 0);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        fresh.setChecker(address(first), address(unit), address(0));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        fresh.setChecker(address(this), address(unit), checker);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        fresh.setChecker(address(first), address(this), checker);
        // The input path is irrelevant. Only the token returned to this Portal needs a signer.
        fresh.setChecker(address(first), address(usd), checker);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        fresh.registerMarket(r, market, 0);
        fresh.setChecker(address(second), address(unit), checker);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        fresh.registerMarket(r, market, 0);
        fresh.setChecker(address(first), address(unit), checker);
        assertEq(fresh.route(fresh.registerMarket(r, market, 0)).portal, address(first));
    }

    function test_instructionDigestIsTheSpecifiedHash() public view {
        Instruction memory ins = _instruction(buy, 0);
        assertEq(
            transport.instructionDigest(ins, AMOUNT),
            keccak256(abi.encode(block.chainid, address(transport), AMOUNT, ins))
        );
    }

    function test_unsignedForeignOrStaleSignaturesBounce() public {
        Instruction memory ins = _instruction(buy, 0);
        bytes memory unsigned = abi.encode(ins, "");
        _expectReceiverError(address(transport), address(usd), AMOUNT, unsigned, ZoneEndpoint.InvalidSignature.selector);
        bytes memory stranger = _signedBy(uint256(keccak256("stranger")), address(transport), ins, AMOUNT);
        _expectReceiverError(address(transport), address(usd), AMOUNT, stranger, ZoneEndpoint.InvalidSignature.selector);
        // Signed for another endpoint or amount.
        bytes memory elsewhere = _signed(address(earn), ins, AMOUNT);
        _expectReceiverError(
            address(transport), address(usd), AMOUNT, elsewhere, ZoneEndpoint.InvalidSignature.selector
        );
        bytes memory less = _signed(address(transport), ins, AMOUNT - 1);
        _expectReceiverError(address(transport), address(usd), AMOUNT, less, ZoneEndpoint.InvalidSignature.selector);
        assertFalse(transport.isSettled(buy, REF));
    }

    function test_signatureCoversEveryInstructionField() public {
        Instruction memory ins = _instruction(buy, 0);
        bytes memory signature = _signature(ins);
        Instruction[7] memory changed;
        for (uint256 i; i < changed.length; ++i) {
            changed[i] = _instruction(buy, 0);
        }
        changed[0].ref = "other";
        changed[1].expiry++;
        changed[2].minNet++;
        changed[3].feeCap++;
        changed[4].keyIndex++;
        changed[5].encrypted.tag = bytes16("other recipient");
        changed[6].encrypted.ciphertext[0] = 0x01;
        for (uint256 i; i < changed.length; ++i) {
            _expectReceiverError(
                address(transport),
                address(usd),
                AMOUNT,
                abi.encode(changed[i], signature),
                ZoneEndpoint.InvalidSignature.selector
            );
        }
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
        assertTrue(transport.isSettled(buy, REF));
    }

    function _signature(Instruction memory ins) private view returns (bytes memory signature) {
        (, signature) = abi.decode(_signed(address(transport), ins, AMOUNT), (Instruction, bytes));
    }

    function test_rotatingACheckerStopsItsOutstandingInstructionsOnThatPathOnly() public {
        (address next, uint256 nextKey) = makeAddrAndKey("next checker");
        Instruction memory ins = _instruction(buy, 0);
        bytes memory old = _signed(address(transport), ins, AMOUNT);
        vm.expectEmit(address(transport));
        emit IZoneEndpoint.CheckerSet(address(first), address(unit), next);
        transport.setChecker(address(first), address(unit), next);
        assertEq(transport.checker(address(first), address(unit)), next);
        _rejected();
        first.relay(address(transport), address(usd), AMOUNT, ORG, TAG, old);
        assertFalse(transport.isSettled(buy, REF));
        first.relay(
            address(transport), address(usd), AMOUNT, ORG, TAG, _signedBy(nextKey, address(transport), ins, AMOUNT)
        );
        assertTrue(transport.isSettled(buy, REF));
        // Earn's identical path on another endpoint keeps its own checker.
        assertEq(earn.checker(address(first), address(unit)), checker);
    }

    function test_aSignerSetContractCanBeTheChecker() public {
        (address one, uint256 oneKey) = makeAddrAndKey("signer one");
        (address two, uint256 twoKey) = makeAddrAndKey("signer two");
        SignerSet set = new SignerSet(address(this));
        set.allow(one, true);
        transport.setChecker(address(first), address(unit), address(set));
        Instruction memory ins = _instruction(buy, 0);
        _rejected();
        first.relay(
            address(transport), address(usd), AMOUNT, ORG, TAG, _signedBy(twoKey, address(transport), ins, AMOUNT)
        );
        // Rotate a member without touching the endpoint.
        set.allow(two, true);
        set.allow(one, false);
        _rejected();
        first.relay(
            address(transport), address(usd), AMOUNT, ORG, TAG, _signedBy(oneKey, address(transport), ins, AMOUNT)
        );
        first.relay(
            address(transport), address(usd), AMOUNT, ORG, TAG, _signedBy(twoKey, address(transport), ins, AMOUNT)
        );
        assertTrue(transport.isSettled(buy, REF));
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
        vm.prank(checker);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.acceptOperator();
        vm.prank(next);
        transport.acceptOperator();
        assertEq(transport.operator(), next);
        assertEq(transport.pendingOperator(), address(0));
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.disable(buy);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.setChecker(address(first), address(unit), checker);
        vm.startPrank(next);
        transport.disable(buy);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.transferOperator(address(0));
        transport.transferOperator(address(this));
        // Nominating itself cancels the transfer.
        transport.transferOperator(next);
        vm.stopPrank();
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
        first.relay(address(transport), address(usd), AMOUNT, ORG + 1, TAG, _signed(address(transport), ins, AMOUNT));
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
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.setChecker(address(first), address(unit), checker);
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        transport.transferOperator(checker);
        vm.stopPrank();
    }

    function test_zeroNetMinimumExpiredAndOverCapBounce() public {
        Instruction memory ins = _instruction(buy, 0);
        assertEq(_signed(address(transport), ins, AMOUNT).length, 704);
        // Every callback returns to the Zone, so an instruction must name a positive net return.
        ins.minNet = 0;
        _expectReceiverError(
            address(transport),
            address(usd),
            AMOUNT,
            _signed(address(transport), ins, AMOUNT),
            ZoneEndpoint.InvalidInstruction.selector
        );
        ins.minNet = 1;
        _rejected();
        _deliver(first, address(transport), address(usd), 101e6, ins);
        vm.warp(ins.expiry + 1);
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
    }

    function test_maxInputAndExpiryAreInclusiveButTheReferenceAndInputCannotBeEmpty() public {
        Instruction memory ins = _instruction(buy, 0);
        _expectReceiverError(
            address(transport),
            address(usd),
            0,
            _signed(address(transport), ins, 0),
            ZoneEndpoint.InvalidInstruction.selector
        );
        ins.ref = 0;
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
        ins.ref = REF;
        ins.payment = PAYMENT;
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
        ins.payment = 0;
        vm.warp(ins.expiry);
        _deliver(first, address(transport), address(usd), 100e6, ins);
        assertEq(first.net(), 10e6 - FEE);
    }

    function test_wrongPortalOrTokenRejectedBeforeUsingAnyBalance() public {
        bytes memory data = _signed(address(transport), _instruction(buy, 0), AMOUNT);
        _expectReceiverError(address(transport), address(earnShare), AMOUNT, data, ZoneEndpoint.InvalidRoute.selector);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.onWithdrawalReceived(2, address(second), TAG, address(usd), AMOUNT, data);
    }

    function test_replacementEngineAssetAndShareStopPendingInstructions() public {
        bytes memory data = _signed(address(earn), _instruction(entry, 0), AMOUNT);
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
        assertFalse(transport.isSettled(buy, REF));
    }

    function test_usesActualNetNotGrossAndRestoresCustody() public {
        Instruction memory ins = _instruction(buy, 0);
        ins.minNet = AMOUNT / 10 - FEE + 1;
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
        ins.minNet--;
        ins.feeCap = FEE - 1;
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
        ins.feeCap = FEE;
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
        assertEq(first.net(), ins.minNet);
        assertEq(usd.balanceOf(address(market)), AMOUNT);
        assertEq(unit.balanceOf(address(first)), ins.minNet);
        assertEq(usd.allowance(address(transport), address(market)), 0);
        assertEq(unit.allowance(address(transport), address(first)), 0);
        assertEq(usd.balanceOf(address(transport)), 0);
        assertEq(unit.balanceOf(address(transport)), 0);
        _rejected();
        _deliver(first, address(transport), address(usd), AMOUNT, ins);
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
        assertEq(usd.allowance(address(transport), address(venue_)), 0);
    }
}
