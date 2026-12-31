// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { ZONE_MESSENGER_ADDRESS } from "../../src/interfaces/external/tempo/IZone.sol";
import { CardTerms, EarnTerms, IZoneEndpoint, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { BridgeCardEndpoint } from "../../src/endpoints/BridgeCardEndpoint.sol";
import { IBridgeSpenderFactory } from "../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EarnEndpoint } from "../../src/endpoints/EarnEndpoint.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";
import { InventoryMarket } from "./InventoryMarket.sol";
import { IExactInputMarket, TransportHarness } from "./TransportHarness.sol";
import { EndpointFixture } from "./EndpointFixture.sol";

contract EndpointConfigTest is EndpointFixture {
    /// @dev A TIP-1022 alias, a TIP-1094 deposit address and the Portal of a Zone that does not exist yet.
    address internal constant ALIAS = 0x12345678fDFDfDFdFDfdFdfdFDFd000000000001;
    address internal constant DEPOSIT = address(bytes20(hex"00000001fcfcfcfcfcfcfcfcfc00000000000001"));
    address internal constant FUTURE_PORTAL = address(bytes20(hex"5ad00000000000000000000000000000000003e8"));
    /// @dev A TIP-20 address nothing is deployed at. TIP-20 refuses transfers to it all the same.
    address internal constant FUTURE_TIP20 = address(bytes20(hex"20c0000000000000000000001234567890abcdef"));

    function test_requiresAnOperator() public {
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        new TransportHarness(address(0));
    }

    function test_constructionNamesTheOperator() public {
        vm.expectEmit();
        emit IZoneEndpoint.OperatorTransferred(address(0), stray);
        assertEq(new TransportHarness(stray).operator(), stray);
    }

    function test_routeIdCommitsToChainEndpointAndBinding() public {
        Route memory r = _route(first, address(usd), address(unit));
        InventoryMarket peer = new InventoryMarket(address(transport), address(usd), address(unit));
        bytes32 otherBinding = transport.registerMarket(r, peer, 0);
        bytes32 otherEndpoint = new TransportHarness(address(this)).registerMarket(r, market, 0);
        // The terms already registered here are new terms on another chain.
        vm.chainId(block.chainid + 1);
        bytes32 otherChain = transport.registerMarket(r, market, 0);
        bytes32[4] memory ids = [buy, otherBinding, otherEndpoint, otherChain];
        for (uint256 i; i < ids.length; ++i) {
            for (uint256 j; j < i; ++j) {
                assertNotEq(ids[i], ids[j]);
            }
        }
    }

    function test_productBindingIsPartOfTheRouteId() public {
        // Same shared terms: another literal destination of the same program is another route.
        Route memory r = _route(first, address(usd), address(usd));
        bytes32 id = cards.register(r, abi.encode(CardTerms(SPENDER_ID, programWallet, address(0), address(0))));
        assertNotEq(id, stable);
        assertEq(cards.program(id).destination, programWallet);
        // Direction is also bound, and another endpoint of the same kind has its own IDs.
        assertNotEq(entry, exit);
        EarnEndpoint other = new EarnEndpoint(address(this));
        bytes32 twin = other.register(
            _route(first, address(usd), address(earnShare)), abi.encode(EarnTerms(address(earnVault), address(0)))
        );
        assertNotEq(twin, entry);
        assertEq(abi.encode(other.position(twin)), abi.encode(earn.position(entry)));
    }

    /// @dev Both products register through IZoneEndpoint.register with their terms struct, and read it back.
    function test_registerTakesExactTermsAndTermsReadsThemBack() public {
        Route memory r = _route(first, address(usd), address(earnShare));
        bytes memory earnTerms = abi.encode(EarnTerms(address(earnVault), address(0)));
        assertEq(earn.terms(entry), earnTerms);
        assertEq(entry, keccak256(abi.encode(block.chainid, address(earn), r, keccak256(earnTerms))));
        bytes memory cardTerms = abi.encode(CardTerms(SPENDER_ID, settlement, address(earnVault), address(0)));
        assertEq(cards.terms(shares), cardTerms);
        assertEq(cards.terms(keccak256("unknown")), abi.encode(CardTerms(0, address(0), address(0), address(0))));

        // Only the exact encoding: no trailing bytes, no short terms, no other product's struct.
        IZoneEndpoint[2] memory endpoints = [IZoneEndpoint(address(earn)), IZoneEndpoint(address(cards))];
        bytes[2] memory valid = [earnTerms, cardTerms];
        Route memory card = _route(first, address(earnShare), address(earnShare));
        Route[2] memory routes = [r, card];
        for (uint256 n; n < 2; ++n) {
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            endpoints[n].register(routes[n], bytes.concat(valid[n], bytes32(0)));
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            endpoints[n].register(routes[n], valid[1 - n]);
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            endpoints[n].register(routes[n], "");
            vm.prank(stray);
            vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
            endpoints[n].register(routes[n], valid[n]);
        }

        // Unregistering deletes the terms; registering them again restores the same ID.
        vm.expectEmit(address(earn));
        emit IZoneEndpoint.Unregistered(entry);
        earn.unregister(entry);
        assertEq(earn.route(entry).portal, address(0));
        assertEq(earn.terms(entry), abi.encode(EarnTerms(address(0), address(0))));
        assertEq(earn.register(r, earnTerms), entry);
        assertEq(earn.terms(entry), earnTerms);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.register(r, earnTerms);
        cards.unregister(shares);
        assertEq(cards.program(shares).spenderId, bytes32(0));
        assertEq(cards.register(card, cardTerms), shares);
    }

    function test_requiresAFactory() public {
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        new BridgeCardEndpoint(address(this), IBridgeSpenderFactory(stray));
    }

    function test_rejectUnregisteredPortalInvalidTokensAndUnknownRoutes() public {
        Route memory r = _route(first, address(usd), address(unit));
        r.portal = stray;
        _invalidMarket(r, market);
        r.portal = address(first);
        r.input = stray;
        _invalidMarket(r, market);
        r.input = address(usd);
        r.output = stray;
        _invalidMarket(r, market);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.unregister("unknown");
        transport.unregister(buy);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.unregister(buy);
    }

    function test_recoveryMustBeAPublicRecipient() public {
        Route memory r = _route(first, address(usd), address(unit));
        assertFalse(tip20Factory.isTIP20(FUTURE_TIP20));
        vm.expectRevert(ITIP20.InvalidRecipient.selector);
        usd.transfer(FUTURE_TIP20, 0);
        address[15] memory invalid = [
            address(0),
            address(transport),
            address(second),
            address(usd),
            ZONE_MESSENGER_ADDRESS,
            DEPOSIT,
            ALIAS,
            FUTURE_PORTAL,
            FUTURE_TIP20,
            address(2),
            address(9),
            address(0x100),
            address(0xffff),
            0x403c000000000000000000000000000000000000,
            0xCcCCCCcC00000000000000000000000000000001
        ];
        for (uint256 i; i < invalid.length; ++i) {
            r.recovery = invalid[i];
            _invalidMarket(r, market);
        }
        r.recovery = address(0x10000);
        vm.expectEmit(false, true, true, true, address(transport));
        emit IZoneEndpoint.Configured(0, address(first), ORG);
        bytes32 id = transport.registerMarket(r, market, "lowest literal recipient");
        assertEq(transport.route(id).recovery, r.recovery);
    }

    function test_rejectEmptySelfPortalOrSameTokenMarket() public {
        Route memory r = _route(first, address(usd), address(unit));
        _invalidMarket(r, IExactInputMarket(stray));
        _invalidMarket(r, IExactInputMarket(address(transport)));
        _invalidMarket(r, IExactInputMarket(address(first)));
        r.output = r.input;
        _invalidMarket(r, market);
    }

    function _invalidMarket(Route memory r, IExactInputMarket m) private {
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.registerMarket(r, m, "invalid");
    }

    /// @dev The side that is the vault's share sets the direction, so a route with neither or both has none.
    function test_theVaultShareSetsTheDirection() public {
        assertTrue(earn.position(entry).deposit);
        assertFalse(earn.position(exit).deposit);
        IPropAMMVenue none = IPropAMMVenue(address(0));
        _invalidVault(_route(first, address(usd), address(unit)), none, "share on neither side");
        _invalidVault(_route(first, address(unit), address(usd)), none, "share on neither side");
        _invalidVault(_route(first, address(earnShare), address(earnShare)), none, "share on both sides");
    }

    function test_theCashSideMustBeTheVaultAssetWithoutAPool() public {
        IPropAMMVenue none = IPropAMMVenue(address(0));
        _invalidVault(_route(first, address(unit), address(earnShare)), none, "missing pool");
        _invalidVault(_route(first, address(earnShare), address(unit)), none, "missing pool");
        // Nor may a pool be named that the route would never use.
        IPropAMMVenue unused = IPropAMMVenue(address(market));
        _invalidVault(_route(first, address(usd), address(earnShare)), unused, "unused pool");
        _invalidVault(_route(first, address(earnShare), address(usd)), unused, "unused pool");
    }

    function test_vaultMustHaveATip20AssetAndAnEngine() public {
        IEarnVault v = IEarnVault(address(earnVault));
        // The fixture registered the unsalted route, which would be refused whatever the vault says.
        Route memory r = _salted(_route(first, address(usd), address(earnShare)), "v2");
        IPropAMMVenue none = IPropAMMVenue(address(0));
        vm.mockCall(address(v), abi.encodeCall(v.asset, ()), abi.encode(stray));
        _invalidVault(r, none, "invalid asset");
        vm.mockCall(address(v), abi.encodeCall(v.asset, ()), abi.encode(address(usd)));
        vm.mockCall(address(v), abi.encodeCall(v.engine, ()), abi.encode(stray));
        _invalidVault(r, none, "no engine");
    }

    function _invalidVault(Route memory r, IPropAMMVenue pool, bytes32) private {
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.register(r, abi.encode(EarnTerms(address(earnVault), address(pool))));
    }

    function test_aVaultCannotBeItsOwnUnderlyingShare() public {
        address token = address(earnShare);
        Route memory r = _route(first, token, token);
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.asset, ()), abi.encode(token));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(SPENDER_ID, settlement, address(earnVault), address(0))));
    }

    function test_cardFundingMustMatchTheInput() public {
        IEarnVault noVault = IEarnVault(address(0));
        IEarnVault vault = IEarnVault(address(earnVault));
        IPropAMMVenue none = IPropAMMVenue(address(0));
        // A card route returns change in its input token.
        _invalidProgram(_route(first, address(usd), address(unit)), noVault, none, "other change");
        // Only a vault's asset converts. A stablecoin never does.
        _invalidProgram(_route(first, address(usd), address(usd)), noVault, IPropAMMVenue(address(market)), "no vault");
        // A vault is funded in its own share.
        _invalidProgram(_route(first, address(usd), address(usd)), vault, none, "asset, not share");
        _invalidProgram(_route(first, address(unit), address(unit)), vault, none, "neither");
        // Even the right vault must have current program admission at installation.
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        // Salted, since the fixture registered the unsalted route. The same route registers once admitted.
        Route memory r = _salted(_route(first, address(earnShare), address(earnShare)), "admitted");
        _invalidProgram(r, vault, none, "not admitted");
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(1), address(earnVault)));
        assertNotEq(_program(first, true, "admitted"), 0);
    }

    function _invalidProgram(Route memory r, IEarnVault vault, IPropAMMVenue pool, bytes32) private {
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(SPENDER_ID, settlement, address(vault), address(pool))));
    }

    function test_rejectInvalidDestinationsEvenWhenTheProgramWouldAcceptThem() public {
        Route memory r = _route(first, address(usd), address(usd));
        address[9] memory invalid = [
            address(0), address(cards), address(first), spender, ALIAS, DEPOSIT, FUTURE_PORTAL, FUTURE_TIP20, address(9)
        ];
        for (uint256 i; i < invalid.length; ++i) {
            vm.mockCall(
                address(bridgeFactory),
                abi.encodeCall(bridgeFactory.isAuthorizedDestination, (SPENDER_ID, invalid[i])),
                abi.encode(true)
            );
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            cards.register(r, abi.encode(CardTerms(SPENDER_ID, invalid[i], address(0), address(0))));
        }
    }

    function test_handlerMustBeAContract() public {
        vm.mockCall(
            address(bridgeFactory),
            abi.encodeCall(bridgeFactory.getSpenderHandlerWithCheckedPermissions, ("TS", spender)),
            abi.encode(stray)
        );
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _program(first, false, "v2");
    }
}
