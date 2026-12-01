// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Test fixtures use bounded uint128 amounts.
// forge-lint: disable-start(unsafe-typecast)

import { ZoneRouter } from "../../src/zone/ZoneRouter.sol";
import { ZoneRouterFactory } from "../../src/zone/ZoneRouterFactory.sol";
import { ZONE_MESSENGER_ADDRESS } from "../../src/interfaces/external/tempo/IZone.sol";
import { SingleZoneEarnRouter } from "../../src/earn/router/SingleZoneEarnRouter.sol";
import { EarnRouterTestBase, IRouterPropAMMPool } from "../earn/helpers/EarnRouterTestBase.sol";
import { MemoMockToken } from "../earn/helpers/PropAMMEngineMocks.sol";

/// @dev Replacing a converting Earn router as deployment does (docs/deployment/deployment.md, "Replaced Zone
///      routers"): a later release's factory deploys the same mode at a new address, the pool owner admits it,
///      and, once nothing uses the old router, revokes the old router's taker and recipient roles. The old
///      router keeps its seed units, and nothing it approved can move them.
contract ZoneRouterReplacementTest is EarnRouterTestBase {
    IRouterPropAMMPool internal pool;

    /// @dev Earn owns the pinned DirectPropAMM fixture; this project reads it from there.
    function _propAMMArtifact() internal pure override returns (string memory) {
        return "test/earn/fixtures/propamm/DirectPropAMM.json";
    }

    function setUp() public override {
        super.setUp();
        pool = _routerPool(address(alternate), address(assetA));
    }

    function testReplacedZoneRouterKeepsNoPoolRightsOnceRetired() public {
        ZoneRouter.Mode memory mode = _earnMode();
        ZoneRouterFactory oldRelease = new ZoneRouterFactory();
        address old = oldRelease.deploy(mode);
        _activate(old);
        _roundTrip(old);

        ZoneRouterFactory newRelease = new ZoneRouterFactory();
        address replacement = newRelease.deploy(mode);
        assertTrue(replacement != old, "a new release is a new router");
        assertFalse(newRelease.isRouter(old));
        assertFalse(oldRelease.isRouter(replacement));
        _activate(replacement);
        _retireAndCheck(old, replacement);
    }

    /// @dev The same retirement for a SingleZoneEarnRouter replaced by a ZoneRouter in its Earn mode, which
    ///      accepts the old router's callback data unchanged.
    function testReplacedSingleZoneEarnRouterKeepsNoPoolRightsOnceRetired() public {
        address old = address(
            new SingleZoneEarnRouter(ZONE_A, address(earnVaultA), address(alternate), address(pool), CUSTOMER_ID)
        );
        _activate(old);
        _roundTrip(old);

        address replacement = new ZoneRouterFactory().deploy(_earnMode());
        _activate(replacement);
        _retireAndCheck(old, replacement);
    }

    /// @dev Admits `router_` to the pool and seeds one unit of each route token, as deployment's activation
    ///      and seed steps do for a vault that does not restart unbacked pools (no EarnShare seed).
    function _activate(address router_) internal {
        pool.setTakerAllowed(router_, true);
        pool.setRecipientAllowed(router_, true);
        alternate.mint(router_, 1);
        assetA.mint(router_, 1);
        (, bool admitted,,,) = SingleZoneEarnRouter(router_).liquidityStatus();
        assertTrue(admitted);
    }

    function _retireAndCheck(address old, address replacement) internal {
        // Admitting the replacement neither grants nor revokes anything for the old router.
        (, bool oldAdmitted,,,) = SingleZoneEarnRouter(old).liquidityStatus();
        assertTrue(oldAdmitted, "replacement alone does not retire the old router");

        pool.setTakerAllowed(old, false);
        pool.setRecipientAllowed(old, false);
        assertFalse(pool.takerAllowed(old));
        assertFalse(pool.recipientAllowed(old));
        (, oldAdmitted,,,) = SingleZoneEarnRouter(old).liquidityStatus();
        assertFalse(oldAdmitted);
        (, bool replacementAdmitted,,,) = SingleZoneEarnRouter(replacement).liquidityStatus();
        assertTrue(replacementAdmitted);

        // A callback still on its way to the old router cannot convert, and moves nothing.
        uint256 poolAlternate = alternate.balanceOf(address(pool));
        uint256 poolAsset = assetA.balanceOf(address(pool));
        uint256 supply = earnA.totalSupply();
        alternate.mint(old, ONE);
        router = SingleZoneEarnRouter(old);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(abi.encodeWithSignature("TakerNotAllowed(address)", old));
        router.onWithdrawalReceived(
            ZONE_A,
            address(portalA),
            bytes32(0),
            address(alternate),
            uint128(ONE),
            _callback(SingleZoneEarnRouter.Flow.Deposit, uint128(ONE), uint128(ONE), 0)
        );
        assertEq(alternate.balanceOf(address(pool)), poolAlternate);
        assertEq(assetA.balanceOf(address(pool)), poolAsset);
        assertEq(earnA.totalSupply(), supply);
        vm.prank(old);
        alternate.transfer(address(0xdead), ONE);

        // The replacement serves the Zone while the old router's seeds stay where they are: its standing
        // approvals let the pool and EarnVault pull only inside a call the old router makes.
        _roundTrip(replacement);
        _roundTrip(replacement);
        _assertSeedOnly(old);
        _assertSeedOnly(replacement);
        _assertStandingOrNone(old);
    }

    /// @dev Deposits `ONE` through `router_` and redeems the shares it returned.
    function _roundTrip(address router_) internal {
        router = SingleZoneEarnRouter(router_);
        uint256 deposits = portalA.depositCount();
        _deposit(ONE, ONE, ONE);
        uint256 shares = portalA.lastAmount();
        portalA.release(address(earnA), router_, shares);
        _redeem(shares, shares, shares);
        assertEq(portalA.depositCount(), deposits + 2);
        assertEq(portalA.lastToken(), address(alternate));
        _assertSeedOnly(router_);
    }

    function _assertSeedOnly(address router_) internal view {
        assertEq(alternate.balanceOf(router_), 1);
        assertEq(assetA.balanceOf(router_), 1);
        assertEq(earnA.balanceOf(router_), 0);
    }

    function _assertStandingOrNone(address router_) internal view {
        MemoMockToken[3] memory tokens = [alternate, assetA, earnA];
        address[2] memory spenders = [address(pool), address(earnVaultA)];
        for (uint256 i = 0; i < tokens.length; i++) {
            for (uint256 j = 0; j < spenders.length; j++) {
                uint256 allowance = tokens[i].allowance(router_, spenders[j]);
                assertTrue(allowance == 0 || allowance == type(uint256).max, "standing allowance");
            }
        }
    }

    function _earnMode() internal view returns (ZoneRouter.Mode memory mode) {
        mode.zoneId = ZONE_A;
        mode.enabledOps = uint8(3);
        mode.earnVault = address(earnVaultA);
        mode.privateAsset = address(alternate);
        mode.pool = address(pool);
        mode.customerId = CUSTOMER_ID;
    }
}
