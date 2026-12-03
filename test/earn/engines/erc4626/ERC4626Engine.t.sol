// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test, Vm } from "forge-std/Test.sol";
import { EarnVault } from "../../../../src/earn/core/EarnVault.sol";
import { ERC4626Engine, IERC4626Vault } from "../../../../src/earn/engines/erc4626/ERC4626Engine.sol";
import { AdversarialERC4626Vault } from "../../helpers/AdversarialERC4626Vault.sol";
import { Simple4626Vault } from "../../../../src/demo/Simple4626Vault.sol";
import { CoreMockToken, ReentrantMockToken, earnVaultTestNoFees } from "../../helpers/EarnVaultMocks.sol";
import { EarnVaultTestDeployer } from "../../helpers/EarnVaultTestDeployer.sol";

/// @dev Drives a production EarnVault over an ERC-4626 venue whose return values can disagree with its
///      custody effects, so every exit is checked against measured balance deltas.
contract ERC4626EngineTest is Test {
    CoreMockToken private asset;
    CoreMockToken private earnShare;
    AdversarialERC4626Vault private venue;
    ERC4626Engine private engine;
    EarnVault private vault;

    address private constant OPERATOR = address(0x0A11CE);
    address private constant USER_A = address(0xA11CE);
    address private constant USER_B = address(0xB0B);
    address private constant RECEIVER = address(0xCAFE);
    address private constant STRANGER = address(0xDEAD);

    function setUp() public {
        asset = new CoreMockToken("Asset", "AST", 18);
        earnShare = new CoreMockToken("Earn Share", "ESH", 18);
        venue = new AdversarialERC4626Vault(address(asset));
        engine = new ERC4626Engine(IERC4626Vault(address(venue)), address(this), "", "");
        vault = EarnVaultTestDeployer.deploy(address(engine), address(earnShare), OPERATOR, earnVaultTestNoFees());
        engine.initializeEarnVault(address(vault));

        _deposit(USER_A, 50 ether);
        _deposit(USER_B, 50 ether);
    }

    function testRedeemPaysMeasuredAssetsInsteadOfVenueReport() public {
        venue.setRedeemBehavior(10 ether, 40 ether, 40 ether);

        vm.prank(USER_A);
        assertEq(vault.redeem(40 ether, RECEIVER, 40 ether), 40 ether);

        assertEq(asset.balanceOf(RECEIVER), 40 ether);
        assertEq(venue.balanceOf(address(engine)), 60 ether);
        assertTrue(vault.isAccountingAligned());
    }

    function testRedeemRollsBackWhenVenueOverreportsReceiverDelivery() public {
        venue.setRedeemBehavior(40 ether, 20 ether, 40 ether);

        vm.prank(USER_A);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Engine.InsufficientAssetsReceived.selector, 40 ether, 20 ether));
        vault.redeem(40 ether, RECEIVER, 40 ether);

        _assertUntouched();
    }

    function testRedeemRejectsUnexpectedVenueShareBurn() public {
        venue.setRedeemBehavior(40 ether, 40 ether, 50 ether);

        vm.prank(USER_A);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Engine.UnexpectedVenueSharesBurned.selector, 40 ether, 50 ether));
        vault.redeem(40 ether, RECEIVER, 40 ether);

        _assertUntouched();
    }

    function testWithdrawRejectsUnexpectedReceiverDelivery() public {
        venue.setWithdrawBehavior(30 ether, 30 ether, 20 ether);

        vm.prank(USER_A);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Engine.UnexpectedAssetsReceived.selector, 30 ether, 20 ether));
        vault.withdrawExact(30 ether, RECEIVER, 30 ether);

        _assertUntouched();
    }

    function testWithdrawChargesMeasuredVenueShareConsumption() public {
        venue.setWithdrawBehavior(10 ether, 30 ether, 30 ether);

        vm.prank(USER_A);
        uint256 earnSharesBurned = vault.withdrawExact(30 ether, RECEIVER, 30 ether);

        assertEq(earnSharesBurned, 30 ether);
        assertEq(asset.balanceOf(RECEIVER), 30 ether);
        assertEq(earnShare.balanceOf(USER_A), 20 ether);
        assertEq(earnShare.balanceOf(USER_B), 50 ether);
        assertEq(vault.totalEarnShares(), 70 ether);
        assertEq(venue.balanceOf(address(engine)), 70 ether);
        assertEq(vault.previewRedeem(earnShare.balanceOf(USER_B)), 50 ether);
        assertTrue(vault.isAccountingAligned());
    }

    function testMutatingCallsAreOnlyEarnVault() public {
        vm.startPrank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Engine.NotEarnVault.selector, STRANGER));
        engine.deposit(1 ether);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Engine.NotEarnVault.selector, STRANGER));
        engine.depositInKind(1 ether, STRANGER);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Engine.NotEarnVault.selector, STRANGER));
        engine.redeem(1 ether, STRANGER, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(ERC4626Engine.NotEarnVault.selector, STRANGER));
        engine.withdraw(1 ether, STRANGER);
        vm.stopPrank();
    }

    /// @notice Before an EarnVault is bound, every fund flow reverts as unbound rather than as a wrong caller.
    function testUnboundEngineRejectsFundFlows() public {
        ERC4626Engine fresh = new ERC4626Engine(IERC4626Vault(address(venue)), address(this), "", "");
        vm.startPrank(STRANGER);
        vm.expectRevert(ERC4626Engine.EarnVaultNotSet.selector);
        fresh.deposit(1 ether);
        vm.expectRevert(ERC4626Engine.EarnVaultNotSet.selector);
        fresh.depositInKind(1 ether, STRANGER);
        vm.expectRevert(ERC4626Engine.EarnVaultNotSet.selector);
        fresh.depositHeld(1 ether);
        vm.expectRevert(ERC4626Engine.EarnVaultNotSet.selector);
        fresh.redeem(1 ether, STRANGER, 1 ether);
        vm.expectRevert(ERC4626Engine.EarnVaultNotSet.selector);
        fresh.withdraw(1 ether, STRANGER);
        vm.stopPrank();
    }

    /// @notice A venue with 77 share decimals is accepted, with the full power-of-ten share scale.
    function testConstructorAccepts77VenueShareDecimals() public {
        Simple4626Vault wide = new Simple4626Vault(address(asset), "Wide Venue", "wVEN", 77);
        ERC4626Engine wideEngine = new ERC4626Engine(IERC4626Vault(address(wide)), address(this), "", "");
        assertEq(wideEngine.shareScale(), 10 ** 77);
    }

    function testReentryDuringVenueEntryReverts() public {
        ReentrantMockToken hookAsset = new ReentrantMockToken("Asset", "AST", 18);
        Simple4626Vault hookVenue = new Simple4626Vault(address(hookAsset), "Hook Venue", "hVEN", 18);
        ERC4626Engine hooked = new ERC4626Engine(IERC4626Vault(address(hookVenue)), address(this), "", "");
        // This test acts as the bound EarnVault so the reentrant call passes the caller check and reaches the lock.
        hooked.initializeEarnVault(address(this));
        hookAsset.mint(address(this), 10 ether);
        hookAsset.approve(address(hooked), type(uint256).max);
        hookAsset.armReentry(address(this), abi.encodeCall(this.relayDeposit, (hooked)));

        assertEq(hooked.deposit(5 ether), 5 ether);

        assertFalse(hookAsset.reentrySucceeded());
        assertEq(hookAsset.reentryResult(), abi.encodeWithSelector(ERC4626Engine.ReentrantCall.selector));
        assertEq(hookAsset.balanceOf(address(this)), 5 ether);
        assertEq(hookVenue.balanceOf(address(hooked)), 5 ether);
    }

    function testVenueEntryWritesNoLockStorage() public {
        vm.startStateDiffRecording();
        _deposit(USER_A, 10 ether);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        // The engine keeps no state of its own after setup: the transient lock leaves its storage untouched.
        for (uint256 i; i < accesses.length; ++i) {
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                Vm.StorageAccess memory access = accesses[i].storageAccesses[j];
                assertFalse(access.account == address(engine) && access.isWrite && !access.reverted);
            }
        }
        assertEq(venue.balanceOf(address(engine)), 110 ether);
    }

    /// @dev Reenters as the bound EarnVault from inside a token transfer.
    function relayDeposit(ERC4626Engine target) external {
        target.deposit(1 ether);
    }

    function _assertUntouched() private view {
        assertEq(asset.balanceOf(RECEIVER), 0);
        assertEq(earnShare.balanceOf(USER_A), 50 ether);
        assertEq(vault.totalEarnShares(), 100 ether);
        assertEq(venue.balanceOf(address(engine)), 100 ether);
        assertEq(asset.balanceOf(address(venue)), 100 ether);
        assertTrue(vault.isAccountingAligned());
    }

    function _deposit(address user, uint256 assets) private {
        asset.mint(user, assets);
        vm.startPrank(user);
        asset.approve(address(vault), assets);
        earnShare.approve(address(vault), type(uint256).max);
        vault.deposit(assets, user, assets);
        vm.stopPrank();
    }
}
