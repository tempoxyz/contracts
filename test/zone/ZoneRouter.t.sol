// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Test-only mocks use simple ERC-20 calls and bounded uint128 fixtures.
// forge-lint: disable-start(erc20-unchecked-transfer,unsafe-typecast)

import { ZoneRouter } from "../../src/zone/ZoneRouter.sol";
import { ZoneRouterFactory } from "../../src/zone/ZoneRouterFactory.sol";
import { ISpender } from "../../src/interfaces/zone/ISpender.sol";
import { SendSpender } from "../../src/zone/spenders/SendSpender.sol";
import { ZoneRouterMockPortal } from "./helpers/ZoneRouterMockPortal.sol";
import { EarnRouterTestBase, IRouterPropAMMPool } from "../earn/helpers/EarnRouterTestBase.sol";
import { MemoMockToken } from "../earn/helpers/PropAMMEngineMocks.sol";
import {
    EncryptedDepositPayload,
    IZonePortal,
    ZONE_MESSENGER_ADDRESS
} from "../../src/interfaces/external/tempo/IZone.sol";
import { SingleZoneEarnRouter } from "../../src/earn/router/SingleZoneEarnRouter.sol";

/// @dev A spender whose behavior each test picks. The router sends it `maxInput` up front: pay `use`
///      of it to `payee` and hand back the rest, optionally try to pull more from the router, hand back
///      extra, keep the rest of the input, or re-enter the router.
contract MockSpender is ISpender {
    enum Behavior {
        Pay,
        PullMore,
        HandBackExtra,
        KeepInput,
        Reenter,
        RaiseFee
    }

    Behavior public behavior;
    uint256 public use;
    address public payee;

    function configure(Behavior behavior_, uint256 use_, address payee_) external {
        behavior = behavior_;
        use = use_;
        payee = payee_;
    }

    /// @dev For RaiseFee: the Portal whose deposit fee the spender sets to `fee` before paying.
    ZoneRouterMockPortal public feePortal;
    uint128 public fee;

    function configureFee(ZoneRouterMockPortal feePortal_, uint128 fee_) external {
        feePortal = feePortal_;
        fee = fee_;
    }

    function spendFrom(address token, uint256 maxInput, bytes calldata) external {
        MemoMockToken input = MemoMockToken(token);
        if (behavior == Behavior.PullMore) {
            // The router grants no allowance, so this reverts.
            input.transferFrom(msg.sender, address(this), 1);
            return;
        }
        if (behavior == Behavior.Reenter) {
            ZoneRouter(msg.sender).onWithdrawalReceived(0, address(0), bytes32(0), token, 1, "");
            return;
        }
        if (behavior == Behavior.RaiseFee) feePortal.setDepositFee(fee);
        input.transfer(payee, use);
        if (behavior == Behavior.KeepInput) return;
        uint256 back = maxInput - use;
        if (behavior == Behavior.HandBackExtra) back += 1;
        input.transfer(msg.sender, back);
    }
}

contract ZoneRouterTest is EarnRouterTestBase {
    ZoneRouterFactory internal factory;
    MockSpender internal spender;
    IRouterPropAMMPool internal pool;
    /// @dev `portalA` with the ZonePortal's deposit fee and minimum.
    ZoneRouterMockPortal internal feePortal;
    address internal payee = makeAddr("payee");

    /// @dev Earn owns the pinned DirectPropAMM fixture; this project reads it from there.
    function _propAMMArtifact() internal pure override returns (string memory) {
        return "test/earn/fixtures/propamm/DirectPropAMM.json";
    }

    function setUp() public override {
        super.setUp();
        vm.etch(address(portalA), address(new ZoneRouterMockPortal()).code);
        vm.etch(address(portalB), address(new ZoneRouterMockPortal()).code);
        feePortal = ZoneRouterMockPortal(address(portalA));
        factory = new ZoneRouterFactory();
        spender = new MockSpender();
        pool = _routerPool(address(alternate), address(assetA));
        // Spenders hand back their unused input, so they hold some to return extra from.
        alternate.mint(address(spender), ONE);
    }

    // ---------------------------------------------------------------------------------------------
    // Modes and the factory
    // ---------------------------------------------------------------------------------------------

    function testEarnModeIsByteCompatibleWithSingleZoneEarnRouter() public {
        ZoneRouter zr = _earnRouter(false);
        alternate.mint(address(zr), ONE);
        // Callback data encoded with SingleZoneEarnRouter's own struct.
        bytes memory data = _callback(SingleZoneEarnRouter.Flow.Deposit, uint128(ONE), uint128(ONE), 0);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), data);
        assertEq(earnA.balanceOf(address(portalA)), ONE);
        _assertEmpty(zr);

        portalA.release(address(earnA), address(zr), ONE);
        bytes memory redeem = _callback(SingleZoneEarnRouter.Flow.Redeem, uint128(ONE), 0, uint128(ONE));
        vm.prank(ZONE_MESSENGER_ADDRESS);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(earnA), uint128(ONE), redeem);
        assertEq(alternate.balanceOf(address(portalA)), ONE);
        _assertEmpty(zr);
    }

    /// @notice The Earn preset reports the same views clients read from SingleZoneEarnRouter.
    function testEarnModeReportsTheSameViewsAsSingleZoneEarnRouter() public {
        ZoneRouter zr = _earnRouter(false);
        SingleZoneEarnRouter legacy = _admittedRouter(pool);
        assertEq(zr.parPrice(), legacy.parPrice());
        assertEq(zr.privateAssetIsBase(), legacy.privateAssetIsBase());
        (bool p1, bool a1, bool r1, uint256 d1, uint256 l1) = zr.liquidityStatus();
        (bool p2, bool a2, bool r2, uint256 d2, uint256 l2) = legacy.liquidityStatus();
        assertEq(abi.encode(p1, a1, r1, d1, l1), abi.encode(p2, a2, r2, d2, l2));
        assertTrue(a1, "admitted");
        for (uint8 flow = 0; flow < 2; flow++) {
            assertEq(zr.supportsFlow(flow), legacy.supportsFlow(flow));
        }
    }

    function testFactoryDeploysAtPredictedAddressOnce() public {
        ZoneRouter.Mode memory mode = _spendMode();
        address predicted = factory.predict(mode);
        assertFalse(factory.isRouter(predicted));

        vm.expectEmit(true, true, false, true, address(factory));
        emit ZoneRouterFactory.RouterDeployed(predicted, keccak256(abi.encode(mode)), mode);
        address router_ = factory.deploy(mode);
        assertEq(router_, predicted);
        assertTrue(factory.isRouter(router_));
        assertEq(factory.deploy(mode), router_);

        address[] memory listed = ZoneRouter(router_).spenders();
        assertEq(listed.length, 1);
        assertEq(listed[0], address(spender));
        assertEq(ZoneRouter(router_).enabledOps(), uint8(1 << 2));
        assertEq(ZoneRouter(router_).earnVault(), address(0));
    }

    function testSpenderOrderIsPartOfTheMode() public {
        MockSpender other = new MockSpender();
        ZoneRouter.Mode memory a = _spendMode();
        a.spenders = new address[](2);
        a.spenders[0] = address(spender);
        a.spenders[1] = address(other);
        ZoneRouter.Mode memory b = _spendMode();
        b.spenders = new address[](2);
        b.spenders[0] = address(other);
        b.spenders[1] = address(spender);
        assertTrue(factory.predict(a) != factory.predict(b));
    }

    function testConstructorRejectsInconsistentModes() public {
        ZoneRouter.Mode memory mode = _spendMode();
        mode.zoneId = 0;
        vm.expectRevert(ZoneRouter.WrongSourceZone.selector);
        this.deployZoneRouter(mode);

        mode = _spendMode();
        mode.enabledOps = 0;
        vm.expectRevert(ZoneRouter.InvalidOps.selector);
        this.deployZoneRouter(mode);

        mode.enabledOps = 1 << 3;
        vm.expectRevert(ZoneRouter.InvalidOps.selector);
        this.deployZoneRouter(mode);

        mode = _spendMode();
        mode.spenders = new address[](0);
        vm.expectRevert(ZoneRouter.InvalidSpenders.selector);
        this.deployZoneRouter(mode);

        mode = _spendMode();
        mode.spenders = new address[](2);
        mode.spenders[0] = address(spender);
        mode.spenders[1] = address(spender);
        vm.expectRevert(ZoneRouter.InvalidSpenders.selector);
        this.deployZoneRouter(mode);

        mode = _spendMode();
        mode.spenders[0] = makeAddr("eoa");
        vm.expectRevert(ZoneRouter.InvalidSpenders.selector);
        this.deployZoneRouter(mode);

        mode = _spendMode();
        mode.earnVault = address(earnVaultA);
        vm.expectRevert(ZoneRouter.InvalidEarnBinding.selector);
        this.deployZoneRouter(mode);

        mode = _earnMode(false);
        mode.spenders = new address[](1);
        mode.spenders[0] = address(spender);
        vm.expectRevert(ZoneRouter.InvalidSpenders.selector);
        this.deployZoneRouter(mode);
    }

    /// @dev Deploys through an external call: a refused deployment reverts only this call, so the test
    /// goes on to its next check.
    function deployZoneRouter(ZoneRouter.Mode memory mode) external returns (ZoneRouter) {
        return new ZoneRouter(mode);
    }

    function testDisabledOpsRevert() public {
        ZoneRouter earnOnly = _earnRouter(false);
        alternate.mint(address(earnOnly), ONE);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.OpDisabled.selector);
        earnOnly.onWithdrawalReceived(
            ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), _spend(address(spender), ONE, 0)
        );

        ZoneRouter spendOnly = _spendRouter();
        alternate.mint(address(spendOnly), ONE);
        bytes memory deposit = _callback(SingleZoneEarnRouter.Flow.Deposit, uint128(ONE), uint128(ONE), 0);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.OpDisabled.selector);
        spendOnly.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), deposit);
        assertFalse(spendOnly.supportsFlow(0));
        assertTrue(spendOnly.supportsFlow(2));
        assertFalse(spendOnly.supportsFlow(3));
    }

    // ---------------------------------------------------------------------------------------------
    // Spend
    // ---------------------------------------------------------------------------------------------

    function testSpendPaysThroughSpenderAndReturnsChange() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, 5 * ONE, payee);
        alternate.mint(address(zr), 10 * ONE);

        vm.expectEmit(true, true, false, true, address(zr));
        emit ZoneRouter.Spent(
            address(spender), address(alternate), 5 * ONE, 5 * ONE, _nextDepositHash(address(alternate), 5 * ONE)
        );
        _deliverSpend(zr, 10 * ONE, 6 * ONE, 0);

        assertEq(alternate.balanceOf(payee), 5 * ONE);
        assertEq(portalA.lastToken(), address(alternate));
        assertEq(portalA.lastAmount(), 5 * ONE);
        assertEq(portalA.lastRefundRecipient(), refundRecipient);
        _assertEmpty(zr);
        assertEq(alternate.allowance(address(zr), address(spender)), 0);
    }

    /// @notice The change's approval to the Portal stays standing, so a later spend sets no new slot,
    ///         and the Portal still takes exactly the change.
    function testSpendLeavesAStandingPortalApproval() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, 5 * ONE, payee);
        alternate.mint(address(zr), 10 * ONE);
        _deliverSpend(zr, 10 * ONE, 6 * ONE, 0);
        assertGt(alternate.allowance(address(zr), address(portalA)), type(uint128).max);

        alternate.mint(address(zr), 10 * ONE);
        _deliverSpend(zr, 10 * ONE, 6 * ONE, 0);
        assertEq(portalA.lastAmount(), 5 * ONE);
        assertEq(alternate.balanceOf(address(zr)), 0);
    }

    /// @notice Anyone may set the router's standing approval to its own Zone's Portal ahead of the
    ///         first spend.
    function testWarmApprovesTheZonePortal() public {
        ZoneRouter zr = _spendRouter();
        vm.prank(makeAddr("anyone"));
        zr.warm(address(alternate));
        assertEq(alternate.allowance(address(zr), address(portalA)), type(uint256).max);
    }

    /// @notice An Earn-only router cannot be warmed, so it never holds a standing Portal approval.
    function testWarmSetsAnEarnOnlyRoutersPortalApproval() public {
        ZoneRouter zr = _earnRouter(false);
        zr.warm(address(alternate));
        assertEq(alternate.allowance(address(zr), address(portalA)), type(uint256).max);
    }

    function testSpendUsingEverythingReturnsNothing() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, 3 * ONE, payee);
        alternate.mint(address(zr), 3 * ONE);
        uint256 depositsBefore = portalA.depositCount();
        _deliverSpend(zr, 3 * ONE, 3 * ONE, 0);
        assertEq(portalA.depositCount(), depositsBefore);
        _assertEmpty(zr);
    }

    /// @notice The cardholder's maxInput bounds what any spender, or a handler behind it, can take: the
    ///         router sends exactly maxInput and grants no allowance to pull more.
    function testSpenderCannotTakeMoreThanMaxInput() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.PullMore, 0, payee);
        _expectSpendRevert(zr, 10 * ONE, 4 * ONE, bytes(""));
    }

    function testSpenderThatKeepsInputCountsOnlyWithinMaxInput() public {
        // Keeping unused input is bounded by the transfer: the spender got maxInput and the rest returns.
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.KeepInput, ONE, payee);
        alternate.mint(address(zr), 10 * ONE);
        _deliverSpend(zr, 10 * ONE, 4 * ONE, 0);
        assertEq(portalA.lastAmount(), 6 * ONE);
        _assertEmpty(zr);
    }

    function testSettlementThatUsesNothingOrHandsBackExtraReverts() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, 0, payee);
        _expectSpendRevert(zr, ONE, ONE, abi.encodeWithSelector(ZoneRouter.InvalidSpend.selector));

        spender.configure(MockSpender.Behavior.HandBackExtra, 0, payee);
        _expectSpendRevert(zr, ONE, ONE, abi.encodeWithSelector(ZoneRouter.InvalidSpend.selector));
    }

    function testSpendRejectsUnknownSpenderAndBadMaxInput() public {
        ZoneRouter zr = _spendRouter();
        MockSpender stranger = new MockSpender();
        alternate.mint(address(zr), ONE);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.UnknownSpender.selector);
        zr.onWithdrawalReceived(
            ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), _spend(address(stranger), ONE, 0)
        );

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.InvalidMaxInput.selector);
        zr.onWithdrawalReceived(
            ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), _spend(address(spender), 0, 0)
        );

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.InvalidMaxInput.selector);
        zr.onWithdrawalReceived(
            ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), _spend(address(spender), ONE + 1, 0)
        );
    }

    function testSpendCapsTheDepositFee() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, ONE, payee);
        portalA.setDepositFee(100);
        _expectSpendRevert(
            zr, 2 * ONE, ONE, abi.encodeWithSelector(ZoneRouter.DepositFeeTooHigh.selector, uint128(100))
        );
    }

    /// @dev The router reads callback members in place, so the callback data must end the call's calldata:
    ///      a callback with a partial trailing word, or calldata running past it, bounces.
    function testSpendCallbackDataMustEndTheCalldata() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, ONE, payee);
        alternate.mint(address(zr), 2 * ONE);
        bytes memory valid = _spend(address(spender), ONE, 0);

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.BadFlow.selector);
        zr.onWithdrawalReceived(
            ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), bytes.concat(valid, hex"00")
        );

        bytes memory call = abi.encodeCall(
            zr.onWithdrawalReceived, (ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), valid)
        );
        vm.prank(ZONE_MESSENGER_ADDRESS);
        (bool ok, bytes memory reason) = address(zr).call(bytes.concat(call, bytes32(0)));
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSelector(ZoneRouter.BadFlow.selector));

        vm.prank(ZONE_MESSENGER_ADDRESS);
        (ok,) = address(zr).call(call);
        assertTrue(ok);
        assertEq(alternate.balanceOf(payee), ONE);
    }

    /// @notice The Portal itself refuses a change return it cannot take (a token whose deposits are inactive,
    ///         or a paused Portal), and that refusal rolls back the spender's payment with the whole callback.
    function testSpendChangeThePortalRefusesRollsBackTheSpend() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, ONE, payee);
        portalA.setToken(address(alternate), true, false);
        _expectSpendRevert(zr, 2 * ONE, ONE, bytes("TOKEN_DISABLED"));
        // The ZonePortal's depositEncrypted reverts while it is paused.
        portalA.setToken(address(alternate), true, true);
        vm.mockCallRevert(address(portalA), abi.encodeWithSelector(IZonePortal.depositEncrypted.selector), "PAUSED");
        _expectSpendRevert(zr, 2 * ONE, ONE, bytes("PAUSED"));
        vm.clearMockedCalls();

        portalA.setDepositFee(100);
        _expectSpendRevert(
            zr, 2 * ONE, ONE, abi.encodeWithSelector(ZoneRouter.DepositFeeTooHigh.selector, uint128(100))
        );
    }

    /// @notice A fee raised while the spender runs is caught when the change returns, not only before.
    function testSpendRechecksTheDepositFeeAfterTheSpenderRuns() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.RaiseFee, ONE, payee);
        spender.configureFee(feePortal, 100);
        _expectSpendRevert(
            zr, 2 * ONE, ONE, abi.encodeWithSelector(ZoneRouter.DepositFeeTooHigh.selector, uint128(100))
        );
    }

    /// @notice With maxInput equal to the amount, the return is checked only when there is change.
    function testSpendOfTheWholeAmountNeedsNoReturn() public {
        ZoneRouter zr = _spendRouter();
        portalA.setToken(address(alternate), true, false);
        spender.configure(MockSpender.Behavior.Pay, 2 * ONE, payee);
        alternate.mint(address(zr), 2 * ONE);
        _deliverSpend(zr, 2 * ONE, 2 * ONE, 0);
        assertEq(alternate.balanceOf(payee), 2 * ONE);

        spender.configure(MockSpender.Behavior.Pay, ONE, payee);
        _expectSpendRevert(zr, 2 * ONE, 2 * ONE, bytes("TOKEN_DISABLED"));
    }

    /// @notice Change below the Portal's minimum deposit (deposit fee plus bounce-back reserve) reverts in the
    ///         Portal's depositEncrypted; change at the minimum returns, less the deposit fee.
    function testSpendChangeMustCoverThePortalMinimum() public {
        ZoneRouter zr = _spendRouter();
        feePortal.setDepositFee(100);
        feePortal.setBouncebackFee(50);
        spender.configure(MockSpender.Behavior.Pay, 10 * ONE - 149, payee);
        alternate.mint(address(zr), 10 * ONE);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouterMockPortal.DepositTooSmall.selector);
        zr.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(alternate),
            uint128(10 * ONE),
            _spend(address(spender), 10 * ONE, 100)
        );

        spender.configure(MockSpender.Behavior.Pay, 10 * ONE - 150, payee);
        _deliverSpend(zr, 10 * ONE, 10 * ONE, 100);
        assertEq(alternate.balanceOf(address(portalA)), 50);
        assertEq(alternate.balanceOf(feePortal.admin()), 100);
        assertEq(feePortal.lastAmount(), 50);
        _assertEmpty(zr);
    }

    /// @notice The Portal deducts its deposit fee from the change, within the sender's cap.
    function testSpendChangePaysTheDepositFee() public {
        ZoneRouter zr = _spendRouter();
        feePortal.setDepositFee(100);
        spender.configure(MockSpender.Behavior.Pay, 5 * ONE, payee);
        alternate.mint(address(zr), 10 * ONE);
        vm.expectEmit(true, true, false, true, address(zr));
        emit ZoneRouter.Spent(
            address(spender), address(alternate), 5 * ONE, 5 * ONE, _nextDepositHash(address(alternate), 5 * ONE)
        );
        _deliverSpend(zr, 10 * ONE, 6 * ONE, 100);
        assertEq(feePortal.lastAmount(), 5 * ONE - 100);
        assertEq(alternate.balanceOf(feePortal.admin()), 100);
        _assertEmpty(zr);
    }

    /// @notice A spend that uses everything returns nothing, so the Portal's fees and minimum do not apply.
    function testSpendWithoutChangeIgnoresThePortalFees() public {
        ZoneRouter zr = _spendRouter();
        feePortal.setDepositFee(100);
        feePortal.setBouncebackFee(50);
        spender.configure(MockSpender.Behavior.Pay, ONE, payee);
        alternate.mint(address(zr), ONE);
        _deliverSpend(zr, ONE, ONE, 0);
        assertEq(alternate.balanceOf(payee), ONE);
        _assertEmpty(zr);
    }

    /// @notice The largest real Spend callbacks, a SendSpender send and a 9-word card spend with the Portal's
    ///         64-byte ciphertext, fit the outbox's 1,024-byte callback limit.
    function testLargestSpendCallbacksFitTheOutboxLimit() public view {
        bytes memory send = abi.encode(
            SendSpender.Send({
                to: payee, token: address(alternate), amount: type(uint128).max, vault: address(earnVaultA), ref: ""
            })
        );
        // abi.encode(CardSpend) in cards/: nine static words.
        bytes memory cardSpend = new bytes(9 * 32);
        uint256 sendSize = _spendWith(send).length;
        uint256 cardSize = _spendWith(cardSpend).length;
        assertEq(send.length, 5 * 32);
        assertEq(sendSize, 768);
        assertEq(cardSize, 896);
        assertLe(sendSize, 1024);
        assertLe(cardSize, 1024);
    }

    function testSpendRejectsReentryFromSpender() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Reenter, 0, payee);
        _expectSpendRevert(zr, ONE, ONE, abi.encodeWithSelector(ZoneRouter.ReentrantCall.selector));
    }

    function testSpendOnlyFromMessengerZoneAndPortal() public {
        ZoneRouter zr = _spendRouter();
        alternate.mint(address(zr), ONE);
        bytes memory data = _spend(address(spender), ONE, 0);
        vm.expectRevert(ZoneRouter.NotZoneMessenger.selector);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), data);

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.WrongSourceZone.selector);
        zr.onWithdrawalReceived(ZONE_B, address(portalB), bytes32(0), address(alternate), uint128(ONE), data);

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.InvalidSourcePortal.selector);
        zr.onWithdrawalReceived(ZONE_A, address(portalB), bytes32(0), address(alternate), uint128(ONE), data);
    }

    function testFuzzSpendNeverTakesMoreThanMaxInput(uint96 amount, uint96 maxInput, uint96 use) public {
        amount = uint96(bound(amount, 1, 1e12));
        maxInput = uint96(bound(maxInput, 1, amount));
        use = uint96(bound(use, 1, maxInput));
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, use, payee);
        alternate.mint(address(zr), amount);
        _deliverSpend(zr, amount, maxInput, 0);
        assertEq(alternate.balanceOf(payee), use);
        assertEq(alternate.balanceOf(address(portalA)), amount - use);
        _assertEmpty(zr);
    }

    // ---------------------------------------------------------------------------------------------
    // Spender lists
    // ---------------------------------------------------------------------------------------------

    /// @notice `spenders` lists a mode's spenders in order and `isSpender` accepts exactly them, for every
    ///         list size: none (no Spend), the four held inline, and those past the fourth.
    function testSpenderListsOfEverySize() public {
        address stranger = address(new MockSpender());
        ZoneRouter earnOnly = _earnRouter(false);
        assertEq(earnOnly.spenders().length, 0);
        assertFalse(earnOnly.isSpender(stranger));
        assertFalse(earnOnly.isSpender(address(0)));

        for (uint256 n = 1; n <= 6; n++) {
            ZoneRouter.Mode memory mode = _spendMode();
            mode.spenders = new address[](n);
            for (uint256 i = 0; i < n; i++) {
                mode.spenders[i] = address(new MockSpender());
            }
            ZoneRouter zr = ZoneRouter(factory.deploy(mode));

            assertEq(zr.spenders(), mode.spenders);
            for (uint256 i = 0; i < n; i++) {
                assertTrue(zr.isSpender(mode.spenders[i]), "listed");
            }
            assertFalse(zr.isSpender(stranger), "stranger");
            assertFalse(zr.isSpender(address(0)), "zero");
        }
    }

    /// @notice A spender past the fourth, held in storage, settles a spend like an inline one, and an unlisted
    ///         spender is still refused.
    function testSpenderPastTheFourthSettlesASpend() public {
        ZoneRouter.Mode memory mode = _spendMode();
        mode.spenders = new address[](5);
        for (uint256 i = 0; i < 4; i++) {
            mode.spenders[i] = address(new MockSpender());
        }
        mode.spenders[4] = address(spender);
        ZoneRouter zr = ZoneRouter(factory.deploy(mode));
        spender.configure(MockSpender.Behavior.Pay, ONE, payee);
        alternate.mint(address(zr), 2 * ONE);
        _deliverSpend(zr, 2 * ONE, ONE, 0);
        assertEq(alternate.balanceOf(payee), ONE);
        assertEq(portalA.lastAmount(), ONE);
        _assertEmpty(zr);

        MockSpender stranger = new MockSpender();
        alternate.mint(address(zr), ONE);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.UnknownSpender.selector);
        zr.onWithdrawalReceived(
            ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(ONE), _spend(address(stranger), ONE, 0)
        );
    }

    // ---------------------------------------------------------------------------------------------
    // Change returns
    // ---------------------------------------------------------------------------------------------

    /// @notice A Portal allowance that already covers the change is used as it is, not raised to the maximum.
    function testSpendUsesAPortalAllowanceThatCoversTheChange() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, 5 * ONE, payee);
        alternate.mint(address(zr), 10 * ONE);
        vm.prank(address(zr));
        alternate.approve(address(portalA), 5 * ONE);

        _deliverSpend(zr, 10 * ONE, 6 * ONE, 0);
        assertEq(portalA.lastAmount(), 5 * ONE);
        assertEq(alternate.allowance(address(zr), address(portalA)), 0);
        _assertEmpty(zr);
    }

    /// @notice After returning change the router must hold nothing: a Portal that queues the deposit without
    ///         taking the change leaves it a balance, and the callback reverts.
    function testSpendRevertsWhenTheChangeStaysWithTheRouter() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, ONE, payee);
        vm.mockCall(
            address(portalA),
            abi.encodeWithSelector(IZonePortal.depositEncrypted.selector),
            abi.encode(bytes32(uint256(1)))
        );
        _expectSpendRevert(zr, 2 * ONE, ONE, abi.encodeWithSelector(ZoneRouter.ResidualBalance.selector));
        vm.clearMockedCalls();
    }

    /// @notice The tuple's head may end the callback data: the router requires only that the head fits, and
    ///         member offsets relative to the tuple may point back to tails placed before it.
    function testSpendTupleHeadMayEndTheCallbackData() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(MockSpender.Behavior.Pay, ONE, payee);
        alternate.mint(address(zr), 2 * ONE);
        bytes memory data = _headLast(_spend(address(spender), ONE, 0), 5, 3, 4);
        assertEq(_word(data, data.length - 5 * 32), uint256(ZoneRouter.Op.Spend));

        vm.prank(ZONE_MESSENGER_ADDRESS);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(alternate), uint128(2 * ONE), data);
        assertEq(alternate.balanceOf(payee), ONE);
        assertEq(portalA.lastAmount(), ONE);
        assertEq(portalA.lastRefundRecipient(), refundRecipient);
        _assertEmpty(zr);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _earnMode(bool withSpend) internal view returns (ZoneRouter.Mode memory mode) {
        mode.zoneId = ZONE_A;
        mode.enabledOps = withSpend ? uint8(7) : uint8(3);
        mode.earnVault = address(earnVaultA);
        mode.privateAsset = address(alternate);
        mode.pool = address(pool);
        mode.customerId = CUSTOMER_ID;
        mode.spenders = new address[](withSpend ? 1 : 0);
        if (withSpend) mode.spenders[0] = address(spender);
    }

    function _spendMode() internal view returns (ZoneRouter.Mode memory mode) {
        mode.zoneId = ZONE_A;
        mode.enabledOps = uint8(1 << 2);
        mode.spenders = new address[](1);
        mode.spenders[0] = address(spender);
    }

    function _earnRouter(bool withSpend) internal returns (ZoneRouter zr) {
        zr = ZoneRouter(factory.deploy(_earnMode(withSpend)));
        pool.setTakerAllowed(address(zr), true);
        pool.setRecipientAllowed(address(zr), true);
    }

    function _spendRouter() internal returns (ZoneRouter) {
        return ZoneRouter(factory.deploy(_spendMode()));
    }

    function _spend(address spender_, uint256 maxInput, uint128 maxDepositFee) internal view returns (bytes memory) {
        return abi.encode(
            ZoneRouter.SpendData({
                op: ZoneRouter.Op.Spend,
                spender: spender_,
                maxInput: uint128(maxInput),
                spenderData: hex"",
                zoneReturn: ZoneRouter.SpendReturn({
                    keyIndex: 1, encrypted: _encrypted(), refundRecipient: refundRecipient, maxDepositFee: maxDepositFee
                })
            })
        );
    }

    /// @dev Spend callback data around `spenderData` with the Portal's real 64-byte ciphertext.
    function _spendWith(bytes memory spenderData) internal view returns (bytes memory) {
        EncryptedDepositPayload memory encrypted = _encrypted();
        encrypted.ciphertext = new bytes(64);
        return abi.encode(
            ZoneRouter.SpendData({
                op: ZoneRouter.Op.Spend,
                spender: address(spender),
                maxInput: type(uint128).max,
                spenderData: spenderData,
                zoneReturn: ZoneRouter.SpendReturn({
                    keyIndex: 1, encrypted: encrypted, refundRecipient: refundRecipient, maxDepositFee: 0
                })
            })
        );
    }

    /// @dev The hash `portalA` returns for its next deposit of `amount` of `token`.
    function _nextDepositHash(address token, uint256 amount) internal view returns (bytes32) {
        return keccak256(abi.encode(address(portalA), token, amount, portalA.depositCount() + 1));
    }

    function _deliverSpend(ZoneRouter zr, uint256 amount, uint256 maxInput, uint128 maxDepositFee) internal {
        vm.prank(ZONE_MESSENGER_ADDRESS);
        zr.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(alternate),
            uint128(amount),
            _spend(address(spender), maxInput, maxDepositFee)
        );
    }

    /// @dev A rejected spend moves nothing: the payee, Zone and spender balances are unchanged and the
    ///      router holds exactly the delivered input, with no allowance left.
    function _expectSpendRevert(ZoneRouter zr, uint256 amount, uint256 maxInput, bytes memory reason) internal {
        alternate.mint(address(zr), amount);
        uint256 payeeBefore = alternate.balanceOf(payee);
        uint256 spenderBefore = alternate.balanceOf(address(spender));
        uint256 depositsBefore = portalA.depositCount();
        vm.prank(ZONE_MESSENGER_ADDRESS);
        if (reason.length == 0) vm.expectRevert();
        else vm.expectRevert(reason);
        zr.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(alternate),
            uint128(amount),
            _spend(address(spender), maxInput, 0)
        );
        assertEq(alternate.balanceOf(payee), payeeBefore);
        assertEq(alternate.balanceOf(address(spender)), spenderBefore);
        assertEq(portalA.depositCount(), depositsBefore);
        assertEq(alternate.balanceOf(address(zr)), amount);
        assertEq(alternate.allowance(address(zr), address(spender)), 0);
        // Clear the undelivered input so later cases start empty.
        vm.prank(address(zr));
        alternate.transfer(address(0xdead), amount);
    }

    function _assertEmpty(ZoneRouter zr) internal view {
        MemoMockToken[3] memory tokens = [alternate, assetA, earnA];
        for (uint256 i = 0; i < tokens.length; i++) {
            assertEq(tokens[i].balanceOf(address(zr)), 0);
            // A spend leaves its standing approval to the Portal (less what deposits used); nothing else.
            uint256 portalAllowance = tokens[i].allowance(address(zr), address(portalA));
            assertTrue(portalAllowance == 0 || portalAllowance > type(uint128).max, "portal allowance");
            assertEq(tokens[i].allowance(address(zr), address(spender)), 0);
            _assertStandingOrNone(tokens[i].allowance(address(zr), address(earnVaultA)));
            _assertStandingOrNone(tokens[i].allowance(address(zr), address(pool)));
        }
    }

    /// @dev An immutable spender's allowance is either none or a standing maximum, never a leftover amount.
    function _assertStandingOrNone(uint256 allowance) internal pure {
        assertTrue(allowance == 0 || allowance == type(uint256).max, "standing allowance");
    }

    /// @dev Moves the tuple head of `headWords` words in abi-encoded `data` behind its tails, so the head ends the
    ///      data, and rebases the two dynamic members' offsets (head words `a` and `b`) onto the moved tails.
    function _headLast(bytes memory data, uint256 headWords, uint256 a, uint256 b)
        internal
        pure
        returns (bytes memory moved)
    {
        uint256 head = headWords * 32;
        uint256 tails = data.length - 32 - head;
        moved = new bytes(data.length);
        _setWord(moved, 0, 32 + tails);
        for (uint256 i = 0; i < tails; i += 32) {
            _setWord(moved, 32 + i, _word(data, 32 + head + i));
        }
        for (uint256 i = 0; i < headWords; i++) {
            uint256 value = _word(data, 32 + i * 32);
            // Offsets run backwards from the moved head, wrapping as two's complement.
            if (i == a || i == b) {
                unchecked {
                    value -= head + tails;
                }
            }
            _setWord(moved, 32 + tails + i * 32, value);
        }
    }

    function _word(bytes memory data, uint256 at) internal pure returns (uint256 value) {
        assembly {
            value := mload(add(add(data, 32), at))
        }
    }

    function _setWord(bytes memory data, uint256 at, uint256 value) internal pure {
        assembly {
            mstore(add(add(data, 32), at), value)
        }
    }
}
