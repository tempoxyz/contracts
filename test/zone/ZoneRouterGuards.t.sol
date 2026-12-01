// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Test-only mocks use simple ERC-20 calls and bounded uint128 fixtures.
// forge-lint: disable-start(erc20-unchecked-transfer,unsafe-typecast)

import { ZoneRouter } from "../../src/zone/ZoneRouter.sol";
import { ISpender } from "../../src/interfaces/zone/ISpender.sol";
import { ZONE_MESSENGER_ADDRESS } from "../../src/interfaces/external/tempo/IZone.sol";
import { SingleZoneEarnRouter } from "../../src/earn/router/SingleZoneEarnRouter.sol";
import { EarnRouterTestBase, IRouterPropAMMPool } from "../earn/helpers/EarnRouterTestBase.sol";
import { MemoMockToken } from "../earn/helpers/PropAMMEngineMocks.sol";
import { HostileEarnVault, MessengerRelay } from "../earn/router/RouterHostileMocks.sol";

/// @dev A token whose balances anyone may move, as a token with an issuer clawback allows: a spender can
///      take more from the router than the router sent it. Its `transfer` can also be made to revert without
///      data or to return false without moving anything.
contract ClawbackToken is MemoMockToken {
    enum TransferMode {
        Normal,
        Revert,
        ReturnFalse
    }

    TransferMode public transferMode;

    constructor() MemoMockToken("Clawback USD", "CUSD", 6) { }

    function claw(address from, address to, uint256 amount) external {
        _transfer(from, to, amount);
    }

    function setTransferMode(TransferMode mode) external {
        transferMode = mode;
    }

    function transfer(address to, uint256 value) external override returns (bool) {
        if (transferMode == TransferMode.Revert) revert();
        if (transferMode == TransferMode.ReturnFalse) return false;
        _transfer(msg.sender, to, value);
        return true;
    }
}

/// @dev Pays `use` of its input to `payee`, hands the rest back, then claws `extra` more from the router;
///      or, armed, calls the router back through the messenger and records the outcome.
contract ClawingSpender is ISpender {
    uint256 public use;
    uint256 public extra;
    address public payee;

    bytes public reentryCall;
    bool public reentered;
    bool public reentryOk;
    bytes public reentryResult;

    function configure(uint256 use_, uint256 extra_, address payee_) external {
        use = use_;
        extra = extra_;
        payee = payee_;
    }

    function armReentry(bytes calldata data) external {
        reentryCall = data;
    }

    function spendFrom(address token, uint256 maxInput, bytes calldata) external {
        if (reentryCall.length != 0) {
            reentered = true;
            (reentryOk, reentryResult) = MessengerRelay(ZONE_MESSENGER_ADDRESS).relay(msg.sender, reentryCall);
        }
        MemoMockToken(token).transfer(payee, use);
        MemoMockToken(token).transfer(msg.sender, maxInput - use);
        if (extra != 0) ClawbackToken(token).claw(msg.sender, payee, extra);
    }
}

/// @dev ZoneRouter's own checks against spenders, tokens and EarnVaults that misbehave, and against bindings
///      no honest deployment produces.
contract ZoneRouterGuardsTest is EarnRouterTestBase {
    ClawbackToken internal token;
    ClawingSpender internal spender;
    HostileEarnVault internal hostile;
    address internal payee = makeAddr("payee");

    function setUp() public override {
        super.setUp();
        token = new ClawbackToken();
        portalA.setToken(address(token), true, true);
        spender = new ClawingSpender();
        hostile = new HostileEarnVault(address(assetA), address(earnA));
    }

    // ---------------------------------------------------------------------------------------------
    // Spend
    // ---------------------------------------------------------------------------------------------

    /// @dev However a spender and the token move the router's balance, the router never ends a callback down by
    ///      more than `maxInput`: a larger debit reverts, and anything else returns the rest to the Zone.
    function testFuzzSpendNeverDebitsMoreThanMaxInput(uint96 amount, uint96 maxInput, uint96 use, uint96 extra) public {
        amount = uint96(bound(amount, 1, 1e15));
        maxInput = uint96(bound(maxInput, 1, amount));
        use = uint96(bound(use, 0, maxInput));
        extra = uint96(bound(extra, 0, amount - use));
        ZoneRouter zr = _spendRouter();
        spender.configure(use, extra, payee);
        uint256 used = uint256(use) + extra;

        token.mint(address(zr), amount);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        if (used == 0 || used > maxInput) vm.expectRevert(ZoneRouter.InvalidSpend.selector);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(token), amount, _spend(maxInput));

        if (used == 0 || used > maxInput) {
            assertEq(token.balanceOf(address(zr)), amount);
            assertEq(token.balanceOf(payee), 0);
            assertEq(token.balanceOf(address(portalA)), 0);
        } else {
            assertEq(token.balanceOf(address(zr)), 0);
            assertEq(token.balanceOf(payee), used);
            assertEq(token.balanceOf(address(portalA)), amount - used);
        }
    }

    function testSpendRejectsADebitAboveMaxInput() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(4 * ONE, 1, payee);
        token.mint(address(zr), 10 * ONE);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.InvalidSpend.selector);
        zr.onWithdrawalReceived(
            ZONE_A, address(portalA), bytes32(0), address(token), uint128(10 * ONE), _spend(4 * ONE)
        );
        assertEq(token.balanceOf(address(zr)), 10 * ONE);
    }

    /// @dev Callback data whose op word or tuple head lies past its end is BadFlow, never read as zeros: a
    ///      zero op would otherwise surface as a disabled Deposit, and a missing head as some later failure.
    function testCallbackWhoseTupleDoesNotFitIsBadFlow() public {
        ZoneRouter zr = _spendRouter();
        token.mint(address(zr), ONE);
        bytes[4] memory malformed = [
            abi.encode(uint256(1) << 64),
            abi.encode(uint256(64), uint256(0)),
            abi.encode(uint256(40), uint256(0)),
            abi.encode(uint256(32), uint256(ZoneRouter.Op.Spend))
        ];
        for (uint256 i = 0; i < malformed.length; i++) {
            vm.prank(ZONE_MESSENGER_ADDRESS);
            vm.expectRevert(ZoneRouter.BadFlow.selector);
            zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(token), uint128(ONE), malformed[i]);
        }

        _useHostileRouter();
        assetA.mint(address(router), ONE);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.BadFlow.selector);
        router.onWithdrawalReceived(
            ZONE_A, address(portalA), bytes32(0), address(assetA), uint128(ONE), abi.encode(uint256(32), uint256(0))
        );
    }

    function testSpendRejectsATokenTransferThatFailsOrReturnsFalse() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(ONE, 0, payee);
        token.mint(address(zr), 2 * ONE);

        token.setTransferMode(ClawbackToken.TransferMode.Revert);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.TokenCallFailed.selector);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(token), uint128(2 * ONE), _spend(ONE));

        token.setTransferMode(ClawbackToken.TransferMode.ReturnFalse);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.TokenCallFalse.selector);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(token), uint128(2 * ONE), _spend(ONE));

        token.setTransferMode(ClawbackToken.TransferMode.Normal);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(token), uint128(2 * ONE), _spend(ONE));
        assertEq(token.balanceOf(payee), ONE);
        assertEq(token.balanceOf(address(zr)), 0);
    }

    function testSpendRequiresARefundRecipient() public {
        ZoneRouter zr = _spendRouter();
        spender.configure(ONE, 0, payee);
        token.mint(address(zr), 2 * ONE);
        bytes memory data = abi.encode(
            ZoneRouter.SpendData({
                op: ZoneRouter.Op.Spend,
                spender: address(spender),
                maxInput: uint128(ONE),
                spenderData: hex"",
                zoneReturn: ZoneRouter.SpendReturn({
                    keyIndex: 1, encrypted: _encrypted(), refundRecipient: address(0), maxDepositFee: 0
                })
            })
        );
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.ZeroAddress.selector);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(token), uint128(2 * ONE), data);
        assertEq(token.balanceOf(address(zr)), 2 * ONE);
        assertEq(token.balanceOf(payee), 0);
    }

    /// @dev The spender calls the router back as the messenger: the lock refuses the inner call.
    function testSpendRefusesReentryThroughTheMessenger() public {
        vm.etch(ZONE_MESSENGER_ADDRESS, address(new MessengerRelay()).code);
        ZoneRouter zr = _spendRouter();
        spender.configure(ONE, 0, payee);
        token.mint(address(zr), 2 * ONE);
        spender.armReentry(
            abi.encodeCall(
                zr.onWithdrawalReceived,
                (ZONE_A, address(portalA), bytes32(0), address(token), uint128(ONE), _spend(ONE))
            )
        );

        vm.prank(ZONE_MESSENGER_ADDRESS);
        zr.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(token), uint128(2 * ONE), _spend(ONE));

        assertTrue(spender.reentered());
        assertFalse(spender.reentryOk());
        assertEq(spender.reentryResult(), abi.encodeWithSelector(ZoneRouter.ReentrantCall.selector));
        assertEq(token.balanceOf(payee), ONE);
        assertEq(token.balanceOf(address(portalA)), ONE);
        assertEq(token.balanceOf(address(zr)), 0);
    }

    // ---------------------------------------------------------------------------------------------
    // Earn ops against a misbehaving EarnVault
    // ---------------------------------------------------------------------------------------------

    function testConstructorRejectsInvalidEarnBindings() public {
        address pool = address(_routerPool(address(alternate), address(assetA)));

        ZoneRouter.Mode memory mode = _convertingMode(pool);
        mode.earnVault = address(0);
        vm.expectRevert(ZoneRouter.InvalidEarnVault.selector);
        this.deployZoneRouter(mode);
        mode.earnVault = makeAddr("vault without code");
        vm.expectRevert(ZoneRouter.InvalidEarnVault.selector);
        this.deployZoneRouter(mode);

        mode = _convertingMode(pool);
        mode.privateAsset = address(0);
        vm.expectRevert(ZoneRouter.InvalidPrivateAsset.selector);
        this.deployZoneRouter(mode);
        mode.privateAsset = address(earnA);
        vm.expectRevert(ZoneRouter.InvalidPrivateAsset.selector);
        this.deployZoneRouter(mode);

        // A router that needs no conversion binds no pool and no customer ID.
        mode = _convertingMode(pool);
        mode.privateAsset = address(assetA);
        vm.expectRevert(ZoneRouter.InvalidPrivateAsset.selector);
        this.deployZoneRouter(mode);
        mode.pool = address(0);
        vm.expectRevert(ZoneRouter.InvalidPrivateAsset.selector);
        this.deployZoneRouter(mode);

        // A converting router needs a pool with code and a customer ID.
        mode = _convertingMode(address(0));
        vm.expectRevert(ZoneRouter.InvalidPool.selector);
        this.deployZoneRouter(mode);
        mode.pool = makeAddr("pool without code");
        vm.expectRevert(ZoneRouter.InvalidPool.selector);
        this.deployZoneRouter(mode);
        mode = _convertingMode(pool);
        mode.customerId = bytes32(0);
        vm.expectRevert(ZoneRouter.InvalidCustomerId.selector);
        this.deployZoneRouter(mode);

        this.deployZoneRouter(_convertingMode(pool));
    }

    /// @dev A minimum above the input fails before the pool is asked: a paused pool's own error never surfaces.
    function testConversionMinimumAboveTheInputFailsBeforeThePool() public {
        IRouterPropAMMPool pool = _routerPool(address(alternate), address(assetA));
        router = SingleZoneEarnRouter(address(new ZoneRouter(_convertingMode(address(pool)))));
        pool.setTakerAllowed(address(router), true);
        pool.setRecipientAllowed(address(router), true);
        pool.pause();
        _expectDepositRevert(ONE + 1, 0, abi.encodeWithSelector(ZoneRouter.InsufficientOutput.selector));
    }

    function testConstructorRequiresAVaultWithBothTokens() public {
        hostile.setTokens(address(0), address(earnA));
        vm.expectRevert(ZoneRouter.InvalidEarnVault.selector);
        this.deployZoneRouter(_hostileMode());

        hostile.setTokens(address(assetA), address(0));
        vm.expectRevert(ZoneRouter.InvalidEarnVault.selector);
        this.deployZoneRouter(_hostileMode());
    }

    function testRedeemRejectsVaultAssetsBelowTheMinimum() public {
        _useHostileRouter();
        _deposit(2 * ONE, 2 * ONE, 2 * ONE);
        portalA.release(address(earnA), address(router), ONE);
        hostile.setMode(HostileEarnVault.Mode.PayShort);
        uint256 deposits = portalA.depositCount();

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.InsufficientOutput.selector);
        router.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(earnA),
            uint128(ONE),
            _callback(SingleZoneEarnRouter.Flow.Redeem, uint128(ONE), 0, 0)
        );
        assertEq(earnA.balanceOf(address(router)), ONE);
        assertEq(portalA.depositCount(), deposits);
    }

    function testDepositRejectsEarnSharesBelowTheMinimum() public {
        _useHostileRouter();
        hostile.setMode(HostileEarnVault.Mode.PayShort);
        _expectDepositRevert(ONE, ONE, abi.encodeWithSelector(ZoneRouter.InsufficientOutput.selector));
    }

    function testDepositRejectsEarnSharesAboveUint128() public {
        _useHostileRouter();
        hostile.setMode(HostileEarnVault.Mode.PayHuge);
        _expectDepositRevert(ONE, ONE, abi.encodeWithSelector(ZoneRouter.AmountOverflow.selector));
    }

    function testRedeemRejectsOutputAboveUint128() public {
        _useHostileRouter();
        _deposit(ONE, ONE, ONE);
        portalA.release(address(earnA), address(router), ONE);
        hostile.setMode(HostileEarnVault.Mode.PayHuge);

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(ZoneRouter.AmountOverflow.selector);
        router.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(earnA),
            uint128(ONE),
            _callback(SingleZoneEarnRouter.Flow.Redeem, uint128(ONE), 0, uint128(ONE))
        );
        assertEq(earnA.balanceOf(address(router)), ONE);
    }

    function testEarnOpRefusesReentryThroughTheMessenger() public {
        vm.etch(ZONE_MESSENGER_ADDRESS, address(new MessengerRelay()).code);
        _useHostileRouter();
        assetA.mint(address(router), ONE);
        hostile.armReentry(
            address(router),
            abi.encodeCall(
                router.onWithdrawalReceived,
                (
                    ZONE_A,
                    address(portalA),
                    bytes32(0),
                    address(assetA),
                    uint128(ONE),
                    _callback(SingleZoneEarnRouter.Flow.Deposit, uint128(ONE), uint128(ONE), 0)
                )
            )
        );
        hostile.setMode(HostileEarnVault.Mode.Reenter);

        _deposit(ONE, ONE, ONE);
        assertTrue(hostile.reentered());
        assertFalse(hostile.reentryOk());
        assertEq(hostile.reentryResult(), abi.encodeWithSelector(ZoneRouter.ReentrantCall.selector));
        assertEq(portalA.depositCount(), 1);
        assertEq(assetA.balanceOf(address(router)), ONE);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _spendRouter() internal returns (ZoneRouter) {
        ZoneRouter.Mode memory mode;
        mode.zoneId = ZONE_A;
        mode.enabledOps = uint8(1 << 2);
        mode.spenders = new address[](1);
        mode.spenders[0] = address(spender);
        return new ZoneRouter(mode);
    }

    /// @dev Earn ops over the hostile vault, whose private asset is its vault asset.
    function _hostileMode() internal view returns (ZoneRouter.Mode memory mode) {
        mode.zoneId = ZONE_A;
        mode.enabledOps = uint8(3);
        mode.earnVault = address(hostile);
        mode.privateAsset = address(assetA);
    }

    function _convertingMode(address pool) internal view returns (ZoneRouter.Mode memory mode) {
        mode.zoneId = ZONE_A;
        mode.enabledOps = uint8(3);
        mode.earnVault = address(earnVaultA);
        mode.privateAsset = address(alternate);
        mode.pool = pool;
        mode.customerId = CUSTOMER_ID;
    }

    /// @dev Points the base helpers, which speak SingleZoneEarnRouter's ABI, at a router over the hostile vault.
    function _useHostileRouter() internal {
        router = SingleZoneEarnRouter(address(new ZoneRouter(_hostileMode())));
    }

    function _spend(uint256 maxInput) internal view returns (bytes memory) {
        return abi.encode(
            ZoneRouter.SpendData({
                op: ZoneRouter.Op.Spend,
                spender: address(spender),
                maxInput: uint128(maxInput),
                spenderData: hex"",
                zoneReturn: ZoneRouter.SpendReturn({
                    keyIndex: 1, encrypted: _encrypted(), refundRecipient: refundRecipient, maxDepositFee: 0
                })
            })
        );
    }

    /// @dev Deploys through an external call, so `vm.expectRevert` checks this one construction and the test
    ///      goes on to the next case.
    function deployZoneRouter(ZoneRouter.Mode calldata mode) external returns (address) {
        return address(new ZoneRouter(mode));
    }
}
