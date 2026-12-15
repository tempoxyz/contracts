// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Order, Route } from "../../interfaces/zone/IZoneEndpoint.sol";
import { ZoneEndpoint } from "./ZoneEndpoint.sol";

/// @notice Pull exactly amount from the caller and deliver the output to the caller in this call.
/// @dev A pending fill, a receipt token or a payment to another address is not a fill.
interface IExactInputMarket {
    function exactInput(address input, address output, uint128 amount, uint128 minimum, bytes32 ref)
        external
        returns (uint128);
}

/// @notice One synchronous, exact-input venue interface. Buy and sell are separately enabled routes.
contract SwapEndpoint is ZoneEndpoint {
    mapping(bytes32 id => IExactInputMarket) public market;

    event Swapped(bytes32 indexed id, bytes32 indexed ref, uint128 amount, uint256 output, bytes32 zoneDepositHash);

    constructor(address operator_) ZoneEndpoint(operator_) { }

    function registerMarket(Route calldata r, IExactInputMarket venue, bytes32 version)
        external
        onlyOperator
        returns (bytes32 id)
    {
        if (
            r.input == r.output || address(venue).code.length == 0 || address(venue) == address(this)
                || FACTORY.isZonePortal(address(venue))
        ) revert InvalidRoute();
        id = _install(r, address(0), keccak256(abi.encode(venue)), version);
        market[id] = venue;
    }

    function _execute(Route memory r, uint128 amount, Order memory o) internal override returns (uint256 out) {
        if (o.quote != 0) revert InvalidOrder();
        IExactInputMarket venue = market[o.id];
        _approve(r.input, address(venue), amount);
        out = venue.exactInput(r.input, r.output, amount, o.minNet, o.ref);
        _spent(r.input, address(venue));
    }

    function _record(Route memory, uint128 amount, Order memory o, uint256 gross, bytes32 hash) internal override {
        emit Swapped(o.id, o.ref, amount, gross, hash);
    }
}
