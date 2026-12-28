// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { DeployEndpointReleaseScript } from "../../../../script/zone/deploy/DeployEndpointRelease.s.sol";
import { DeployEndpointsScript } from "../../../../script/zone/deploy/DeployEndpoints.s.sol";
import { BridgeCardEndpoint } from "../../../../src/spend/providers/bridge/BridgeCardEndpoint.sol";
import { IBridgeSpenderFactory } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { EarnEndpoint } from "../../../../src/zone/endpoints/EarnEndpoint.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { EndpointFixture } from "./EndpointFixture.sol";

/// @dev Runs the endpoints' release entry points as `pnpm release` does, on the real TIP-403 registry.
contract DeployEndpointReleaseTest is EndpointFixture {
    bytes32 internal constant RELEASE_SALT = keccak256("tempoxyz/earn shared factory release");
    /// @dev Suites share the environment, so this is the key DeployBridgeCardsTest sets.
    uint256 internal constant DEPLOYER_PK = uint256(keccak256("tempo.deployer"));
    address internal multisig = makeAddr("multisig");
    IBridgeSpenderFactory internal spenderFactory;
    DeployEndpointReleaseScript internal script;

    function setUp() public override {
        super.setUp();
        vm.setEnv("FOUNDRY_PROFILE", "deploy");
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_PK));
        spenderFactory = IBridgeSpenderFactory(address(bridgeFactory));
        script = new DeployEndpointReleaseScript();
    }

    function test_earnEndpointIsDeterministicPerOperatorAndReused() public {
        EarnEndpoint released = script.zoneEarnEndpoint(block.chainid, multisig);
        assertEq(address(released), _predict(type(EarnEndpoint).creationCode, abi.encode(multisig)));
        _assertOperator(released);

        uint64 nonce = vm.getNonce(vm.addr(DEPLOYER_PK));
        assertEq(address(script.zoneEarnEndpoint(block.chainid, multisig)), address(released));
        assertEq(vm.getNonce(vm.addr(DEPLOYER_PK)), nonce, "no transaction");
        assertTrue(address(script.zoneEarnEndpoint(block.chainid, stray)) != address(released));
    }

    function test_cardEndpointIsDeterministicPerOperatorAndFactoryAndReused() public {
        BridgeCardEndpoint released = script.zoneCardEndpoint(block.chainid, multisig, spenderFactory);
        assertEq(
            address(released), _predict(type(BridgeCardEndpoint).creationCode, abi.encode(multisig, spenderFactory))
        );
        _assertOperator(released);
        assertEq(address(released.factory()), address(spenderFactory));

        uint64 nonce = vm.getNonce(vm.addr(DEPLOYER_PK));
        assertEq(address(script.zoneCardEndpoint(block.chainid, multisig, spenderFactory)), address(released));
        assertEq(vm.getNonce(vm.addr(DEPLOYER_PK)), nonce, "no transaction");
        assertTrue(address(script.zoneCardEndpoint(block.chainid, stray, spenderFactory)) != address(released));
    }

    /// @notice The hosted order: release, `plan`, the operator's calls, then `verify`.
    function test_plannedRoutesVerifyOnTheReleasedEndpoints() public {
        EarnEndpoint releasedEarn = script.zoneEarnEndpoint(block.chainid, multisig);
        BridgeCardEndpoint releasedCards = script.zoneCardEndpoint(block.chainid, multisig, spenderFactory);
        DeployEndpointsScript.Input memory input;
        input.expectedChainId = block.chainid;
        input.operator = multisig;
        input.spenderFactory = spenderFactory;
        input.earn = new DeployEndpointsScript.EarnRoute[](1);
        input.earn[0].route = _route(first, address(usd), address(earnShare));
        input.earn[0].vault = IEarnVault(address(earnVault));
        input.earn[0].deposit = true;
        input.cards = new DeployEndpointsScript.CardRoute[](1);
        input.cards[0].route = _route(first, address(usd), address(usd));
        input.cards[0].programId = SPENDER_ID;
        input.cards[0].destination = settlement;
        input.cards[0].token = address(usd);

        DeployEndpointsScript routes = new DeployEndpointsScript();
        (DeployEndpointsScript.Output memory out, DeployEndpointsScript.Registrations memory pending) =
            routes.plan(input, releasedEarn, releasedCards);
        assertEq(address(out.earn), address(releasedEarn));
        assertEq(address(out.cards), address(releasedCards));
        vm.startPrank(multisig);
        (bool earnRegistered,) = address(releasedEarn).call(pending.earn[0]);
        (bool cardRegistered,) = address(releasedCards).call(pending.cards[0]);
        vm.stopPrank();
        assertTrue(earnRegistered && cardRegistered);
        routes.verify(input, out);
    }

    /// @notice An endpoint whose role is moving, or has moved, is not the declared operator's.
    function test_refusesAnEndpointWithAnotherOrAPendingOperator() public {
        EarnEndpoint released = script.zoneEarnEndpoint(block.chainid, multisig);
        vm.prank(multisig);
        released.transferOperator(stray);
        _expectOperatorMismatch(released, multisig, stray);
        script.zoneEarnEndpoint(block.chainid, multisig);
        // A reverted entry point leaves its broadcast active.
        vm.stopBroadcast();
        vm.prank(stray);
        released.acceptOperator();
        _expectOperatorMismatch(released, stray, address(0));
        script.zoneEarnEndpoint(block.chainid, multisig);
        vm.stopBroadcast();

        BridgeCardEndpoint releasedCards = script.zoneCardEndpoint(block.chainid, multisig, spenderFactory);
        vm.prank(multisig);
        releasedCards.transferOperator(stray);
        _expectOperatorMismatch(releasedCards, multisig, stray);
        script.zoneCardEndpoint(block.chainid, multisig, spenderFactory);
    }

    function test_refusesACardEndpointThatNamesAnotherFactory() public {
        BridgeCardEndpoint released = script.zoneCardEndpoint(block.chainid, multisig, spenderFactory);
        vm.mockCall(address(released), abi.encodeWithSelector(released.factory.selector), abi.encode(stray));
        vm.expectRevert(DeployEndpointReleaseScript.BindingFailed.selector);
        script.zoneCardEndpoint(block.chainid, multisig, spenderFactory);
    }

    function test_refusesAMissingFactoryAndOperator() public {
        IBridgeSpenderFactory missing = IBridgeSpenderFactory(makeAddr("missing"));
        vm.expectRevert(abi.encodeWithSelector(DeployEndpointReleaseScript.NoSpenderFactory.selector, address(missing)));
        script.zoneCardEndpoint(block.chainid, multisig, missing);
        // A reverted entry point leaves its broadcast active.
        vm.stopBroadcast();
        // The constructor refuses it, and the CREATE2 deployer drops its revert data.
        vm.expectRevert(bytes(""));
        script.zoneEarnEndpoint(block.chainid, address(0));
    }

    /// @dev FOUNDRY_PROFILE is process-wide and tests run in parallel, so only the chain check is exercised.
    function test_refusesAnotherChain() public {
        bytes memory reason = abi.encodeWithSelector(
            DeployEndpointReleaseScript.UnexpectedChain.selector, block.chainid, block.chainid + 1
        );
        vm.expectRevert(reason);
        script.zoneEarnEndpoint(block.chainid + 1, multisig);
        vm.expectRevert(reason);
        script.zoneCardEndpoint(block.chainid + 1, multisig, spenderFactory);
    }

    function _assertOperator(ZoneEndpoint endpoint) private view {
        assertEq(endpoint.operator(), multisig);
        assertEq(endpoint.pendingOperator(), address(0));
    }

    function _expectOperatorMismatch(ZoneEndpoint endpoint, address operator, address pendingOperator) private {
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployEndpointReleaseScript.OperatorMismatch.selector, address(endpoint), operator, pendingOperator
            )
        );
    }

    function _predict(bytes memory creationCode, bytes memory arguments) private pure returns (address) {
        return
            vm.computeCreate2Address(
                RELEASE_SALT, keccak256(abi.encodePacked(creationCode, arguments)), CREATE2_FACTORY
            );
    }
}
