// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import {
    IWithdrawalReceiver,
    IZoneFactory,
    ZONE_FACTORY_ADDRESS
} from "../../../../src/interfaces/external/tempo/IZone.sol";
import { Order, Route } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { BridgeCardEndpoint } from "../../../../src/spend/providers/bridge/BridgeCardEndpoint.sol";
import { IOrgPortal, ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { ZoneRouter } from "../../../../src/zone/ZoneRouter.sol";

import { Decline, RailCaps } from "../harness/SpendRail.sol";
import { TempoPrivateRail } from "./TempoRails.sol";

/// @dev The vendored Portal predates disclosure: substitute just its two context reads here.
///      The local T15 suite exercises the org-revealing selector and the actual Portal instead.
abstract contract EndpointRail is TempoPrivateRail {
    bytes32 private _routeId;

    function _railName() internal pure override returns (string memory) {
        return "endpoint.ts-private";
    }

    function _railCaps() internal view override returns (RailCaps memory caps) {
        caps = super._railCaps();
        caps.idempotentActions = true;
    }

    function _deployGateway() internal override returns (address) {
        vm.mockCall(address(portal), abi.encodeCall(IOrgPortal.isIdentityEnforced, ()), abi.encode(true));
        vm.mockCall(address(portal), abi.encodeCall(IOrgPortal.callbackSenderOrg, ()), abi.encode(uint64(1)));
        vm.mockCall(ZONE_FACTORY_ADDRESS, abi.encodeWithSelector(IZoneFactory.isZonePortal.selector), abi.encode(false));
        address endpoint =
            deployCode("BridgeCardEndpoint.sol:BridgeCardEndpoint", abi.encode(address(this), address(bridgeFactory)));
        Route memory r = Route(
            address(portal), 1, _inputToken(), _inputToken(), programRefundRecipient, address(this), type(uint128).max
        );
        _routeId = BridgeCardEndpoint(endpoint)
            .registerProgram(r, SPENDER_ID, settlement, address(usd), IEarnVault(_vaultFor()), 0);
        return endpoint;
    }

    function _callback(address user, uint256 amount, bytes32 actionId, uint256)
        internal
        override
        returns (bytes memory)
    {
        ZoneRouter.SpendReturn memory back = _zoneReturnTo(user);
        uint256 change = _returnChange();
        uint128 fee = change == 0 ? 0 : back.maxDepositFee;
        return abi.encode(
            Order(
                _routeId,
                actionId,
                uint64(block.timestamp + 60),
                uint128(change - fee),
                fee,
                uint128(amount),
                back.keyIndex,
                back.encrypted
            )
        );
    }

    function _afterRequest(uint256 amount, bytes memory data) internal override {
        BridgeCardEndpoint endpoint = BridgeCardEndpoint(gateway);
        bytes memory callData = abi.encodeCall(
            IWithdrawalReceiver.onWithdrawalReceived,
            (ZONE_ID, address(portal), _lastRequestTag(), _inputToken(), uint128(amount), data)
        );
        endpoint.confirm(_routeId, endpoint.digestFor(keccak256(callData)));
    }

    function _railDeclineError(Decline reason) internal pure override returns (bytes4) {
        if (reason == Decline.Paused) return ZoneEndpoint.InvalidRoute.selector;
        if (reason == Decline.ShareCost) return ZoneEndpoint.IncorrectAmount.selector;
        return super._railDeclineError(reason);
    }
}
