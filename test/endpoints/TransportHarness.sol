// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { Instruction, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";

/// @notice Fill the exact input just sent by the endpoint, returning output to that same endpoint.
/// @dev The venue must authenticate the caller. Never infer prepayment from a standing inventory balance.
interface IExactInputMarket {
    function exactInputPrepaid(address input, address output, uint128 amount, uint128 minimum, bytes32 ref)
        external
        returns (uint128);
}

/// @notice Test-only concrete endpoint for the shared ZoneEndpoint transport. Not a product.
/// @dev Fills from a prepaid test market so transport tests need no vault or card program.
contract TransportHarness is ZoneEndpoint {
    mapping(bytes32 id => IExactInputMarket) public market;

    event Swapped(bytes32 indexed id, bytes32 indexed ref, uint128 amount, uint256 output, bytes32 zoneDepositHash);

    constructor(address operator_) ZoneEndpoint(operator_) { }

    /// @param salt Test-only: part of this harness's terms, so one route can be registered beside another.
    function registerMarket(Route calldata r, IExactInputMarket venue, bytes32 salt)
        external
        onlyOperator
        returns (bytes32 id)
    {
        if (r.input == r.output || address(venue).code.length == 0 || !_literalRecipient(address(venue))) {
            revert InvalidRoute();
        }
        id = _install(r, keccak256(abi.encode(venue, salt)));
        market[id] = venue;
    }

    function terms(bytes32) external pure returns (bytes memory) { }

    function _configure(bytes32, Route calldata, bytes calldata) internal pure override {
        revert InvalidRoute();
    }

    function _clear(bytes32) internal override { }

    function _execute(Route memory r, uint128 amount, Instruction memory ins) internal override returns (uint256 out) {
        if (ins.payment != 0) revert InvalidInstruction();
        IExactInputMarket venue = market[ins.route];
        // Only the literal configured venue may receive the input, including on tokens with redirection.
        ITIP20 token = ITIP20(r.input);
        uint256 before = token.balanceOf(address(venue));
        if (!token.transfer(address(venue), amount) || token.balanceOf(address(venue)) != before + amount) {
            revert IncorrectAmount();
        }
        out = venue.exactInputPrepaid(r.input, r.output, amount, ins.minNet, ins.ref);
    }

    function _record(Route memory, uint128 amount, Instruction memory ins, uint256 gross, bytes32 hash)
        internal
        override
    {
        emit Swapped(ins.route, ins.ref, amount, gross, hash);
    }
}
