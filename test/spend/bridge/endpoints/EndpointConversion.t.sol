// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { Instruction, Route } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { IBridgeSpenderClone } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EarnEndpoint } from "../../../../src/zone/endpoints/EarnEndpoint.sol";
import { VaultEndpoint } from "../../../../src/zone/endpoints/VaultEndpoint.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { DirectPoolFixture, IDirectPoolAdmin } from "./DirectPoolFixture.sol";
import { PayWithRebate } from "./EndpointFixture.sol";

/// @dev DirectPropAMM itself is in DirectPoolFixture. This double can change terms inside a fill.
contract ParityPool {
    enum Fault {
        None,
        Reprice,
        Reverse,
        Short,
        Misreport,
        Refund
    }

    address public baseToken;
    address public quoteToken;
    address public oracle = address(this);
    uint8 public constant decimals = 8;
    Fault public fault;

    constructor(address base, address quote) {
        baseToken = base;
        quoteToken = quote;
    }

    function change(Fault mode) external {
        fault = mode;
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
        require(minimum == amount && expected == 1e8 && tolerance == 0 && expiry == block.timestamp);
        require(recipient == msg.sender && account == "account" && ref != 0);
        ITIP20 from = ITIP20(sell ? baseToken : quoteToken);
        ITIP20 to = ITIP20(sell ? quoteToken : baseToken);
        require(from.transferFrom(msg.sender, address(this), amount));
        require(to.transfer(recipient, amount - (fault == Fault.Short ? 1 : 0)));
        if (fault == Fault.Reprice) oracle = msg.sender;
        if (fault == Fault.Reverse) (baseToken, quoteToken) = (quoteToken, baseToken);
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
        assertEq(usd.allowance(address(earn), address(pool)), 0);
        assertEq(unit.allowance(address(earn), address(pool)), 0);
    }

    function _pool() private returns (IPropAMMVenue pool) {
        pool = IPropAMMVenue(address(new ParityPool(address(usd), address(unit))));
        _mintUsd(address(pool), 100e6);
        unit.mint(address(pool), 100e6);
        unit.mint(address(first), 100e6);
    }

    function _install(IPropAMMVenue pool, bool deposit) private returns (bytes32) {
        address cash = address(unit);
        address share = address(earnShare);
        return earn.registerVault(
            _route(first, deposit ? cash : share, deposit ? share : cash),
            IEarnVault(address(earnVault)),
            pool,
            "account",
            deposit,
            0
        );
    }

    function _card(IPropAMMVenue pool) private returns (bytes32) {
        return cards.registerConvertedProgram(
            _route(first, address(earnShare), address(earnShare)),
            SPENDER_ID,
            settlement,
            address(unit),
            IEarnVault(address(earnVault)),
            pool,
            "account",
            0
        );
    }

    function test_convertInBothDirectionsWithoutKeepingAssetsOrAllowances() public {
        IPropAMMVenue pool = _pool();
        bytes32 deposit = _install(pool, true);
        bytes32 redeem = _install(pool, false);
        _deliver(first, address(earn), address(unit), AMOUNT, _instruction(deposit, 0));
        uint128 minted = first.net();
        uint128 assets = uint128(earnVault.previewRedeem(minted));
        Instruction memory back = _instruction(redeem, 0);
        back.minNet = assets - FEE;
        _deliver(first, address(earn), address(earnShare), minted, back);
        assertEq(first.net(), assets - FEE);
        assertEq(unit.balanceOf(address(first)), 100e6 - AMOUNT + assets - FEE);
        assertEq(usd.balanceOf(address(earn)), 0);
        assertEq(usd.allowance(address(earn), address(pool)), 0);
        assertEq(unit.allowance(address(earn), address(pool)), 0);
    }

    function test_earnEventsReportBothSidesOfEachRoute() public {
        IPropAMMVenue pool = _pool();
        _checkEarnEvents(entry, exit, address(usd));
        _checkEarnEvents(_install(pool, true), _install(pool, false), address(unit));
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
        bytes32 deposit = _install(pool, true);
        bytes32 redeem = _install(pool, false);
        bytes32 card = _card(pool);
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
        vm.mockCall(token, query, abi.encode(uint256(1)));
        _expectReceiverError(endpoint, input, AMOUNT, _data(ins), ZoneEndpoint.UnexpectedAllowance.selector);
        vm.mockCall(token, query, abi.encode(uint256(0)));
    }

    function test_convertedCardPaysCashAndReturnsShares() public {
        IPropAMMVenue pool = _pool();
        Instruction memory ins = _instruction(_card(pool), PAYMENT);
        uint256 cost = earnVault.previewWithdraw(PAYMENT);
        vm.expectCall(address(earnShare), abi.encodeCall(ITIP20.approve, (address(earnVault), 0)), 0);
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(unit.balanceOf(settlement), PAYMENT);
        assertEq(usd.balanceOf(settlement), 0);
        assertEq(first.net(), AMOUNT - cost - FEE);
        assertEq(unit.allowance(address(cards), spender), 0);
        assertEq(usd.allowance(address(cards), address(pool)), 0);
        assertEq(earnShare.allowance(address(cards), address(earnVault)), 0);
        assertEq(
            usd.balanceOf(address(cards)) + unit.balanceOf(address(cards)) + earnShare.balanceOf(address(cards)), 0
        );
    }

    function test_unusedShareBudgetIsReturnedAndCannotBePulledLater() public {
        Instruction memory ins = _instruction(_card(_pool()), PAYMENT);
        uint256 cost = earnVault.previewWithdraw(PAYMENT);
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.previewWithdraw, (PAYMENT)), abi.encode(cost + 1));
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(first.net(), AMOUNT - cost - FEE);
        assertEq(earnShare.allowance(address(cards), address(earnVault)), 0);
    }

    function test_convertedPaymentCannotLeaveASurplusInTheOtherCurrency() public {
        Instruction memory ins = _instruction(_card(_pool()), PAYMENT);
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

    function test_vaultMustDeliverExactAssetsAndReportActualCostBeforeConversion() public {
        IPropAMMVenue pool = _pool();
        Instruction memory ins = _instruction(_card(pool), PAYMENT);
        vm.expectCall(address(pool), abi.encodeWithSelector(pool.swapExactInput.selector), 0);
        _replaceVault(PAYMENT, 0);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        _replaceVault(PAYMENT, PAYMENT - 1);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        _replaceVault(PAYMENT - 1, PAYMENT);
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
    }

    function test_redeemNetMinimumAndReportedOutputMustBothHold() public {
        IPropAMMVenue pool = _pool();
        bytes32 id = _install(pool, false);
        Instruction memory ins = _instruction(id, 0);
        _replaceVault(PAYMENT, PAYMENT);
        ins.minNet = PAYMENT - FEE + 1;
        _rejected();
        _deliver(first, address(earn), address(earnShare), AMOUNT, ins);
        // A report that differs from the assets received is refused before selling.
        vm.expectCall(address(pool), abi.encodeWithSelector(pool.swapExactInput.selector), 0);
        _replaceVault(PAYMENT + 1, PAYMENT);
        ins.minNet = 1;
        _rejected();
        _deliver(first, address(earn), address(earnShare), AMOUNT, ins);
    }

    function test_depositCannotLeaveIntermediateAssetsBehind() public {
        bytes32 id = _install(_pool(), true);
        _replaceVault(AMOUNT, PAYMENT);
        vm.prank(address(first));
        earnShare.transfer(address(earnVault), PAYMENT);
        _rejected();
        _deliver(first, address(earn), address(unit), AMOUNT, _instruction(id, 0));
        assertEq(usd.balanceOf(address(earn)), 0);
    }

    function test_convertedCardStillRequiresCurrentVaultAdmission() public {
        Instruction memory ins = _instruction(_card(_pool()), PAYMENT);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(unit.balanceOf(settlement), 0);
    }

    function test_badFillsCannotPayOrConsumeShares() public {
        IPropAMMVenue pool = _pool();
        Instruction memory ins = _instruction(_card(pool), PAYMENT);
        uint256 balance = earnShare.balanceOf(address(first));
        vm.expectCall(spender, abi.encodeWithSelector(IBridgeSpenderClone.publicCall.selector), 0);
        for (uint8 fault = 1; fault <= uint8(type(ParityPool.Fault).max); ++fault) {
            ParityPool(address(pool)).change(ParityPool.Fault(fault));
            _rejected();
            _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
            assertEq(earnShare.balanceOf(address(first)), balance);
            assertEq(unit.balanceOf(settlement), 0);
        }
    }

    function test_aPoolCustomerBelongsToOneOrgOnOnePortal() public {
        IPropAMMVenue pool = _pool();
        _install(pool, true);
        assertEq(earn.customerOwner(address(pool), "account"), keccak256(abi.encode(address(first), ORG)));
        // The same org may share it across directions and products.
        _install(pool, false);
        _card(pool);
        Route memory r = _route(first, address(unit), address(earnShare));
        r.org = ORG + 1;
        IEarnVault vault = IEarnVault(address(earnVault));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, vault, pool, "account", true, 0);
        earn.registerVault(r, vault, pool, "another account", true, 0);
        Route memory c = _route(first, address(earnShare), address(earnShare));
        c.org = ORG + 1;
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerConvertedProgram(c, SPENDER_ID, settlement, address(unit), vault, pool, "account", 0);
        // Org numbers are local to a Zone: the same number on another Portal is another org.
        Route memory other = _route(second, address(unit), address(earnShare));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(other, vault, pool, "account", true, 0);
        earn.registerVault(other, vault, pool, "second zone account", true, 0);
    }

    /// @dev The pool keeps credit per taker and customer ID, so another org may use the same ID on another endpoint.
    function test_aPoolCustomerIsBoundPerEndpoint() public {
        IDirectPoolAdmin pool = _directPool();
        assertNotEq(
            pool.roundingRouteKey(address(earn), address(earn), "account"),
            pool.roundingRouteKey(address(cards), address(cards), "account")
        );
        vm.expectEmit(address(earn));
        emit VaultEndpoint.CustomerBound(address(pool), "account", address(first), ORG);
        _install(pool, true);
        Route memory r = _route(second, address(earnShare), address(earnShare));
        r.org = ORG + 1;
        vm.expectEmit(address(cards));
        emit VaultEndpoint.CustomerBound(address(pool), "account", address(second), ORG + 1);
        cards.registerConvertedProgram(
            r, SPENDER_ID, settlement, address(unit), IEarnVault(address(earnVault)), pool, "account", 0
        );
        assertEq(earn.customerOwner(address(pool), "account"), keccak256(abi.encode(address(first), ORG)));
        assertEq(cards.customerOwner(address(pool), "account"), keccak256(abi.encode(address(second), ORG + 1)));
    }

    function test_convertedCardsNeedADistinctTip20PaymentToken() public {
        Route memory r = _route(first, address(earnShare), address(earnShare));
        IEarnVault vault = IEarnVault(address(earnVault));
        // Paying in the vault asset is a share-funded program, not an unconverted converted one.
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerConvertedProgram(
            r, SPENDER_ID, settlement, address(usd), vault, IPropAMMVenue(address(0)), 0, "new"
        );
        IPropAMMVenue fake = IPropAMMVenue(address(new ParityPool(address(usd), stray)));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerConvertedProgram(r, SPENDER_ID, settlement, stray, vault, fake, "account", 0);
    }

    function test_noImplicitPairOrCustomerAndNoOracleReplacement() public {
        IPropAMMVenue pool = _pool();
        Route memory r = _route(first, address(unit), address(earnShare));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, IEarnVault(address(earnVault)), pool, 0, true, 0);
        IPropAMMVenue wrong = IPropAMMVenue(address(new ParityPool(address(usd), address(earnShare))));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _install(wrong, true);
        IPropAMMVenue backward = IPropAMMVenue(address(new ParityPool(address(earnShare), address(usd))));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _install(backward, false);
        r.input = address(earnShare);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, IEarnVault(address(earnVault)), wrong, "account", true, 0);
        Instruction memory ins = _instruction(_install(pool, true), 0);
        vm.mockCall(address(pool), abi.encodeCall(pool.oracle, ()), abi.encode(stray));
        vm.expectCall(address(pool), abi.encodeWithSelector(pool.swapExactInput.selector), 0);
        _rejected();
        _deliver(first, address(earn), address(unit), AMOUNT, ins);
    }
}
