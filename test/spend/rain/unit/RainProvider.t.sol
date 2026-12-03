// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { BeaconProxy } from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";

import { CardSpend } from "../../../../src/spend/CardSpend.sol";
import { CardSpender } from "../../../../src/spend/CardSpender.sol";
import { ICardProvider } from "../../../../src/interfaces/spend/ICardProvider.sol";
import { IRainCollateral } from "../../../../src/spend/providers/rain/IRain.sol";
import { RainProvider } from "../../../../src/spend/providers/rain/RainProvider.sol";
import { RainEnv } from "../harness/RainEnv.sol";

/// @notice `RainProvider` on a `CardSpender`: which Rain collateral a public and a private spend may
///         fund, from stablecoin or Earn, and Rain's pause key.
contract RainProviderTest is RainEnv {
    function setUp() public {
        _deployWorld();
        usd.mint(alice, 1000e6);
        usd.mint(bob, 1000e6);
        usd.mint(router, 1000e6);
    }

    // ------------------------------------------------------------------
    // Public spend: the cardholder's own collateral
    // ------------------------------------------------------------------

    function test_publicSpend_fundsOwnCollateral() public {
        _publicSpend(alice, _stableSpend(aliceCollateral, aliceIndex, 42e6, "auth.1"));
        assertEq(usd.balanceOf(aliceCollateral), 42e6);
        assertEq(usd.allowance(alice, address(program)), 0, "no standing allowance");
    }

    function test_publicSpend_fromEarn_fundsOwnCollateral() public {
        _depositEarn(alice, 500e6);
        _publicSpend(alice, _earnSpend(aliceCollateral, aliceIndex, 30e6, 30e6, "auth.earn"));
        assertEq(usd.balanceOf(aliceCollateral), 30e6, "collateral funded in the vault asset");
    }

    function test_publicSpend_pooledCollateral_anyPayer() public {
        _publicSpend(alice, _stableSpend(programCollateral, programCollateralIndex, 5e6, "pooled"));
        assertEq(usd.balanceOf(programCollateral), 5e6);
    }

    function test_revert_anotherCardholdersCollateral() public {
        _expectRefused(alice, bobCollateral, bobIndex);
    }

    /// @dev Alice hands Bob ownership of her collateral, which keeps her as its only admin: Bob's spends
    ///      cannot fund it while she can still withdraw it, even once he administers it too, until he removes her.
    function test_revert_transferredCollateralWithoutAdminRights() public {
        vm.prank(alice);
        (bool ok,) = aliceCollateral.call(abi.encodeWithSignature("transferOwnership(address)", bob));
        assertTrue(ok);
        _expectRefused(bob, aliceCollateral, aliceIndex);
        vm.prank(bob);
        (ok,) = aliceCollateral.call(abi.encodeWithSignature("addAdmin(address)", bob));
        assertTrue(ok);
        _expectRefused(bob, aliceCollateral, aliceIndex);
        vm.prank(bob);
        (ok,) = aliceCollateral.call(abi.encodeWithSignature("removeAdmin(address)", alice));
        assertTrue(ok);
        assertTrue(provider.isAuthorizedDestination(bob, aliceCollateral, address(usd), aliceIndex, false));
        assertFalse(provider.isAuthorizedDestination(alice, aliceCollateral, address(usd), aliceIndex, false));
    }

    /// @dev An owner who adds a co-admin before handing the collateral over keeps a way to withdraw it, so the
    ///      new owner's spends cannot fund it, though they own and administer it.
    function test_revert_preAddedCoAdminHandover() public {
        address mallory = makeAddr("mallory");
        vm.startPrank(alice);
        (bool ok,) = aliceCollateral.call(abi.encodeWithSignature("addAdmin(address)", mallory));
        assertTrue(ok);
        (ok,) = aliceCollateral.call(abi.encodeWithSignature("addAdmin(address)", bob));
        assertTrue(ok);
        (ok,) = aliceCollateral.call(abi.encodeWithSignature("transferOwnership(address)", bob));
        assertTrue(ok);
        vm.stopPrank();
        vm.prank(bob);
        (ok,) = aliceCollateral.call(abi.encodeWithSignature("removeAdmin(address)", alice));
        assertTrue(ok);
        _expectRefused(bob, aliceCollateral, aliceIndex);
        // Alice owned it with a co-admin too, which the same rule refused.
        assertFalse(provider.isAuthorizedDestination(alice, aliceCollateral, address(usd), aliceIndex, false));
    }

    /// @dev Collateral whose owner or first-admin answer is cut short or fails, as after a beacon upgrade, reads as
    ///      unauthorized rather than reverting, even when the failure carries the payer's address as its data.
    function test_revert_collateralWithMalformedOwnerOrAdminAnswers() public {
        assertTrue(provider.isAuthorizedDestination(alice, aliceCollateral, address(usd), aliceIndex, false));
        bytes[2] memory calls = [abi.encodeCall(IRainCollateral.owner, ()), abi.encodeCall(IRainCollateral.admins, (0))];
        for (uint256 i; i < calls.length; ++i) {
            vm.mockCall(aliceCollateral, calls[i], hex"01");
            assertFalse(
                provider.isAuthorizedDestination(alice, aliceCollateral, address(usd), aliceIndex, false), "short"
            );
            vm.clearMockedCalls();
            vm.mockCallRevert(aliceCollateral, calls[i], abi.encode(alice));
            assertFalse(
                provider.isAuthorizedDestination(alice, aliceCollateral, address(usd), aliceIndex, false), "failed"
            );
            vm.clearMockedCalls();
        }
    }

    function test_revert_wrongIndex() public {
        _expectRefused(alice, aliceCollateral, bobIndex);
    }

    function test_revert_indexPastTheEnd() public view {
        assertFalse(provider.isAuthorizedDestination(alice, aliceCollateral, address(usd), 3, false));
        assertFalse(provider.isAuthorizedDestination(alice, aliceCollateral, address(usd), type(uint256).max, false));
    }

    /// @dev A proxy on Rain's own beacon, owned by Alice, that Rain's factory did not create.
    function test_revert_collateralNotFromRainsFactory() public {
        vm.prank(alice);
        address fake = address(
            new BeaconProxy(rain.factory.getBeacon(), abi.encodeWithSignature("initialize(string,address)", "x", alice))
        );
        for (uint256 i; i < 6; ++i) {
            assertFalse(provider.isAuthorizedDestination(alice, fake, address(usd), i, false));
        }
    }

    function test_revert_beaconIsNotADestination() public view {
        for (uint256 i; i < 4; ++i) {
            assertFalse(provider.isAuthorizedDestination(alice, rain.factory.getBeacon(), address(usd), i, false));
        }
    }

    function test_revert_tokenNotAccepted() public view {
        assertFalse(provider.isAuthorizedDestination(alice, aliceCollateral, address(otherUsd), aliceIndex, false));
    }

    // ------------------------------------------------------------------
    // Private spend: pooled collateral only
    // ------------------------------------------------------------------

    function test_privateSpend_fundsPooledCollateral() public {
        _routerSpend(address(usd), 20e6 + 7, _stableSpend(programCollateral, programCollateralIndex, 20e6, "p.1"));
        assertEq(usd.balanceOf(programCollateral), 20e6);
        assertEq(usd.balanceOf(router), 1000e6 - 20e6);
    }

    function test_privateSpend_fromEarn_fundsPooledCollateral() public {
        _depositEarn(router, 200e6);
        CardSpend memory s = _earnSpend(programCollateral, programCollateralIndex, 15e6, 15e6, "p.earn");
        _routerSpend(address(earnShare), s.maxShares, s);
        assertEq(usd.balanceOf(programCollateral), 15e6);
    }

    /// @dev A private spend never names the cardholder, so it cannot fund their own collateral, even one they
    ///      made the program own and administer.
    function test_revert_privateSpend_toCardholderCollateral() public {
        _expectPrivateRefused(aliceCollateral, aliceIndex);
        vm.startPrank(alice);
        (bool ok,) = aliceCollateral.call(abi.encodeWithSignature("addAdmin(address)", address(program)));
        assertTrue(ok);
        (ok,) = aliceCollateral.call(abi.encodeWithSignature("transferOwnership(address)", address(program)));
        assertTrue(ok);
        vm.stopPrank();
        _expectPrivateRefused(aliceCollateral, aliceIndex);
    }

    /// @dev A provider deployed without public access to the pooled collateral funds it only privately.
    function test_pooledCollateral_privateOnly() public {
        provider = _deployProvider(address(earnVault), false);
        program = CardSpender(factory.deploy("rain.private-pool", ICardProvider(address(provider))));
        _listInRouter(address(program));
        assertFalse(provider.POOLED_ACCEPTS_PUBLIC());
        _expectRefused(alice, programCollateral, programCollateralIndex);
        _routerSpend(address(usd), 3e6, _stableSpend(programCollateral, programCollateralIndex, 3e6, "p.pool"));
        assertEq(usd.balanceOf(programCollateral), 3e6);
    }

    /// @dev The private path names no payer: the program asks the provider with the zero address.
    function test_privateSpend_askedWithZeroPayer() public {
        CardSpend memory s = _stableSpend(programCollateral, programCollateralIndex, 1e6, "p.zero");
        vm.expectCall(
            address(provider),
            abi.encodeCall(
                provider.isAuthorizedDestination,
                (address(0), programCollateral, address(usd), programCollateralIndex, true)
            )
        );
        _routerSpend(address(usd), 1e6, s);
    }

    // ------------------------------------------------------------------
    // No pause
    // ------------------------------------------------------------------

    /// @notice Rain's contracts have no pause, so the provider reports none and neither does the program:
    ///         Rain stops a program by revoking its access keys and Zone keys.
    function test_noPause() public view {
        assertFalse(provider.paused());
        assertFalse(program.paused());
    }

    /// @notice Every configured token, vault and pooled collateral is a member, however many there are, and
    ///         nothing else is, the zero address included.
    function test_configuredSets_anySize() public {
        for (uint256 n; n <= 6; ++n) {
            address[] memory tokens = _addresses("t", n);
            address[] memory vaults = _addresses("v", n);
            (address[] memory pooled, uint256[] memory pooledIndexes) = _collaterals(n);
            RainProvider p = new RainProvider(address(rain.factory), tokens, vaults, pooled, pooledIndexes, true);
            for (uint256 i; i < n; ++i) {
                assertTrue(p.isAcceptedToken(tokens[i]));
                assertTrue(p.isAllowedVault(vaults[i]));
                assertTrue(p.isProgramCollateral(pooled[i]));
                assertFalse(p.isAcceptedToken(vaults[i]));
                assertFalse(p.isAllowedVault(pooled[i]));
                assertFalse(p.isProgramCollateral(tokens[i]));
            }
            address outsider = makeAddr("outsider");
            assertFalse(p.isAcceptedToken(outsider) || p.isAllowedVault(outsider) || p.isProgramCollateral(outsider));
            assertFalse(
                p.isAcceptedToken(address(0)) || p.isAllowedVault(address(0)) || p.isProgramCollateral(address(0))
            );
        }
    }

    function test_revert_zeroEntryPastTheInlineEntries() public {
        address[] memory tokens = _addresses("t", 6);
        tokens[5] = address(0);
        vm.expectRevert(RainProvider.ZeroAddress.selector);
        new RainProvider(address(rain.factory), tokens, new address[](0), new address[](0), new uint256[](0), true);
    }

    /// @notice Pooled collateral Rain's factory did not create at the given index is refused at deployment.
    function test_revert_pooledNotRainCollateral() public {
        address[] memory pooled = new address[](1);
        pooled[0] = programCollateral;
        uint256[] memory pooledIndexes = new uint256[](1);
        pooledIndexes[0] = aliceIndex;
        vm.expectRevert(abi.encodeWithSelector(RainProvider.NotRainCollateral.selector, programCollateral, aliceIndex));
        this.deployRainProvider(address(rain.factory), new address[](0), new address[](0), pooled, pooledIndexes, true);
        pooled[0] = makeAddr("lookalike");
        pooledIndexes[0] = 999;
        vm.expectRevert(abi.encodeWithSelector(RainProvider.NotRainCollateral.selector, pooled[0], 999));
        this.deployRainProvider(address(rain.factory), new address[](0), new address[](0), pooled, pooledIndexes, true);
    }

    /// @dev Deploys through an external call: a refused deployment reverts only this call, so the test
    /// goes on to its next check.
    function deployRainProvider(
        address factory_,
        address[] memory tokens,
        address[] memory vaults,
        address[] memory pooled,
        uint256[] memory pooledIndexes,
        bool pooledAcceptsPublic
    ) external returns (RainProvider) {
        return new RainProvider(factory_, tokens, vaults, pooled, pooledIndexes, pooledAcceptsPublic);
    }

    /// @notice A zero pooled collateral is refused as a zero address, before Rain's factory is asked.
    function test_revert_zeroPooledCollateral() public {
        address[] memory pooled = new address[](1);
        vm.expectRevert(RainProvider.ZeroAddress.selector);
        new RainProvider(address(rain.factory), new address[](0), new address[](0), pooled, new uint256[](1), true);
    }

    /// @notice Pooled collateral without one factory index each is refused at deployment.
    function test_revert_pooledIndexLengthMismatch() public {
        address[] memory pooled = new address[](1);
        pooled[0] = programCollateral;
        vm.expectRevert(RainProvider.LengthMismatch.selector);
        new RainProvider(address(rain.factory), new address[](0), new address[](0), pooled, new uint256[](0), true);
    }

    function _collaterals(uint256 n) private returns (address[] memory list, uint256[] memory indexes) {
        list = new address[](n);
        indexes = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            (list[i], indexes[i]) = _createCollateral(string.concat("c", vm.toString(i)), makeAddr("pooled.owner"));
        }
    }

    function _addresses(string memory prefix, uint256 n) private returns (address[] memory list) {
        list = new address[](n);
        for (uint256 i; i < n; ++i) {
            list[i] = makeAddr(string.concat(prefix, vm.toString(i)));
        }
    }

    // ------------------------------------------------------------------

    function _expectRefused(address payer, address destination, uint256 hint) private {
        CardSpend memory s = _stableSpend(destination, hint, 1e6, "refused");
        vm.prank(payer);
        usd.approve(address(program), 1e6);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(CardSpender.DestinationNotAuthorized.selector, destination));
        program.spend(s);
    }

    function _expectPrivateRefused(address destination, uint256 hint) private {
        CardSpend memory s = _stableSpend(destination, hint, 1e6, "private.refused");
        vm.prank(router);
        usd.transfer(address(program), 1e6);
        vm.prank(router);
        vm.expectRevert(abi.encodeWithSelector(CardSpender.DestinationNotAuthorized.selector, destination));
        program.spendFrom(address(usd), 1e6, abi.encode(s));
        // Not settled: take the input back for the next attempt.
        vm.prank(address(program));
        usd.transfer(router, 1e6);
    }
}
