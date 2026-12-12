// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { IZoneFactory, ZONE_MESSENGER_ADDRESS, ZONE_FACTORY_ADDRESS, ZoneInfo } from "tempo-zones/interfaces/IZone.sol";
import { ZoneMessenger } from "tempo-zones/tempo/ZoneMessenger.sol";

import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { IActionAdmission, IZoneAction } from "../../../../src/interfaces/zone/IZoneAction.sol";
import { BridgeAction } from "../../../../src/spend/providers/bridge/BridgeAction.sol";
import { IBridgeSpenderFactory } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EarnAction } from "../../../../src/zone/actions/EarnAction.sol";
import { ZoneAdmission } from "../../../../src/zone/actions/ZoneAdmission.sol";
import { TempoEnv } from "../harness/TempoEnv.sol";
import { ActionPortal } from "./ActionPortal.sol";

abstract contract ActionFixture is TempoEnv {
    uint128 internal constant FEE = 10_000;
    uint128 internal constant PAY = 10e6;
    uint128 internal constant AMOUNT = 12e6;
    bytes32 internal constant REF = keccak256("attempt");
    uint64 internal constant ORG = 5;

    ActionPortal internal portal;
    ZoneAdmission internal gate;
    EarnAction internal entry;
    EarnAction internal exit;
    BridgeAction internal stable;
    BridgeAction internal shares;
    ITIP20Token internal coin;
    bytes32 internal entryId;
    bytes32 internal stableId;
    bytes32 internal sharesId;

    function setUp() public virtual {
        _deployTempo();
        vm.etch(ZONE_FACTORY_ADDRESS, hex"00");
        vm.etch(ZONE_MESSENGER_ADDRESS, type(ZoneMessenger).runtimeCode);
        vm.mockCall(ZONE_FACTORY_ADDRESS, abi.encodeWithSelector(IZoneFactory.isZonePortal.selector), abi.encode(false));
        portal = _portal(1);
        coin = _createToken("Stable", "STB");
        coin.mint(address(portal), 1_000e6);
        _mintUsd(address(portal), 2_000e6);
        _depositEarn(address(portal), 1_000e6);

        gate = new ZoneAdmission(address(this));
        IEarnVault v = IEarnVault(address(earnVault));
        EarnAction.Route memory route = EarnAction.Route(v, address(usd), IPropAMMVenue(address(0)), 0);
        entry = new EarnAction(route, EarnAction.Direction.Deposit, address(v), gate);
        exit = new EarnAction(route, EarnAction.Direction.Redeem, address(venue), IActionAdmission(address(0)));
        BridgeAction.Program memory config =
            BridgeAction.Program(IBridgeSpenderFactory(address(bridgeFactory)), SPENDER_ID, settlement);
        stable = new BridgeAction(config, address(coin), IEarnVault(address(0)), gate);
        shares = new BridgeAction(config, address(earnShare), v, gate);
        entryId = gate.admit(address(entry), address(portal), ORG, "a");
        stableId = gate.admit(address(stable), address(portal), ORG, "b");
        sharesId = gate.admit(address(shares), address(portal), ORG, "c");
    }

    function _portal(uint32 id) internal returns (ActionPortal p) {
        p = new ActionPortal(id);
        ZoneInfo memory info;
        info.zoneId = id;
        info.portal = address(p);
        vm.mockCall(ZONE_FACTORY_ADDRESS, abi.encodeCall(IZoneFactory.zones, (id)), abi.encode(info));
        vm.mockCall(ZONE_FACTORY_ADDRESS, abi.encodeCall(IZoneFactory.isZonePortal, (address(p))), abi.encode(true));
    }

    function _data(bytes32 id, uint128 a, uint128 b) internal view returns (bytes memory) {
        return abi.encode(IZoneAction.Terms(id, uint64(block.timestamp + 60), FEE, REF), a, b);
    }

    function _pay() internal {
        portal.relay(address(stable), address(coin), AMOUNT, address(coin), ORG, _data(stableId, PAY, PAY));
    }
}
