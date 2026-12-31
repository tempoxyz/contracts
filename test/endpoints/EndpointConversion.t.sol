// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { EarnTerms, Instruction, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { IBridgeSpenderClone } from "../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EarnEndpoint } from "../../src/endpoints/EarnEndpoint.sol";
import { BridgeCardEndpoint } from "../../src/endpoints/BridgeCardEndpoint.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";
import { DirectPoolFixture } from "./DirectPoolFixture.sol";
import { PayWithRebate } from "./EndpointFixture.sol";

/// @dev DirectPropAMM itself is in DirectPoolFixture. This double can misfill, and keeps the last customer.
contract ParityPool {
    enum Fault {
        None,
        Short,
        Misreport,
        Refund
    }

    address public baseToken;
    address public quoteToken;
    address public oracle = address(this);
    uint8 public decimals = 8;
    Fault public fault;
    bytes32 public customer;
    /// @dev Admission is only read by the deployment script. Swaps ignore it.
    mapping(address account => bool) public takerAllowed;
    mapping(address account => bool) public recipientAllowed;

    constructor(address base, address quote) {
        baseToken = base;
        quoteToken = quote;
    }

    function admit(address account, bool allowed) external {
        (takerAllowed[account], recipientAllowed[account]) = (allowed, allowed);
    }

    function resolveRecipient(address recipient) external pure returns (address) {
        return recipient;
    }

    function change(Fault mode) external {
        fault = mode;
    }

    function setDecimals(uint8 next) external {
        decimals = next;
    }

    function swapExactInput(
        bool sell,
        uint256 amount,
        uint256 minimum,
        address recipient,
        bytes32 account,
        bytes32 ref,
        uint256 expiry,
        uint256 expected,
        uint256 tolerance,
        uint256
    ) external returns (uint256) {
        require(minimum == amount && expected == 10 ** uint256(decimals) && tolerance == 0 && expiry == block.timestamp);
        require(recipient == msg.sender && ref != 0);
        customer = account;
        ITIP20 from = ITIP20(sell ? baseToken : quoteToken);
        ITIP20 to = ITIP20(sell ? quoteToken : baseToken);
        require(from.transferFrom(msg.sender, address(this), amount));
        require(to.transfer(recipient, amount - (fault == Fault.Short ? 1 : 0)));
        if (fault == Fault.Refund) require(from.transfer(recipient, 1));
        return amount + (fault == Fault.Misreport ? 1 : 0);
    }
}

/// @dev Same metadata as the configured vault. Its reported result and actual payment can diverge.
contract MisstatingVault {
    ITIP20 public immutable asset;
    ITIP20 public immutable earnShare;
    address public immutable engine;
    uint256 private immutable _paid;
    uint256 private immutable _claimed;

    constructor(ITIP20 cash, ITIP20 share, address engine_, uint256 paid, uint256 claimed) {
        asset = cash;
        earnShare = share;
        engine = engine_;
        _paid = paid;
        _claimed = claimed;
    }

    function previewWithdraw(uint256 amount) external pure returns (uint256) {
        return amount;
    }

    function withdrawExact(uint256 amount, address receiver, uint256) external returns (uint256) {
        if (_claimed != 0) require(earnShare.transferFrom(msg.sender, address(this), amount));
        require(asset.transfer(receiver, _paid));
        return _claimed;
    }

    function redeem(uint256 amount, address receiver, uint256) external returns (uint256) {
        require(earnShare.transferFrom(msg.sender, address(this), amount));
        require(asset.transfer(receiver, _paid));
        return _claimed;
    }

    function deposit(uint256 amount, address receiver, uint256) external returns (uint256) {
        require(asset.transferFrom(msg.sender, address(this), amount));
        require(earnShare.transfer(receiver, _claimed));
        require(asset.transfer(receiver, 1));
        return _claimed;
    }
}

contract EndpointConversionTest is DirectPoolFixture {
    function testFuzz_earnRoundTripThroughThePool(uint256 amount, uint256 yieldBps, uint256 feeBps) public {
        IPropAMMVenue pool = _directPool();
        _checkRoundTrip(
            _convertedPosition(pool, true, 0),
            _convertedPosition(pool, false, 0),
            address(unit),
            bound(amount, 25_000, 100e6),
            bound(yieldBps, 0, 2_000),
            bound(feeBps, 0, 2_000)
        );
        assertLe(usd.allowance(address(earn), address(pool)), 1);
        assertLe(unit.allowance(address(earn), address(pool)), 1);
    }

    function _pool() private returns (IPropAMMVenue pool) {
        pool = IPropAMMVenue(address(new ParityPool(address(usd), address(unit))));
        _mintUsd(address(pool), 100e6);
        unit.mint(address(pool), 100e6);
        unit.mint(address(first), 100e6);
    }

    function test_convertInBothDirectionsWithoutKeepingAssetsOrAllowances() public {
        IPropAMMVenue pool = _pool();
        bytes32 deposit = _convertedPosition(pool, true, 0);
        bytes32 redeem = _convertedPosition(pool, false, 0);
        _deliver(first, address(earn), address(unit), AMOUNT, _instruction(deposit, 0));
        uint128 minted = first.net();
        uint128 assets = uint128(earnVault.previewRedeem(minted));
        Instruction memory back = _instruction(redeem, 0);
        back.minNet = assets - FEE;
        _deliver(first, address(earn), address(earnShare), minted, back);
        assertEq(first.net(), assets - FEE);
        assertEq(unit.balanceOf(address(first)), 100e6 - AMOUNT + assets - FEE);
        assertEq(usd.balanceOf(address(earn)), 0);
        assertLe(usd.allowance(address(earn), address(pool)), 1);
        assertLe(unit.allowance(address(earn), address(pool)), 1);
    }

    function test_earnEventsReportBothSidesOfEachRoute() public {
        IPropAMMVenue pool = _pool();
        _checkEarnEvents(entry, exit, address(usd));
        _checkEarnEvents(_convertedPosition(pool, true, 0), _convertedPosition(pool, false, 0), address(unit));
    }

    /// @dev A direct deposit into the vault gives the expected shares.
    function _checkEarnEvents(bytes32 deposit, bytes32 redeem, address cash) private {
        address share = address(earnShare);
        uint256 state = vm.snapshotState();
        _mintUsd(stray, AMOUNT);
        uint256 minted = _depositEarn(stray, AMOUNT);
        require(vm.revertToStateAndDelete(state));
        vm.expectEmit(address(earn));
        emit EarnEndpoint.EarnDeposit(
            REF, address(earnVault), cash, AMOUNT, AMOUNT, minted, keccak256(abi.encode(share, minted, recovery))
        );
        _deliver(first, address(earn), cash, AMOUNT, _instruction(deposit, 0));

        uint256 assets = earnVault.previewRedeem(AMOUNT);
        vm.expectEmit(address(earn));
        emit EarnEndpoint.EarnRedeem(
            REF, address(earnVault), cash, AMOUNT, assets, assets, keccak256(abi.encode(cash, assets, recovery))
        );
        _deliver(first, address(earn), share, AMOUNT, _instruction(redeem, 0));
    }

    /// @dev Every call moves the right amount, but one token at a time still reports spending authority after it.
    function test_everyApprovalMustBeSpent() public {
        IPropAMMVenue pool = _pool();
        address cash = address(usd);
        address share = address(earnShare);
        address vault = address(earnVault);
        bytes32 deposit = _convertedPosition(pool, true, 0);
        bytes32 redeem = _convertedPosition(pool, false, 0);
        bytes32 card = _convertedProgram(pool, 0);
        _unspent(address(transport), address(unit), address(first), cash, _instruction(buy, 0));
        _unspent(address(earn), cash, vault, cash, _instruction(entry, 0));
        _unspent(address(earn), share, vault, share, _instruction(exit, 0));
        _unspent(address(earn), address(unit), address(pool), address(unit), _instruction(deposit, 0));
        _unspent(address(earn), cash, address(pool), share, _instruction(redeem, 0));
        _unspent(address(cards), cash, spender, cash, _instruction(stable, PAYMENT));
        _unspent(address(cards), share, spender, share, _instruction(shares, PAYMENT));
        _unspent(address(cards), share, vault, share, _instruction(card, PAYMENT));
    }

    function _unspent(address endpoint, address token, address approved, address input, Instruction memory ins)
        private
    {
        bytes memory query = abi.encodeCall(ITIP20.allowance, (endpoint, approved));
        // One unit stays standing, so a second one left over means the spender did not take its amount.
        vm.mockCall(token, query, abi.encode(uint256(2)));
        _expectReceiverError(endpoint, input, AMOUNT, _data(ins), ZoneEndpoint.UnexpectedAllowance.selector);
        vm.mockCall(token, query, abi.encode(uint256(1)));
    }

    function test_convertedCardPaysCashAndReturnsShares() public {
        IPropAMMVenue pool = _pool();
        Instruction memory ins = _instruction(_convertedProgram(pool, 0), PAYMENT);
        uint256 cost = earnVault.previewWithdraw(PAYMENT);
        vm.expectCall(address(earnShare), abi.encodeCall(ITIP20.approve, (address(earnVault), 1)), 0);
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(unit.balanceOf(settlement), PAYMENT);
        assertEq(usd.balanceOf(settlement), 0);
        assertEq(first.net(), AMOUNT - cost - FEE);
        assertLe(unit.allowance(address(cards), spender), 1);
        assertLe(usd.allowance(address(cards), address(pool)), 1);
        assertLe(earnShare.allowance(address(cards), address(earnVault)), 1);
        assertEq(
            usd.balanceOf(address(cards)) + unit.balanceOf(address(cards)) + earnShare.balanceOf(address(cards)), 0
        );
    }

    function test_unusedShareBudgetIsReturnedAndCannotBePulledLater() public {
        Instruction memory ins = _instruction(_convertedProgram(_pool(), 0), PAYMENT);
        uint256 cost = earnVault.previewWithdraw(PAYMENT);
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.previewWithdraw, (PAYMENT)), abi.encode(cost + 1));
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(first.net(), AMOUNT - cost - FEE);
        assertLe(earnShare.allowance(address(cards), address(earnVault)), 1);
    }

    function test_convertedPaymentCannotLeaveASurplusInTheOtherCurrency() public {
        Instruction memory ins = _instruction(_convertedProgram(_pool(), 0), PAYMENT);
        unit.grantRole(ISSUER_ROLE, spender);
        vm.etch(spender, type(PayWithRebate).runtimeCode);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(unit.balanceOf(settlement), 0);
    }

    function _replaceVault(uint256 paid, uint256 claimed) private {
        MisstatingVault v = new MisstatingVault(usd, earnShare, address(engine), paid, claimed);
        vm.etch(address(earnVault), address(v).code);
        _mintUsd(address(earnVault), AMOUNT);
    }

    /// @dev The vault's reported cost does not count: the shares that left and the assets that arrived do.
    function test_vaultMustDeliverExactAssetsForSharesBeforeConversion() public {
        Instruction memory ins = _instruction(_convertedProgram(_pool(), 0), PAYMENT);
        // Pays without taking shares.
        _replaceVault(PAYMENT, 0);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        // Delivers less than the payment.
        _replaceVault(PAYMENT - 1, PAYMENT);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        // Delivers more than the payment.
        _replaceVault(PAYMENT + 1, PAYMENT);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(unit.balanceOf(settlement), 0);
        // Misreports its cost, but moves exactly the payment for no more than the quoted shares.
        _replaceVault(PAYMENT, PAYMENT - 1);
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(unit.balanceOf(settlement), PAYMENT);
    }

    function test_redeemNetMinimumAndReportedOutputMustBothHold() public {
        IPropAMMVenue pool = _pool();
        bytes32 id = _convertedPosition(pool, false, 0);
        Instruction memory ins = _instruction(id, 0);
        _replaceVault(PAYMENT, PAYMENT);
        ins.minNet = PAYMENT - FEE + 1;
        _rejected();
        _deliver(first, address(earn), address(earnShare), AMOUNT, ins);
        // Assets beyond the report would stay behind, so the redemption is refused.
        _replaceVault(PAYMENT + 1, PAYMENT);
        ins.minNet = 1;
        _rejected();
        _deliver(first, address(earn), address(earnShare), AMOUNT, ins);
    }

    function test_depositCannotLeaveIntermediateAssetsBehind() public {
        bytes32 id = _convertedPosition(_pool(), true, 0);
        _replaceVault(AMOUNT, PAYMENT);
        vm.prank(address(first));
        earnShare.transfer(address(earnVault), PAYMENT);
        _rejected();
        _deliver(first, address(earn), address(unit), AMOUNT, _instruction(id, 0));
        assertEq(usd.balanceOf(address(earn)), 0);
    }

    function test_convertedCardStillRequiresCurrentVaultAdmission() public {
        Instruction memory ins = _instruction(_convertedProgram(_pool(), 0), PAYMENT);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(unit.balanceOf(settlement), 0);
    }

    function test_badFillsCannotPayOrConsumeShares() public {
        IPropAMMVenue pool = _pool();
        Instruction memory ins = _instruction(_convertedProgram(pool, 0), PAYMENT);
        uint256 balance = earnShare.balanceOf(address(first));
        for (uint8 fault = 1; fault <= uint8(type(ParityPool.Fault).max); ++fault) {
            ParityPool(address(pool)).change(ParityPool.Fault(fault));
            _rejected();
            _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
            assertEq(earnShare.balanceOf(address(first)), balance);
            assertEq(unit.balanceOf(settlement), 0);
        }
    }

    /// @dev A pool that moves the right amount but reports another is refused too.
    function test_badFillsCannotSettleAnEarnRoute() public {
        IPropAMMVenue pool = _pool();
        bytes32[2] memory ids = [_convertedPosition(pool, true, 0), _convertedPosition(pool, false, 0)];
        for (uint256 n; n < ids.length; ++n) {
            address input = earn.route(ids[n]).input;
            uint256 balance = ITIP20(input).balanceOf(address(first));
            for (uint8 fault = 1; fault <= uint8(type(ParityPool.Fault).max); ++fault) {
                ParityPool(address(pool)).change(ParityPool.Fault(fault));
                _rejected();
                _deliver(first, address(earn), input, AMOUNT, _instruction(ids[n], 0));
                assertEq(ITIP20(input).balanceOf(address(first)), balance);
            }
            ParityPool(address(pool)).change(ParityPool.Fault.None);
            _deliver(first, address(earn), input, AMOUNT, _instruction(ids[n], 0));
            assertTrue(earn.isSettled(ids[n], REF));
        }
    }

    /// @dev The pool keeps rounding credit per customer, and a route belongs to one org on one Portal.
    function test_eachRouteIsItsOwnPoolCustomer() public {
        ParityPool pool = ParityPool(address(_pool()));
        IPropAMMVenue venue = IPropAMMVenue(address(pool));
        Route memory r = _route(first, address(unit), address(earnShare));
        r.org = ORG + 1;
        bytes32 peer = earn.register(r, abi.encode(EarnTerms(address(earnVault), address(venue))));
        bytes32 deposit = _convertedPosition(venue, true, 0);
        bytes32 redeem = _convertedPosition(venue, false, 0);
        bytes32 card = _convertedProgram(venue, 0);
        assertNotEq(peer, deposit);
        _deliver(first, address(earn), address(unit), AMOUNT, _instruction(deposit, 0));
        assertEq(pool.customer(), deposit);
        first.relay(address(earn), address(unit), AMOUNT, ORG + 1, TAG, _data(_instruction(peer, 0)));
        assertEq(pool.customer(), peer);
        _deliver(first, address(earn), address(earnShare), AMOUNT, _instruction(redeem, 0));
        assertEq(pool.customer(), redeem);
        _deliver(first, address(cards), address(earnShare), AMOUNT, _instruction(card, PAYMENT));
        assertEq(pool.customer(), card);
    }

    /// @dev Par is one unit at the oracle's own precision, read on each fill.
    function test_parFollowsTheLiveOracleDecimals() public {
        IPropAMMVenue pool = _pool();
        bytes32 id = _convertedPosition(pool, true, 0);
        ParityPool(address(pool)).setDecimals(18);
        vm.expectCall(
            address(pool),
            abi.encodeCall(
                pool.swapExactInput, (false, AMOUNT, AMOUNT, address(earn), id, REF, block.timestamp, 1e18, 0, 0)
            )
        );
        _deliver(first, address(earn), address(unit), AMOUNT, _instruction(id, 0));
        assertGt(first.credited(address(earnShare), address(this)), 0);
    }

    /// @dev No vault pays in the input, a vault in its asset, and a vault with a pool in the pool's other token.
    function test_vaultAndPoolSetTheSettlementToken() public {
        IPropAMMVenue pool = _pool();
        IPropAMMVenue reversed = IPropAMMVenue(address(new ParityPool(address(unit), address(usd))));
        unit.mint(address(reversed), 100e6);
        _checkFunding(stable, address(0), IPropAMMVenue(address(0)), address(usd));
        _checkFunding(shares, address(earnVault), IPropAMMVenue(address(0)), address(usd));
        _checkFunding(_convertedProgram(pool, 0), address(earnVault), pool, address(unit));
        _checkFunding(_convertedProgram(reversed, 0), address(earnVault), reversed, address(unit));
    }

    function _checkFunding(bytes32 id, address vault, IPropAMMVenue pool, address token) private {
        BridgeCardEndpoint.Program memory p = cards.program(id);
        assertEq(p.spenderId, SPENDER_ID);
        assertEq(p.destination, settlement);
        assertEq(p.token, token);
        assertEq(address(p.vault), vault);
        assertEq(p.asset, vault == address(0) ? address(0) : address(usd));
        assertEq(address(p.pool), address(pool));
        ITIP20 other = ITIP20(token == address(usd) ? address(unit) : address(usd));
        uint256 paid = ITIP20(token).balanceOf(settlement);
        uint256 otherPaid = other.balanceOf(settlement);
        Instruction memory ins = _instruction(id, PAYMENT);
        // Card routes of one program share their references.
        ins.ref = id;
        _deliver(first, address(cards), cards.route(id).input, AMOUNT, ins);
        assertEq(ITIP20(token).balanceOf(settlement), paid + PAYMENT);
        assertEq(other.balanceOf(settlement), otherPaid);
    }

    function test_convertedCardsNeedADistinctTip20PaymentToken() public {
        // The pool's other token is not a TIP-20, is the share itself, or belongs to a pool without the asset.
        address[2][3] memory pairs =
            [[address(usd), stray], [address(earnShare), address(usd)], [address(unit), address(earnShare)]];
        for (uint256 n; n < pairs.length; ++n) {
            IPropAMMVenue pool = IPropAMMVenue(address(new ParityPool(pairs[n][0], pairs[n][1])));
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            _convertedProgram(pool, 0);
        }
    }

    /// @dev The pool trades the vault's asset for the route's other token, so only the asset itself is wrong.
    function test_convertedRoutesNeedATip20AssetOtherThanTheShare() public {
        bytes memory query = abi.encodeCall(earnVault.asset, ());
        address[2] memory invalid = [address(earnShare), stray];
        for (uint256 n; n < invalid.length; ++n) {
            IPropAMMVenue pool = IPropAMMVenue(address(new ParityPool(invalid[n], address(unit))));
            vm.mockCall(address(earnVault), query, abi.encode(invalid[n]));
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            _convertedPosition(pool, true, 0);
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            _convertedPosition(pool, false, 0);
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            _convertedProgram(pool, 0);
        }
    }

    /// @dev Either order of the pair works. One token of it is not enough, on either side.
    function test_thePoolMayListTheRoutePairInEitherOrder() public {
        address[2][4] memory partials =
            [[address(usd), stray], [stray, address(usd)], [address(unit), stray], [stray, address(unit)]];
        for (uint256 n; n < partials.length; ++n) {
            IPropAMMVenue pool = IPropAMMVenue(address(new ParityPool(partials[n][0], partials[n][1])));
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            _convertedPosition(pool, true, 0);
        }
        IPropAMMVenue reversed = IPropAMMVenue(address(new ParityPool(address(unit), address(usd))));
        assertNotEq(_convertedPosition(reversed, true, 0), 0);
        assertNotEq(_convertedPosition(reversed, false, 0), 0);
    }

    function test_thePoolMustTradeExactlyTheRoutePair() public {
        IPropAMMVenue wrong = IPropAMMVenue(address(new ParityPool(address(usd), address(earnShare))));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _convertedPosition(wrong, true, 0);
        IPropAMMVenue backward = IPropAMMVenue(address(new ParityPool(address(earnShare), address(usd))));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _convertedPosition(backward, false, 0);
        // The share is never the cash side, even on a pool that trades it.
        Route memory r = _route(first, address(earnShare), address(earnShare));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.register(r, abi.encode(EarnTerms(address(earnVault), address(wrong))));
    }
}
