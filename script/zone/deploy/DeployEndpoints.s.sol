// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Script, console2 } from "forge-std/Script.sol";

import { IEarnVault } from "../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { Route } from "../../../src/interfaces/zone/IZoneEndpoint.sol";
import { BridgeCardEndpoint } from "../../../src/spend/providers/bridge/BridgeCardEndpoint.sol";
import { IBridgeSpenderFactory } from "../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EarnEndpoint } from "../../../src/zone/endpoints/EarnEndpoint.sol";
import { ZoneEndpoint } from "../../../src/zone/endpoints/ZoneEndpoint.sol";

/// @notice Deploys the shared Earn endpoint and, with a Bridge spender factory, the card endpoint; registers
///         their first routes as the deployer; then nominates the operator, which accepts with acceptOperator.
///         docs/zone/endpoints.md#deployment is the runbook.
contract DeployEndpointsScript is Script {
    /// @notice EarnEndpoint.registerVault's arguments. A zero pool means no conversion.
    struct EarnRoute {
        Route route;
        IEarnVault vault;
        IPropAMMVenue pool;
        bytes32 customerId;
        bool deposit;
        bytes32 version;
    }

    /// @notice BridgeCardEndpoint.registerProgram's arguments, or registerConvertedProgram's with a pool.
    struct CardRoute {
        Route route;
        bytes32 programId;
        address destination;
        address token;
        IEarnVault vault;
        IPropAMMVenue pool;
        bytes32 customerId;
        bytes32 version;
    }

    struct Input {
        uint256 expectedChainId;
        /// @dev The multisig that takes over. It must call acceptOperator on each endpoint.
        address operator;
        /// @dev Zero deploys no card endpoint.
        IBridgeSpenderFactory spenderFactory;
        EarnRoute[] earn;
        CardRoute[] cards;
        string outputPath;
    }

    struct Output {
        EarnEndpoint earn;
        BridgeCardEndpoint cards;
        bytes32[] earnRoutes;
        bytes32[] cardRoutes;
    }

    error BindingFailed();
    error NoOperator();
    error UnexpectedChain(uint256 actual, uint256 expected);

    function run(Input calldata input) external returns (Output memory out) {
        if (block.chainid != input.expectedChainId) revert UnexpectedChain(block.chainid, input.expectedChainId);
        if (input.operator == address(0)) revert NoOperator();
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(key);
        bool cards = address(input.spenderFactory) != address(0);
        if (!cards && input.cards.length != 0) revert BindingFailed();

        vm.startBroadcast(key);
        out.earn = new EarnEndpoint(deployer);
        out.earnRoutes = new bytes32[](input.earn.length);
        for (uint256 n; n < input.earn.length; ++n) {
            EarnRoute calldata e = input.earn[n];
            out.earnRoutes[n] = out.earn.registerVault(e.route, e.vault, e.pool, e.customerId, e.deposit, e.version);
        }
        out.cardRoutes = new bytes32[](input.cards.length);
        if (cards) {
            out.cards = new BridgeCardEndpoint(deployer, input.spenderFactory);
            for (uint256 n; n < input.cards.length; ++n) {
                out.cardRoutes[n] = _registerCard(out.cards, input.cards[n]);
            }
        }
        if (input.operator != deployer) {
            out.earn.transferOperator(input.operator);
            if (cards) out.cards.transferOperator(input.operator);
        }
        vm.stopBroadcast();

        _check(out.earn, deployer, input.operator);
        for (uint256 n; n < input.earn.length; ++n) {
            _checkRoute(out.earn, out.earnRoutes[n], input.earn[n].route);
        }
        if (cards) {
            _check(out.cards, deployer, input.operator);
            if (out.cards.factory() != input.spenderFactory) revert BindingFailed();
            for (uint256 n; n < input.cards.length; ++n) {
                _checkRoute(out.cards, out.cardRoutes[n], input.cards[n].route);
            }
        }
        _write(out, input.outputPath);
    }

    function _registerCard(BridgeCardEndpoint endpoint, CardRoute calldata c) private returns (bytes32) {
        if (address(c.pool) == address(0)) {
            return endpoint.registerProgram(c.route, c.programId, c.destination, c.token, c.vault, c.version);
        }
        return endpoint.registerConvertedProgram(
            c.route, c.programId, c.destination, c.token, c.vault, c.pool, c.customerId, c.version
        );
    }

    function _check(ZoneEndpoint endpoint, address deployer, address operator) private view {
        address pending = operator == deployer ? address(0) : operator;
        if (endpoint.operator() != deployer || endpoint.pendingOperator() != pending) revert BindingFailed();
    }

    function _checkRoute(ZoneEndpoint endpoint, bytes32 id, Route calldata expected) private view {
        if (endpoint.disabled(id) || keccak256(abi.encode(endpoint.route(id))) != keccak256(abi.encode(expected))) {
            revert BindingFailed();
        }
    }

    function _write(Output memory out, string calldata path) private {
        vm.serializeBytes32("deployment", "zoneEarnEndpointRoutes", out.earnRoutes);
        vm.serializeBytes32("deployment", "zoneCardEndpointRoutes", out.cardRoutes);
        vm.serializeAddress("deployment", "zoneCardEndpoint", address(out.cards));
        vm.writeJson(vm.serializeAddress("deployment", "zoneEarnEndpoint", address(out.earn)), path, ".latestOutputs");
        console2.log("ZONE_EARN_ENDPOINT_ADDRESS", address(out.earn));
        console2.log("ZONE_CARD_ENDPOINT_ADDRESS", address(out.cards));
    }
}
