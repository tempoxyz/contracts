// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Test fixtures use bounded uint128 amounts.
// forge-lint: disable-start(unsafe-typecast)

import { ZONE_MESSENGER_ADDRESS } from "../../../src/interfaces/external/tempo/IZone.sol";
import { SingleZoneEarnRouter } from "../../../src/earn/router/SingleZoneEarnRouter.sol";
import { EarnRouterTestBase, IRouterPropAMMPool } from "../helpers/EarnRouterTestBase.sol";
import { MemoMockToken } from "../helpers/PropAMMEngineMocks.sol";
import { HostileEarnVault, MessengerRelay, ShortPullPool } from "./RouterHostileMocks.sol";

/// @dev The router's own checks against an EarnVault that ignores the caller's minimums, misreports its output
///      or calls back, and against bindings and callback data no honest deployment produces.
contract SingleZoneEarnRouterGuardsTest is EarnRouterTestBase {
    HostileEarnVault internal hostile;

    function setUp() public override {
        super.setUp();
        hostile = new HostileEarnVault(address(assetA), address(earnA));
        router = new SingleZoneEarnRouter(ZONE_A, address(hostile), address(assetA), address(0), bytes32(0));
    }

    function testConstructorRequiresAVaultWithBothTokens() public {
        vm.expectRevert(SingleZoneEarnRouter.InvalidEarnVault.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(0), address(assetA), address(0), bytes32(0));

        vm.expectRevert(SingleZoneEarnRouter.InvalidEarnVault.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, makeAddr("vault without code"), address(assetA), address(0), bytes32(0));

        hostile.setTokens(address(0), address(earnA));
        vm.expectRevert(SingleZoneEarnRouter.InvalidEarnVault.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(hostile), address(assetA), address(0), bytes32(0));

        hostile.setTokens(address(assetA), address(0));
        vm.expectRevert(SingleZoneEarnRouter.InvalidEarnVault.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(hostile), address(assetA), address(0), bytes32(0));
    }

    function testConstructorRejectsInvalidPrivateAssetBindings() public {
        address pool = address(_routerPool(address(alternate), address(assetA)));

        vm.expectRevert(SingleZoneEarnRouter.InvalidPrivateAsset.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(0), pool, CUSTOMER_ID);
        vm.expectRevert(SingleZoneEarnRouter.InvalidPrivateAsset.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(earnA), pool, CUSTOMER_ID);

        // A router that needs no conversion binds no pool and no customer ID.
        vm.expectRevert(SingleZoneEarnRouter.InvalidPrivateAsset.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(assetA), pool, bytes32(0));
        vm.expectRevert(SingleZoneEarnRouter.InvalidPrivateAsset.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(assetA), address(0), CUSTOMER_ID);

        vm.expectRevert(SingleZoneEarnRouter.InvalidCustomerId.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(alternate), pool, bytes32(0));

        this.deploySingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(alternate), pool, CUSTOMER_ID);
    }

    /// @dev A standing approval the token refuses, by reverting or by returning false, stops the deployment.
    function testConstructorRejectsATokenThatRefusesTheStandingApproval() public {
        // The oracle has no `approve`, so the call reverts.
        hostile.setTokens(address(oracle), address(earnA));
        vm.expectRevert(SingleZoneEarnRouter.TokenCallFailed.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(hostile), address(oracle), address(0), bytes32(0));

        MemoMockToken refusing = new MemoMockToken("Refusing", "REF", 6);
        refusing.setForceApproveFalse(true);
        hostile.setTokens(address(refusing), address(earnA));
        vm.expectRevert(SingleZoneEarnRouter.TokenCallFalse.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(hostile), address(refusing), address(0), bytes32(0));

        refusing.setForceApproveFalse(false);
        this.deploySingleZoneEarnRouter(ZONE_A, address(hostile), address(refusing), address(0), bytes32(0));
    }

    function testDepositRequiresARefundRecipient() public {
        assetA.mint(address(router), ONE);
        bytes memory data = abi.encode(
            SingleZoneEarnRouter.CallbackData({
                flow: SingleZoneEarnRouter.Flow.Deposit,
                minVaultAssets: uint128(ONE),
                minEarnShares: uint128(ONE),
                minOutputAmount: 0,
                actionId: ACTION_ID,
                zoneReturn: SingleZoneEarnRouter.ZoneReturn({
                    keyIndex: 1, encrypted: _encrypted(), refundRecipient: address(0)
                })
            })
        );
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(SingleZoneEarnRouter.ZeroAddress.selector);
        router.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(assetA), uint128(ONE), data);
        assertEq(portalA.depositCount(), 0);
    }

    function testConvertingConstructorRequiresAPoolWithCode() public {
        vm.expectRevert(SingleZoneEarnRouter.InvalidPool.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(alternate), address(0), CUSTOMER_ID);

        vm.expectRevert(SingleZoneEarnRouter.InvalidPool.selector);
        this.deploySingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(alternate), makeAddr("pool"), CUSTOMER_ID);
    }

    /// @dev Callback data shorter than the flow word is rejected before anything is decoded or moved.
    function testFuzzCallbackShorterThanOneWordIsBadFlow(uint256 length, bytes32 fill) public {
        length = bound(length, 0, 31);
        bytes memory data = new bytes(length);
        for (uint256 i = 0; i < length; i++) {
            data[i] = fill[i];
        }
        assetA.mint(address(router), ONE);

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(SingleZoneEarnRouter.BadFlow.selector);
        router.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(assetA), uint128(ONE), data);
    }

    /// @dev A tuple head that runs past the callback data is rejected, even when the flow word fits.
    function testCallbackWithATruncatedTupleHeadIsBadFlow() public {
        bytes memory full = _callback(SingleZoneEarnRouter.Flow.Deposit, uint128(ONE), uint128(ONE), 0);
        assetA.mint(address(router), ONE);
        // The offset word and every whole word of the head short of its sixth member.
        for (uint256 words = 2; words < 7; words++) {
            bytes memory data = new bytes(words * 32);
            for (uint256 i = 0; i < data.length; i++) {
                data[i] = full[i];
            }
            vm.prank(ZONE_MESSENGER_ADDRESS);
            vm.expectRevert(SingleZoneEarnRouter.BadFlow.selector);
            router.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(assetA), uint128(ONE), data);
        }
        assertEq(portalA.depositCount(), 0);
        assertEq(assetA.balanceOf(address(router)), ONE);
    }

    /// @dev A tuple whose head is exactly the last six words of the callback data is complete: its return
    ///      data may sit before it, as a negative relative offset that member reads accept.
    function testCallbackWhoseTupleHeadEndsTheDataSettles() public {
        bytes memory zoneReturn = _withoutFirstWord(
            abi.encode(
                SingleZoneEarnRouter.ZoneReturn({
                    keyIndex: 1, encrypted: _encrypted(), refundRecipient: refundRecipient
                })
            )
        );
        bytes memory data = abi.encodePacked(
            uint256(32 + zoneReturn.length),
            zoneReturn,
            uint256(SingleZoneEarnRouter.Flow.Deposit),
            ONE,
            ONE,
            uint256(0),
            ACTION_ID,
            type(uint256).max - zoneReturn.length + 1
        );
        assetA.mint(address(router), ONE);

        vm.prank(ZONE_MESSENGER_ADDRESS);
        router.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(assetA), uint128(ONE), data);

        assertEq(portalA.depositCount(), 1);
        assertEq(portalA.lastToken(), address(earnA));
        assertEq(portalA.lastAmount(), ONE);
        assertEq(portalA.lastRefundRecipient(), refundRecipient);
        assertEq(assetA.balanceOf(address(router)), 0);
    }

    /// @dev A pool that leaves part of a redemption's vault-asset input with the router fails the redemption,
    ///      even though it pays the full output.
    function testRedeemRejectsAPoolThatLeavesVaultAssetsBehind() public {
        ShortPullPool pool = new ShortPullPool(address(alternate), address(assetA), address(oracle));
        router = new SingleZoneEarnRouter(ZONE_A, address(hostile), address(alternate), address(pool), CUSTOMER_ID);
        earnA.mint(address(router), ONE);

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(SingleZoneEarnRouter.ResidualBalance.selector);
        router.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(earnA),
            uint128(ONE),
            _callback(SingleZoneEarnRouter.Flow.Redeem, uint128(ONE), 0, uint128(ONE))
        );
        assertEq(earnA.balanceOf(address(router)), ONE);
        assertEq(assetA.balanceOf(address(router)), 0);
        assertEq(portalA.depositCount(), 0);
    }

    function testRejectsAZeroAmountAndAFlowPastRedeem() public {
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(SingleZoneEarnRouter.ZeroAmount.selector);
        router.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(assetA),
            0,
            _callback(SingleZoneEarnRouter.Flow.Deposit, 0, 0, 0)
        );

        bytes memory data = _callback(SingleZoneEarnRouter.Flow.Deposit, uint128(ONE), uint128(ONE), 0);
        // The flow is the tuple's first word, after the one-word offset.
        assembly ("memory-safe") {
            mstore(add(data, 0x40), 2)
        }
        assetA.mint(address(router), ONE);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(SingleZoneEarnRouter.BadFlow.selector);
        router.onWithdrawalReceived(ZONE_A, address(portalA), bytes32(0), address(assetA), uint128(ONE), data);
    }

    /// @dev A minimum above the input fails before the pool is asked: a paused pool's own error never surfaces.
    function testConversionMinimumAboveTheInputFailsBeforeThePool() public {
        IRouterPropAMMPool pool = _routerPool(address(alternate), address(assetA));
        router = _admittedRouter(pool);
        pool.pause();
        _expectDepositRevert(ONE + 1, 0, abi.encodeWithSelector(SingleZoneEarnRouter.InsufficientOutput.selector));
    }

    function testRedeemRejectsVaultAssetsBelowTheMinimum() public {
        _deposit(2 * ONE, 2 * ONE, 2 * ONE);
        portalA.release(address(earnA), address(router), ONE);
        hostile.setMode(HostileEarnVault.Mode.PayShort);
        uint256 deposits = portalA.depositCount();

        // The output minimum alone would pass: only the vault-asset minimum catches the short payment.
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(SingleZoneEarnRouter.InsufficientOutput.selector);
        router.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(earnA),
            uint128(ONE),
            _callback(SingleZoneEarnRouter.Flow.Redeem, uint128(ONE), 0, 0)
        );

        assertEq(earnA.balanceOf(address(router)), ONE);
        assertEq(assetA.balanceOf(address(router)), 0);
        assertEq(portalA.depositCount(), deposits);
    }

    function testDepositRejectsEarnSharesBelowTheMinimum() public {
        hostile.setMode(HostileEarnVault.Mode.PayShort);
        _expectDepositRevert(ONE, ONE, abi.encodeWithSelector(SingleZoneEarnRouter.InsufficientOutput.selector));
    }

    function testDepositRejectsEarnSharesAboveUint128() public {
        hostile.setMode(HostileEarnVault.Mode.PayHuge);
        _expectDepositRevert(ONE, ONE, abi.encodeWithSelector(SingleZoneEarnRouter.AmountOverflow.selector));
    }

    function testRedeemRejectsOutputAboveUint128() public {
        _deposit(ONE, ONE, ONE);
        portalA.release(address(earnA), address(router), ONE);
        hostile.setMode(HostileEarnVault.Mode.PayHuge);

        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(SingleZoneEarnRouter.AmountOverflow.selector);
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

    /// @dev The vault calls the router back as the messenger mid-callback: the lock refuses the inner call,
    ///      the outer callback settles, and the lock is free again afterwards.
    function testReentryThroughTheMessengerIsRefused() public {
        vm.etch(ZONE_MESSENGER_ADDRESS, address(new MessengerRelay()).code);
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
        assertEq(hostile.reentryResult(), abi.encodeWithSelector(SingleZoneEarnRouter.ReentrantCall.selector));
        assertEq(portalA.depositCount(), 1);
        assertEq(portalA.lastAmount(), ONE);

        hostile.setMode(HostileEarnVault.Mode.Honest);
        _deposit(ONE, ONE, ONE);
        assertEq(portalA.depositCount(), 2);
        assertEq(assetA.balanceOf(address(router)), ONE);
    }

    /// @dev Deploys through an external call, so `vm.expectRevert` checks this one construction and the test
    ///      goes on to the next case.
    function deploySingleZoneEarnRouter(
        uint32 zoneId,
        address earnVault,
        address privateAsset,
        address pool,
        bytes32 customerId
    ) external returns (address) {
        return address(new SingleZoneEarnRouter(zoneId, earnVault, privateAsset, pool, customerId));
    }

    function _withoutFirstWord(bytes memory data) private pure returns (bytes memory rest) {
        rest = new bytes(data.length - 32);
        for (uint256 i = 0; i < rest.length; i++) {
            rest[i] = data[i + 32];
        }
    }
}
