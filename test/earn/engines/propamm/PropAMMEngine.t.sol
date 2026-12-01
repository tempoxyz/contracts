// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test } from "forge-std/Test.sol";
import {
    PropAMMTestToken,
    PropAMMTestOracle,
    PropAMMTestVenue,
    PropAMMTestEarnVault
} from "../../helpers/PropAMMEngineMocks.sol";
import { PropAMMEngine } from "../../../../src/earn/engines/propamm/PropAMMEngine.sol";
import { PropAMMHostileVenue } from "../../helpers/PropAMMHostileVenue.sol";

contract PropAMMEngineTest is Test {
    PropAMMTestToken usdc;
    PropAMMTestToken baseToken;
    PropAMMTestOracle oracle;
    PropAMMTestVenue pool;
    PropAMMEngine engine;
    PropAMMTestEarnVault vault;
    address alice = address(0xa11ce);
    address bob = address(0xb0b);

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new PropAMMTestToken("USDC.e");
        baseToken = new PropAMMTestToken("BASE");
        oracle = new PropAMMTestOracle();
        pool = new PropAMMTestVenue(baseToken, usdc, oracle);
        engine = new PropAMMEngine(address(pool), address(this), 1 days, bytes32(uint256(1)));
        vault = new PropAMMTestEarnVault(engine, usdc);
        engine.initializeEarnVault(address(vault));
        usdc.mint(alice, 1000e6);
        usdc.mint(bob, 1000e6);
        baseToken.mint(address(pool), 10000e6);
        usdc.mint(address(pool), 10000e6);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        usdc.approve(address(vault), type(uint256).max);
    }

    function buy(address who, uint256 assets) internal returns (uint256) {
        vm.prank(who);
        return vault.deposit(assets);
    }

    function testFutureAndZeroPricesFail() public {
        oracle.set(105_000_000, block.timestamp + 1);
        vm.expectRevert();
        engine.totalAssets();
        oracle.set(0, block.timestamp);
        vm.expectRevert();
        engine.totalAssets();
    }

    function testOnlyBoundVaultCanMoveFunds() public {
        vm.prank(alice);
        vm.expectRevert();
        engine.deposit(1e6);
        vm.prank(alice);
        vm.expectRevert();
        engine.redeem(1, alice, 0);
        vm.prank(alice);
        vm.expectRevert();
        engine.withdraw(1, alice);
    }

    function testOracleReplacementFailsClosed() public {
        buy(alice, 105e6);
        pool.replaceOracle(new PropAMMTestOracle());
        vm.expectRevert();
        engine.totalAssets();
        assertFalse(engine.isFeeValuationFresh());
    }

    function testFeeOnInputTokenRevertsAtomically() public {
        usdc.setChargeFee(true);
        uint256 balance = usdc.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert();
        vault.deposit(105e6);
        assertEq(usdc.balanceOf(alice), balance);
        assertEq(engine.totalShares(), 0);
    }

    function testFeeOnBaseTokenRevertsAtomically() public {
        baseToken.setChargeFee(true);
        vm.prank(alice);
        vm.expectRevert();
        vault.deposit(105e6);
        assertEq(usdc.balanceOf(alice), 1000e6);
        assertEq(baseToken.balanceOf(address(engine)), 0);
    }

    function testReentrancyAndTransientValuationAreRejected() public {
        buy(alice, 105e6);
        pool.setCallback(address(vault));
        buy(bob, 105e6);
        assertTrue(pool.callbackAttempted());
        assertFalse(pool.reentrySucceeded());
        assertFalse(pool.readSucceeded());
        assertEq(engine.totalAssets(), 210e6);
    }

    function testExactWithdrawalRoundsSharesUp() public {
        uint256 shares = buy(alice, 105e6);
        oracle.set(110_000_000, block.timestamp);
        uint256 expected = engine.previewWithdraw(1);
        assertEq(vault.withdraw(1, alice), expected);
        assertEq(engine.totalShares(), shares - expected);
    }

    function testBindingIsOwnerOnlyOnceAndAssetChecked() public {
        vm.expectRevert();
        engine.initializeEarnVault(address(vault));

        PropAMMEngine candidate = new PropAMMEngine(address(pool), address(this), 1 days, bytes32(uint256(2)));
        vm.prank(alice);
        vm.expectRevert();
        candidate.initializeEarnVault(address(vault));
        PropAMMTestEarnVault wrongAssetVault = new PropAMMTestEarnVault(candidate, baseToken);
        vm.expectRevert(PropAMMEngine.InvalidConfiguration.selector);
        candidate.initializeEarnVault(address(wrongAssetVault));
        assertEq(candidate.earnVault(), address(0));
    }

    function testFeeOnPayoutRevertsWithoutConsumingBase() public {
        uint256 shares = buy(alice, 105e6);
        usdc.setChargeFee(true);
        vm.expectRevert();
        vault.redeem(shares, alice, 1);
        assertEq(engine.totalShares(), shares);
        assertEq(usdc.balanceOf(alice), 895e6);
    }

    function testOnlyBoundVaultCanDepositEvenWithAnAllowance() public {
        vm.startPrank(alice);
        usdc.approve(address(engine), 1e6);
        vm.expectRevert(PropAMMEngine.NotEarnVault.selector);
        engine.deposit(1e6);
        vm.stopPrank();
        assertEq(usdc.balanceOf(alice), 1000e6);
        assertEq(engine.totalShares(), 0);
    }

    /// @dev Each refused construction ends its test: Forge deploys `new` through a cheatcode whose revert ends the call.
    function testConstructorRejectsVenueWithSameBaseAndQuote() public {
        PropAMMHostileVenue sameTokens = new PropAMMHostileVenue(address(usdc), address(usdc), address(oracle));
        vm.expectRevert(PropAMMEngine.InvalidConfiguration.selector);
        new PropAMMEngine(address(sameTokens), address(this), 1 days, bytes32(uint256(1)));
    }

    function testConstructorRejectsVenueWithCodelessBase() public {
        PropAMMHostileVenue codelessBase = new PropAMMHostileVenue(address(0xbeef), address(usdc), address(oracle));
        vm.expectRevert(PropAMMEngine.InvalidConfiguration.selector);
        new PropAMMEngine(address(codelessBase), address(this), 1 days, bytes32(uint256(1)));
    }

    function testZeroDepositRevertsAsInvalidAmount() public {
        vm.prank(alice);
        vm.expectRevert(PropAMMEngine.InvalidAmount.selector);
        vault.deposit(0);
    }

    function testDepositHeldRequiresTheHeldCash() public {
        usdc.mint(address(engine), 1e6 - 1);
        vm.prank(address(vault));
        vm.expectRevert(PropAMMEngine.InexactTransfer.selector);
        engine.depositHeld(1e6);
        assertEq(usdc.balanceOf(address(engine)), 1e6 - 1);
    }

    function testWithdrawCoveredByRoundingCreditRevertsAsInvalidAmount() public {
        // 22 units at 1.05 buy 20 base and leave rounding credit worth exactly one unit, so an exact
        // withdrawal of one unit quotes no base input.
        assertEq(buy(alice, 22), 20);
        vm.expectRevert(PropAMMEngine.InvalidAmount.selector);
        vault.withdraw(1, alice);
        assertEq(engine.totalShares(), 20);
        assertEq(usdc.balanceOf(alice), 1000e6 - 22);
    }

    function testPreviewWithdrawRevertsDuringSettlement() public {
        (PropAMMHostileVenue venue, PropAMMEngine hostileEngine, PropAMMTestEarnVault hostileVault) = _hostile();
        venue.setReadTarget(address(hostileEngine));
        vm.prank(alice);
        hostileVault.deposit(105e6);

        assertTrue(venue.readAttempted());
        assertFalse(venue.previewWithdrawSucceeded());
        assertEq(hostileEngine.previewWithdraw(1), 1);
    }

    function testRedeemRejectsVenuePullingMoreBaseThanRedeemed() public {
        (PropAMMHostileVenue venue, PropAMMEngine hostileEngine, PropAMMTestEarnVault hostileVault) = _hostile();
        vm.prank(alice);
        uint256 shares = hostileVault.deposit(105e6);
        assertEq(shares, 100e6);

        // Exact input approves one unit above the shares; a venue taking it must not go unnoticed.
        venue.setExtraBasePull(1);
        vm.expectRevert(PropAMMEngine.InexactTransfer.selector);
        hostileVault.redeem(shares / 2, alice, 1);
        assertEq(hostileEngine.totalShares(), shares);
        assertEq(usdc.balanceOf(alice), 1000e6 - 105e6);
    }

    function testDepositRejectsPriceMovedDuringTheSwap() public {
        (PropAMMHostileVenue venue, PropAMMEngine hostileEngine, PropAMMTestEarnVault hostileVault) = _hostile();
        venue.setMovedPrice(110_000_000);
        vm.prank(alice);
        vm.expectRevert(PropAMMEngine.QuoteMismatch.selector);
        hostileVault.deposit(105e6);
        assertEq(hostileEngine.totalShares(), 0);
        assertEq(usdc.balanceOf(alice), 1000e6);
    }

    function _hostile()
        internal
        returns (PropAMMHostileVenue venue, PropAMMEngine hostileEngine, PropAMMTestEarnVault hostileVault)
    {
        venue = new PropAMMHostileVenue(address(baseToken), address(usdc), address(oracle));
        baseToken.mint(address(venue), 10000e6);
        usdc.mint(address(venue), 10000e6);
        hostileEngine = new PropAMMEngine(address(venue), address(this), 1 days, bytes32(uint256(3)));
        hostileVault = new PropAMMTestEarnVault(hostileEngine, usdc);
        hostileEngine.initializeEarnVault(address(hostileVault));
        vm.prank(alice);
        usdc.approve(address(hostileVault), type(uint256).max);
    }
}
