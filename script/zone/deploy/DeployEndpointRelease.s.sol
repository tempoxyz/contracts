// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { console2 } from "forge-std/Script.sol";

import { BridgeCardEndpoint } from "../../../src/spend/providers/bridge/BridgeCardEndpoint.sol";
import { IBridgeSpenderFactory } from "../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EarnEndpoint } from "../../../src/zone/endpoints/EarnEndpoint.sol";
import { ZoneEndpoint } from "../../../src/zone/endpoints/ZoneEndpoint.sol";
import { DeterministicRelease } from "../../DeterministicRelease.sol";

/// @notice Release entry points for the shared Zone endpoints, which `pnpm release` deploys with the other
///         shared contracts (docs/deployment/deployment.md#releases). `operator` operates an endpoint from
///         construction and is part of its address, so the deployer never holds a role and another operator
///         is another endpoint. Each entry point reuses an endpoint that already exists.
///         Neither registers a route: DeployEndpointsScript's `plan` returns the operator's calls.
contract DeployEndpointReleaseScript is DeterministicRelease {
    error BindingFailed();
    error DeploymentVerificationFailed();
    error NoSpenderFactory(IBridgeSpenderFactory spenderFactory);
    error OperatorMismatch(address endpoint, address operator, address pendingOperator);
    error UnexpectedFoundryProfile(string actual);
    error UnexpectedChain(uint256 actual, uint256 expected);

    modifier release(uint256 expectedChainId) {
        // Release runtimes are compiled under the `deploy` profile.
        string memory foundryProfile = vm.envString("FOUNDRY_PROFILE");
        if (keccak256(bytes(foundryProfile)) != keccak256("deploy")) {
            revert UnexpectedFoundryProfile(foundryProfile);
        }
        if (block.chainid != expectedChainId) revert UnexpectedChain(block.chainid, expectedChainId);
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        _;
        vm.stopBroadcast();
    }

    /// @notice The Earn endpoint operated by `operator`.
    function zoneEarnEndpoint(uint256 expectedChainId, address operator)
        external
        release(expectedChainId)
        returns (EarnEndpoint endpoint)
    {
        address predicted = _releaseAddress(abi.encodePacked(type(EarnEndpoint).creationCode, abi.encode(operator)));
        endpoint =
            predicted.code.length == 0 ? new EarnEndpoint{ salt: RELEASE_SALT }(operator) : EarnEndpoint(predicted);
        _check(endpoint, predicted, operator);
        console2.log("ZONE_EARN_ENDPOINT_ADDRESS", address(endpoint));
    }

    /// @notice The card endpoint operated by `operator` for the programs of Bridge's `spenderFactory`.
    function zoneCardEndpoint(uint256 expectedChainId, address operator, IBridgeSpenderFactory spenderFactory)
        external
        release(expectedChainId)
        returns (BridgeCardEndpoint endpoint)
    {
        // The constructor refuses it too, but the CREATE2 deployer drops the reason.
        if (address(spenderFactory).code.length == 0) revert NoSpenderFactory(spenderFactory);
        address predicted = _releaseAddress(
            abi.encodePacked(type(BridgeCardEndpoint).creationCode, abi.encode(operator, spenderFactory))
        );
        endpoint = predicted.code.length == 0
            ? new BridgeCardEndpoint{ salt: RELEASE_SALT }(operator, spenderFactory)
            : BridgeCardEndpoint(predicted);
        _check(endpoint, predicted, operator);
        if (endpoint.factory() != spenderFactory) revert BindingFailed();
        console2.log("ZONE_CARD_ENDPOINT_ADDRESS", address(endpoint));
    }

    function _check(ZoneEndpoint endpoint, address predicted, address expected) private view {
        if (address(endpoint) != predicted || predicted.code.length == 0) revert DeploymentVerificationFailed();
        address operator = endpoint.operator();
        address pending = endpoint.pendingOperator();
        if (operator != expected || pending != address(0)) {
            revert OperatorMismatch(address(endpoint), operator, pending);
        }
    }
}
