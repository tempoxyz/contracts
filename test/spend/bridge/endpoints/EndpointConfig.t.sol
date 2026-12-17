// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { ZONE_MESSENGER_ADDRESS } from "../../../../src/interfaces/external/tempo/IZone.sol";
import { Route } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { BridgeCardEndpoint } from "../../../../src/spend/providers/bridge/BridgeCardEndpoint.sol";
import { IBridgeSpenderFactory } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { IExactInputMarket, TransportHarness } from "../../../zone/endpoints/TransportHarness.sol";
import { EndpointFixture } from "./EndpointFixture.sol";

contract EndpointConfigTest is EndpointFixture {
    function test_requiresAnOperator() public {
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        new TransportHarness(address(0));
    }

    function test_requiresAFactory() public {
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        new BridgeCardEndpoint(address(this), IBridgeSpenderFactory(checker));
    }

    function test_rejectUnregisteredPortalInvalidTokensAndEmptyBudget() public {
        Route memory r = _route(first, address(usd), address(unit));
        r.portal = checker;
        _invalidMarket(r, market);
        r.portal = address(first);
        r.input = checker;
        _invalidMarket(r, market);
        r.input = address(usd);
        r.output = checker;
        _invalidMarket(r, market);
        r.output = address(unit);
        r.maxInput = 0;
        _invalidMarket(r, market);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.disable("unknown");
        transport.disable(buy);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.disable(buy);
    }

    function test_recoveryMustBeAPublicRecipient() public {
        Route memory r = _route(first, address(usd), address(unit));
        address deposit = address(bytes20(hex"00000001fcfcfcfcfcfcfcfcfc00000000000001"));
        address[8] memory invalid = [
            address(0),
            address(transport),
            address(second),
            address(usd),
            ZONE_MESSENGER_ADDRESS,
            deposit,
            0x403c000000000000000000000000000000000000,
            0xCcCCCCcC00000000000000000000000000000001
        ];
        for (uint256 i; i < invalid.length; ++i) {
            r.recovery = invalid[i];
            _invalidMarket(r, market);
        }
    }

    function test_rejectEmptySelfPortalOrSameTokenMarket() public {
        Route memory r = _route(first, address(usd), address(unit));
        _invalidMarket(r, IExactInputMarket(checker));
        _invalidMarket(r, IExactInputMarket(address(transport)));
        _invalidMarket(r, IExactInputMarket(address(first)));
        r.output = r.input;
        _invalidMarket(r, market);
    }

    function _invalidMarket(Route memory r, IExactInputMarket m) private {
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        transport.registerMarket(r, m, "invalid");
    }

    function test_vaultShareAndAssetMustMatchTheDirection() public {
        IEarnVault v = IEarnVault(address(earnVault));
        Route memory r = _route(first, address(usd), address(unit));
        IPropAMMVenue none = IPropAMMVenue(address(0));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, v, none, 0, true, 0);
        r.output = address(earnShare);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, v, none, "unused pool id", true, "v2");
        r.input = address(unit);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, v, none, "missing pool", true, 0);
        r.input = r.output;
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, v, none, 0, false, 0);
        r.input = address(usd);
        vm.mockCall(address(v), abi.encodeCall(v.asset, ()), abi.encode(checker));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, v, none, 0, true, "invalid asset");
        vm.mockCall(address(v), abi.encodeCall(v.asset, ()), abi.encode(address(usd)));
        vm.mockCall(address(v), abi.encodeCall(v.engine, ()), abi.encode(checker));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        earn.registerVault(r, v, none, 0, true, "no engine");
    }

    function test_aVaultCannotBeItsOwnUnderlyingShare() public {
        address token = address(earnShare);
        Route memory r = _route(first, token, token);
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.asset, ()), abi.encode(token));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, SPENDER_ID, settlement, token, IEarnVault(address(earnVault)), "share as cash");
    }

    function test_programCurrencyCannotChangeOrImplicitlyConvert() public {
        Route memory r = _route(first, address(usd), address(usd));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, SPENDER_ID, settlement, address(unit), IEarnVault(address(0)), 0);
        // A card route returns change in its input token, even when the other token's path is checked.
        r.output = address(unit);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, SPENDER_ID, settlement, address(usd), IEarnVault(address(0)), "other change");
        r.input = r.output = address(earnShare);
        IEarnVault vault = IEarnVault(address(earnVault));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, SPENDER_ID, settlement, address(unit), vault, 0);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerConvertedProgram(
            r, SPENDER_ID, settlement, address(usd), vault, IPropAMMVenue(address(0)), 0, "v2"
        );
        // Even a correctly identified vault must have current program admission at installation.
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.registerProgram(r, SPENDER_ID, settlement, address(usd), vault, "v2");
    }

    function test_rejectInvalidDestinationsEvenWhenTheProgramWouldAcceptThem() public {
        Route memory r = _route(first, address(usd), address(usd));
        address[4] memory invalid = [address(0), address(cards), address(first), spender];
        for (uint256 i; i < invalid.length; ++i) {
            vm.mockCall(
                address(bridgeFactory),
                abi.encodeCall(bridgeFactory.isAuthorizedDestination, (SPENDER_ID, invalid[i])),
                abi.encode(true)
            );
            vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
            cards.registerProgram(r, SPENDER_ID, invalid[i], address(usd), IEarnVault(address(0)), "bad payee");
        }
    }

    function test_handlerAndDelegatorMustBeContracts() public {
        vm.mockCall(address(bridgeFactory), abi.encodeCall(bridgeFactory.implementation, ()), abi.encode(checker));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _program(first, false, "v2");
        vm.mockCall(
            address(bridgeFactory),
            abi.encodeCall(bridgeFactory.implementation, ()),
            abi.encode(cards.program(stable).delegator)
        );
        vm.mockCall(
            address(bridgeFactory),
            abi.encodeCall(bridgeFactory.getSpenderHandlerWithCheckedPermissions, ("TS", spender)),
            abi.encode(checker)
        );
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _program(first, false, "v2");
    }
}
