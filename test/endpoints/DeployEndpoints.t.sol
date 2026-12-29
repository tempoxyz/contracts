// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ISpenderHandler, SpenderStatus } from "bridge-spender/src/ISpenderHandler.sol";
import { SpenderFactory } from "bridge-spender/src/SpenderFactory.sol";
import { IFactory } from "bridge-spender/src/lib/IFactory.sol";
import { SpenderFactoryErrorsAndEvents } from "bridge-spender/src/SpenderFactoryErrorsAndEvents.sol";
import { ITIP403Registry } from "tempo-std/interfaces/ITIP403Registry.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { Role } from "tempo-zones/interfaces/IZone.sol";

import { DeployEndpointsScript } from "../../script/endpoints/DeployEndpoints.s.sol";
import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { CardTerms, EarnTerms, IZoneEndpoint, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { BridgeCardEndpoint } from "../../src/endpoints/BridgeCardEndpoint.sol";
import { SpenderTempoSpend } from "../../src/spend/providers/bridge/SpenderTempoSpend.sol";
import { IBridgeSpenderFactory } from "../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EarnEndpoint } from "../../src/endpoints/EarnEndpoint.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";
import { ParityPool } from "./EndpointConversion.t.sol";
import { EndpointFixture } from "./EndpointFixture.sol";

uint256 constant DEPLOYER_PK = uint256(keccak256("tempo.endpoint.deployer"));

/// @dev Suites run in parallel and share the environment, so the key does not come from it.
contract KeyedDeployEndpoints is DeployEndpointsScript {
    function _deployerKey() internal pure override returns (uint256) {
        return DEPLOYER_PK;
    }
}

/// @dev Forge reports a script context only to a script run, so this one always writes its output.
contract BroadcastingDeployEndpoints is KeyedDeployEndpoints {
    function _broadcasting() internal pure override returns (bool) {
        return true;
    }
}

contract DeployEndpointsTest is EndpointFixture {
    address internal deployer = vm.addr(DEPLOYER_PK);
    address internal multisig = makeAddr("multisig");
    IPropAMMVenue internal pool;
    DeployEndpointsScript internal script;

    function _setUpScript() internal {
        pool = IPropAMMVenue(address(new ParityPool(address(usd), address(unit))));
        script = new KeyedDeployEndpoints();
    }

    function test_anotherOperatorGetsTheExactCallsAndNothingIsRegistered() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(multisig);
        (DeployEndpointsScript.Output memory out, DeployEndpointsScript.Registrations memory pending) =
            script.run(input);
        _assertOperator(out, multisig);

        assertEq(pending.earn.length, 3);
        assertEq(pending.cards.length, 3);
        for (uint256 n; n < 3; ++n) {
            assertEq(pending.earn[n], _earnCall(input.earn[n]));
            assertEq(pending.cards[n], _cardCall(input.cards[n]));
            assertEq(out.earn.route(out.earnRoutes[n]).portal, address(0));
            assertEq(out.cards.route(out.cardRoutes[n]).portal, address(0));
        }

        // The deployer never had the role.
        for (uint256 n; n < 3; ++n) {
            vm.startPrank(deployer);
            _expectUnauthorized(address(out.earn), pending.earn[n]);
            _expectUnauthorized(address(out.cards), pending.cards[n]);
            vm.stopPrank();
        }

        vm.expectRevert(
            abi.encodeWithSelector(DeployEndpointsScript.RouteMismatch.selector, address(out.earn), out.earnRoutes[0])
        );
        script.verify(input, out);

        _submit(address(out.earn), pending.earn, out.earnRoutes);
        _submit(address(out.cards), pending.cards, out.cardRoutes);
        script.verify(input, out);
        _assertRegistered(input, out);
    }

    function test_aDeployerThatIsTheOperatorRegistersEveryRoute() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(deployer);
        (DeployEndpointsScript.Output memory out, DeployEndpointsScript.Registrations memory pending) =
            script.run(input);
        _assertOperator(out, deployer);
        assertEq(pending.earn.length, 0);
        assertEq(pending.cards.length, 0);
        script.verify(input, out);
        _assertRegistered(input, out);
    }

    function test_writesCallsForAnotherOperator() public {
        _setUpScript();
        script = new BroadcastingDeployEndpoints();
        DeployEndpointsScript.Input memory input = _input(multisig);
        input.outputPath = _outputFile("operator");
        (DeployEndpointsScript.Output memory out, DeployEndpointsScript.Registrations memory pending) =
            script.run(input);
        string memory json = vm.readFile(input.outputPath);
        assertEq(vm.parseJsonKeys(json, ".latestOutputs").length, 6);
        _assertAddresses(json, out);
        _assertBytes(vm.parseJsonBytesArray(json, ".latestOutputs.zoneEarnEndpointRegistrations"), pending.earn);
        _assertBytes(vm.parseJsonBytesArray(json, ".latestOutputs.zoneCardEndpointRegistrations"), pending.cards);
        vm.removeFile(input.outputPath);
    }

    function test_writesNoCallsOnceTheRoutesAreRegistered() public {
        _setUpScript();
        script = new BroadcastingDeployEndpoints();
        DeployEndpointsScript.Input memory input = _input(deployer);
        input.outputPath = _outputFile("deployer");
        (DeployEndpointsScript.Output memory out,) = script.run(input);
        string memory json = vm.readFile(input.outputPath);
        assertEq(vm.parseJsonKeys(json, ".latestOutputs").length, 4);
        _assertAddresses(json, out);
        vm.removeFile(input.outputPath);
    }

    function test_earnOnlyWritesNoCardKeys() public {
        _setUpScript();
        script = new BroadcastingDeployEndpoints();
        DeployEndpointsScript.Input memory input = _input(multisig);
        input.spenderFactory = IBridgeSpenderFactory(address(0));
        input.cards = new DeployEndpointsScript.CardRoute[](0);
        input.outputPath = _outputFile("earn");
        (DeployEndpointsScript.Output memory out, DeployEndpointsScript.Registrations memory pending) =
            script.run(input);
        assertEq(address(out.cards), address(0));
        string memory json = vm.readFile(input.outputPath);
        assertEq(vm.parseJsonKeys(json, ".latestOutputs").length, 3);
        assertFalse(vm.keyExistsJson(json, ".latestOutputs.zoneCardEndpoint"));
        assertFalse(vm.keyExistsJson(json, ".latestOutputs.zoneCardEndpointRoutes"));
        _submit(address(out.earn), pending.earn, out.earnRoutes);
        script.verify(input, out);
        // The input names no card endpoint, so one in the output is a mismatch.
        out.cards = cards;
        vm.expectRevert(DeployEndpointsScript.BindingFailed.selector);
        script.verify(input, out);
        vm.removeFile(input.outputPath);
    }

    function test_aDryRunWritesNothing() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(multisig);
        input.outputPath = "reports/test-deploy-endpoints-dry-run.json";
        script.run(input);
        assertFalse(vm.exists(input.outputPath));
    }

    function test_verifyChecksTheOperator() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(deployer);
        (DeployEndpointsScript.Output memory out,) = script.run(input);
        vm.prank(deployer);
        out.cards.transferOperator(multisig);
        _expectOperatorMismatch(address(out.cards), deployer, multisig);
        script.verify(input, out);
        // A cancelled handover leaves nothing pending, so the endpoint verifies again.
        vm.prank(deployer);
        out.cards.transferOperator(deployer);
        script.verify(input, out);
        vm.prank(deployer);
        out.cards.transferOperator(multisig);
        vm.prank(multisig);
        out.cards.acceptOperator();
        _expectOperatorMismatch(address(out.cards), multisig, address(0));
        script.verify(input, out);
    }

    function test_verifyChecksEveryTermOfARoute() public {
        _setUpScript();
        (DeployEndpointsScript.Output memory out,) = script.run(_input(deployer));

        DeployEndpointsScript.Input memory input = _input(deployer);
        input.earn[0].route.recovery = stray;
        _expectMismatch(address(out.earn), out.earnRoutes[0]);
        script.verify(input, out);

        input = _input(deployer);
        input.earn[1].version = "next";
        _expectMismatch(address(out.earn), out.earnRoutes[1]);
        script.verify(input, out);

        input = _input(deployer);
        input.earn[2].pool = IPropAMMVenue(stray);
        _expectMismatch(address(out.earn), out.earnRoutes[2]);
        script.verify(input, out);

        input = _input(deployer);
        input.cards[0].destination = stray;
        _expectMismatch(address(out.cards), out.cardRoutes[0]);
        script.verify(input, out);

        input = _input(deployer);
        input.cards[1].vault = IEarnVault(address(0));
        _expectMismatch(address(out.cards), out.cardRoutes[1]);
        script.verify(input, out);

        // Without its pool the same card would settle in the vault's asset.
        input = _input(deployer);
        input.cards[2].pool = IPropAMMVenue(address(0));
        _expectMismatch(address(out.cards), out.cardRoutes[2]);
        script.verify(input, out);

        input = _input(deployer);
        (out.cardRoutes[0], out.cardRoutes[1]) = (out.cardRoutes[1], out.cardRoutes[0]);
        _expectMismatch(address(out.cards), out.cardRoutes[0]);
        script.verify(input, out);

        out.cardRoutes = new bytes32[](2);
        vm.expectRevert(DeployEndpointsScript.BindingFailed.selector);
        script.verify(input, out);
    }

    function test_verifyChecksLiveDependenciesAndRetirement() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(deployer);
        (DeployEndpointsScript.Output memory out,) = script.run(input);

        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.asset, ()), abi.encode(stray));
        _expectMismatch(address(out.earn), out.earnRoutes[0]);
        script.verify(input, out);
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.asset, ()), abi.encode(address(usd)));

        // The pool's other token is what a converted card settles in.
        vm.mockCall(address(pool), abi.encodeCall(pool.quoteToken, ()), abi.encode(stray));
        _expectMismatch(address(out.cards), out.cardRoutes[2]);
        script.verify(input, out);
        vm.mockCall(address(pool), abi.encodeCall(pool.quoteToken, ()), abi.encode(address(unit)));
        script.verify(input, out);

        vm.mockCall(address(out.cards), abi.encodeCall(out.cards.factory, ()), abi.encode(stray));
        vm.expectRevert(DeployEndpointsScript.BindingFailed.selector);
        script.verify(input, out);
        vm.mockCall(address(out.cards), abi.encodeCall(out.cards.factory, ()), abi.encode(address(bridgeFactory)));

        vm.prank(deployer);
        out.cards.disable(out.cardRoutes[1]);
        _expectMismatch(address(out.cards), out.cardRoutes[1]);
        script.verify(input, out);
    }

    /// @dev Their owners may replace these without a new route, so an approved input still verifies.
    function test_verifyAcceptsAReplacedEngineOracleHandlerAndImplementation() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(deployer);
        (DeployEndpointsScript.Output memory out,) = script.run(input);
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.engine, ()), abi.encode(stray));
        vm.mockCall(address(pool), abi.encodeCall(pool.oracle, ()), abi.encode(stray));
        ISpenderHandler handler = ISpenderHandler(address(new SpenderTempoSpend(IFactory(address(bridgeFactory)))));
        address implementation = address(new SpenderFactory());
        vm.startPrank(bridgeAdmin);
        bridgeFactory.setSpenderHandler(PREFIX_TEMPO_SPEND, handler);
        bridgeFactory.upgradeToAndCall(implementation, abi.encodeCall(SpenderFactory.initializeV2, ()));
        vm.stopPrank();
        script.verify(input, out);
    }

    /// @dev Every vault callback compares the vault's share with the route's, so verify does too.
    function test_verifyChecksTheVaultShare() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(deployer);
        (DeployEndpointsScript.Output memory out,) = script.run(input);
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.earnShare, ()), abi.encode(stray));
        // A deposit pins the share as its output.
        _expectMismatch(address(out.earn), out.earnRoutes[0]);
        script.verify(input, out);

        DeployEndpointsScript.Input memory only = _input(deployer);
        only.earn = new DeployEndpointsScript.EarnRoute[](1);
        only.earn[0] = input.earn[1];
        only.cards = new DeployEndpointsScript.CardRoute[](2);
        (only.cards[0], only.cards[1]) = (input.cards[0], input.cards[1]);
        (bytes32 redeem, bytes32 stable, bytes32 funded) = (out.earnRoutes[1], out.cardRoutes[0], out.cardRoutes[1]);
        out.earnRoutes = new bytes32[](1);
        out.earnRoutes[0] = redeem;
        out.cardRoutes = new bytes32[](2);
        (out.cardRoutes[0], out.cardRoutes[1]) = (stable, funded);
        // A redemption pins it as its input.
        _expectMismatch(address(out.earn), redeem);
        script.verify(only, out);

        // So does a share-funded card. A stablecoin card has no vault to compare.
        only.earn = new DeployEndpointsScript.EarnRoute[](0);
        out.earnRoutes = new bytes32[](0);
        _expectMismatch(address(out.cards), funded);
        script.verify(only, out);
    }

    function test_verifyChecksThatEachCardProgramSettles() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(deployer);
        (DeployEndpointsScript.Output memory out,) = script.run(input);

        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, false);
        _expectNotSettling(address(out.cards), out.cardRoutes[0]);
        script.verify(input, out);
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, settlement, true);

        // The stablecoin card settles without the vault, so the first share-funded card is the one refused.
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(0), address(earnVault)));
        _expectNotSettling(address(out.cards), out.cardRoutes[1]);
        script.verify(input, out);
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(1), address(earnVault)));
        script.verify(input, out);

        // The program ID must still name the clone the endpoint pays through.
        bytes memory named = abi.encodeCall(bridgeFactory.getSpenderAddress, (SPENDER_ID));
        vm.mockCall(address(bridgeFactory), named, abi.encode(stray));
        _expectNotSettling(address(out.cards), out.cardRoutes[0]);
        script.verify(input, out);
        vm.mockCall(address(bridgeFactory), named, abi.encode(spender));
        script.verify(input, out);

        uint256 state = vm.snapshotState();
        vm.prank(bridgePauser);
        bridgeFactory.pause();
        _expectNotSettling(address(out.cards), out.cardRoutes[0]);
        script.verify(input, out);
        require(vm.revertToStateAndDelete(state));

        // Bridge's own error: the factory names no handler while TS is off.
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderHandlerStatus("TS", SpenderStatus.Disabled);
        vm.expectRevert(SpenderFactoryErrorsAndEvents.SpenderHandlerDisabled.selector);
        script.verify(input, out);
    }

    function test_plansRoutesOnExistingEndpoints() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(multisig);
        (DeployEndpointsScript.Output memory live, DeployEndpointsScript.Registrations memory pending) =
            script.run(input);
        _submit(address(live.earn), pending.earn, live.earnRoutes);
        _submit(address(live.cards), pending.cards, live.cardRoutes);
        _admit(live);

        // Registered already.
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        script.plan(input, live.earn, live.cards);

        // The same terms under another version are other routes, beside the live ones.
        for (uint256 n; n < 3; ++n) {
            input.earn[n].version = input.cards[n].version = "v2";
        }
        DeployEndpointsScript.Output memory out;
        (out, pending) = script.plan(input, live.earn, live.cards);
        assertEq(address(out.earn), address(live.earn));
        assertEq(address(out.cards), address(live.cards));
        assertEq(pending.earn.length, 3);
        assertEq(pending.cards.length, 3);
        for (uint256 n; n < 3; ++n) {
            assertEq(pending.earn[n], _earnCall(input.earn[n]));
            assertEq(pending.cards[n], _cardCall(input.cards[n]));
            assertNotEq(out.earnRoutes[n], live.earnRoutes[n]);
            assertNotEq(out.cardRoutes[n], live.cardRoutes[n]);
            assertEq(out.earn.route(out.earnRoutes[n]).portal, address(0));
            assertEq(out.cards.route(out.cardRoutes[n]).portal, address(0));
        }

        _submit(address(out.earn), pending.earn, out.earnRoutes);
        _submit(address(out.cards), pending.cards, out.cardRoutes);
        script.verify(input, out);
    }

    /// @dev Each prerequisite that registration does not check, in the order `plan` reads them.
    function test_planChecksEachRoutesPrerequisites() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(multisig);
        (DeployEndpointsScript.Output memory live,) = script.run(input);
        (EarnEndpoint e, BridgeCardEndpoint c) = (live.earn, live.cards);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployEndpointsScript.NotReady.selector, address(e), live.earnRoutes[2], "pool admission", pool
            )
        );
        script.plan(input, e, c);
        _admit(live);
        (DeployEndpointsScript.Output memory out,) = script.plan(input, e, c);
        (bytes32 deposit, bytes32 converted, bytes32 funded) = (out.earnRoutes[0], out.earnRoutes[2], out.cardRoutes[1]);
        uint256 state = vm.snapshotState();

        first.setIdentity(false);
        _expectNotReady(e, deposit, "identity", address(first));
        script.plan(input, e, c);
        first.setIdentity(true);

        first.setTokenDisabled(address(unit), true);
        _expectNotReady(e, converted, "token", address(unit));
        script.plan(input, e, c);
        first.setTokenDisabled(address(unit), false);

        // A closed gateway admits only callback gateways.
        first.setAccess(false, false);
        _expectNotReady(e, deposit, "gateway role", address(e));
        script.plan(input, e, c);
        first.setRole(address(e), Role.CallbackGateway);
        first.setRole(address(c), Role.CallbackGateway);
        script.plan(input, e, c);

        // An open gateway under enforced access admits endpoints as accounts, and returns need the recovery one.
        first.setAccess(true, true);
        _expectNotReady(e, deposit, "account role", address(e));
        script.plan(input, e, c);
        first.setRole(address(e), Role.Account);
        first.setRole(address(c), Role.Account);
        _expectNotReady(e, deposit, "account role", recovery);
        script.plan(input, e, c);
        first.setRole(recovery, Role.Account);
        script.plan(input, e, c);
        require(vm.revertToState(state));

        ParityPool(address(pool)).admit(address(c), false);
        _expectNotReady(c, out.cardRoutes[2], "pool admission", address(pool));
        script.plan(input, e, c);
        require(vm.revertToState(state));

        uint64 policy = earnShare.transferPolicyId();
        _refuse(policy, address(earnVault));
        _expectNotReady(e, deposit, "share policy", address(earnVault));
        script.plan(input, e, c);
        _restore(policy, address(earnVault));

        // Only the card that hands its clone shares needs the clone admitted.
        address clone = c.cloneOf(SPENDER_ID);
        _refuse(policy, clone);
        _expectNotReady(c, funded, "share policy", clone);
        script.plan(input, e, c);
        _restore(policy, clone);

        // The Portal pays its admin the deposit fee in the output token.
        _refuse(policy, first.admin());
        _expectNotReady(e, deposit, "fee recipient", first.admin());
        script.plan(input, e, c);
        first.setFees(0, 500);
        script.plan(input, e, c);
        _restore(policy, first.admin());
        require(vm.revertToStateAndDelete(state));
    }

    function test_planRefusesAnotherOperatorOrFactory() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(multisig);
        (DeployEndpointsScript.Output memory out,) = script.run(input);

        input.operator = deployer;
        vm.expectRevert(ZoneEndpoint.Unauthorized.selector);
        script.plan(input, out.earn, out.cards);

        input = _input(multisig);
        vm.mockCall(address(out.cards), abi.encodeCall(out.cards.factory, ()), abi.encode(stray));
        vm.expectRevert(DeployEndpointsScript.BindingFailed.selector);
        script.plan(input, out.earn, out.cards);
    }

    function test_aRegistrationTheOperatorCouldNotSubmitFailsTheRun() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(multisig);
        input.cards[0].destination = stray;
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        script.run(input);
    }

    /// @dev A pool converts only a vault's asset.
    function test_aCardPoolWithoutAVaultFailsTheRun() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(multisig);
        input.cards[0].pool = pool;
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        script.run(input);
    }

    function test_refusesABadInput() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(multisig);
        input.spenderFactory = IBridgeSpenderFactory(address(0));
        vm.expectRevert(DeployEndpointsScript.BindingFailed.selector);
        script.run(input);

        input = _input(address(0));
        vm.expectRevert(DeployEndpointsScript.NoOperator.selector);
        script.run(input);

        input = _input(multisig);
        input.expectedChainId = block.chainid + 1;
        bytes memory wrongChain =
            abi.encodeWithSelector(DeployEndpointsScript.UnexpectedChain.selector, block.chainid, block.chainid + 1);
        vm.expectRevert(wrongChain);
        script.run(input);
        DeployEndpointsScript.Output memory out;
        vm.expectRevert(wrongChain);
        script.verify(input, out);
    }

    /// @dev What a Zone with both modes off and permissive token policies needs beyond registration.
    function _admit(DeployEndpointsScript.Output memory out) private {
        ParityPool(address(pool)).admit(address(out.earn), true);
        ParityPool(address(pool)).admit(address(out.cards), true);
    }

    function _assertOperator(DeployEndpointsScript.Output memory out, address operator) private view {
        assertEq(out.earn.operator(), operator);
        assertEq(out.earn.pendingOperator(), address(0));
        assertEq(out.cards.operator(), operator);
        assertEq(out.cards.pendingOperator(), address(0));
        assertEq(address(out.cards.factory()), address(bridgeFactory));
    }

    function _assertRegistered(DeployEndpointsScript.Input memory input, DeployEndpointsScript.Output memory out)
        private
        view
    {
        for (uint256 n; n < 3; ++n) {
            assertEq(abi.encode(out.earn.route(out.earnRoutes[n])), abi.encode(input.earn[n].route));
            assertEq(abi.encode(out.cards.route(out.cardRoutes[n])), abi.encode(input.cards[n].route));
        }
        EarnEndpoint.Position memory p = out.earn.position(out.earnRoutes[2]);
        assertTrue(p.deposit);
        assertEq(address(p.vault.target), address(earnVault));
        assertEq(address(p.pool), address(pool));
        assertFalse(out.earn.position(out.earnRoutes[1]).deposit);
        assertEq(address(out.earn.position(out.earnRoutes[1]).pool), address(0));

        assertEq(address(out.cards.program(out.cardRoutes[0]).vault.target), address(0));
        BridgeCardEndpoint.Program memory funded = out.cards.program(out.cardRoutes[1]);
        assertEq(address(funded.vault.target), address(earnVault));
        assertEq(address(funded.pool), address(0));
        assertEq(funded.token, address(usd));
        BridgeCardEndpoint.Program memory converted = out.cards.program(out.cardRoutes[2]);
        assertEq(address(converted.vault.target), address(earnVault));
        assertEq(address(converted.pool), address(pool));
        assertEq(converted.token, address(unit));
    }

    function _assertAddresses(string memory json, DeployEndpointsScript.Output memory out) private pure {
        assertEq(vm.parseJsonAddress(json, ".latestOutputs.zoneEarnEndpoint"), address(out.earn));
        assertEq(vm.parseJsonAddress(json, ".latestOutputs.zoneCardEndpoint"), address(out.cards));
        assertEq(vm.parseJsonBytes32Array(json, ".latestOutputs.zoneEarnEndpointRoutes"), out.earnRoutes);
        assertEq(vm.parseJsonBytes32Array(json, ".latestOutputs.zoneCardEndpointRoutes"), out.cardRoutes);
    }

    function _assertBytes(bytes[] memory actual, bytes[] memory expected) private pure {
        assertEq(abi.encode(actual), abi.encode(expected));
    }

    function _outputFile(string memory name) private returns (string memory path) {
        path = string.concat("reports/test-deploy-endpoints-", name, ".json");
        vm.createDir("reports", true);
        vm.writeFile(path, '{"latestOutputs":{}}');
    }

    function _expectUnauthorized(address endpoint, bytes memory data) private {
        (bool ok, bytes memory reason) = endpoint.call(data);
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSelector(ZoneEndpoint.Unauthorized.selector));
    }

    function _expectMismatch(address endpoint, bytes32 id) private {
        vm.expectRevert(abi.encodeWithSelector(DeployEndpointsScript.RouteMismatch.selector, endpoint, id));
    }

    function _expectNotSettling(address endpoint, bytes32 id) private {
        vm.expectRevert(abi.encodeWithSelector(DeployEndpointsScript.NotSettling.selector, endpoint, id));
    }

    function _expectNotReady(ZoneEndpoint endpoint, bytes32 id, string memory item, address subject) private {
        vm.expectRevert(
            abi.encodeWithSelector(DeployEndpointsScript.NotReady.selector, address(endpoint), id, item, subject)
        );
    }

    function _refuse(uint64 policy, address account) private {
        vm.mockCall(
            address(StdPrecompiles.TIP403_REGISTRY),
            abi.encodeCall(ITIP403Registry.isAuthorized, (policy, account)),
            abi.encode(false)
        );
    }

    /// @dev State snapshots keep mocks, and clearing them all would drop the fixture's.
    function _restore(uint64 policy, address account) private {
        bytes memory call = abi.encodeCall(ITIP403Registry.isAuthorized, (policy, account));
        vm.mockCall(address(StdPrecompiles.TIP403_REGISTRY), call, abi.encode(true));
    }

    function _expectOperatorMismatch(address endpoint, address operator, address pendingOperator) private {
        vm.expectRevert(
            abi.encodeWithSelector(DeployEndpointsScript.OperatorMismatch.selector, endpoint, operator, pendingOperator)
        );
    }

    function _submit(address endpoint, bytes[] memory calls, bytes32[] memory ids) private {
        for (uint256 n; n < calls.length; ++n) {
            vm.prank(multisig);
            (bool ok, bytes memory result) = endpoint.call(calls[n]);
            assertTrue(ok);
            assertEq(abi.decode(result, (bytes32)), ids[n]);
        }
    }

    function _earnCall(DeployEndpointsScript.EarnRoute memory e) private pure returns (bytes memory) {
        return abi.encodeCall(
            IZoneEndpoint.register, (e.route, abi.encode(EarnTerms(address(e.vault), address(e.pool))), e.version)
        );
    }

    function _cardCall(DeployEndpointsScript.CardRoute memory c) private pure returns (bytes memory) {
        bytes memory terms = abi.encode(CardTerms(c.programId, c.destination, address(c.vault), address(c.pool)));
        return abi.encodeCall(IZoneEndpoint.register, (c.route, terms, c.version));
    }

    /// @dev A direct deposit and redemption and a converted deposit; stablecoin, vault-funded and converted cards.
    function _input(address operator) private view returns (DeployEndpointsScript.Input memory input) {
        input.expectedChainId = block.chainid;
        input.operator = operator;
        input.spenderFactory = IBridgeSpenderFactory(address(bridgeFactory));
        input.outputPath = "reports/test-deploy-endpoints-unused.json";
        address cash = address(usd);
        address share = address(earnShare);
        input.earn = new DeployEndpointsScript.EarnRoute[](3);
        IPropAMMVenue none = IPropAMMVenue(address(0));
        input.earn[0] = _earnRoute(_route(first, cash, share), none);
        input.earn[1] = _earnRoute(_route(first, share, cash), none);
        input.earn[2] = _earnRoute(_route(first, address(unit), share), pool);
        input.cards = new DeployEndpointsScript.CardRoute[](3);
        input.cards[0] = _cardRoute(cash, address(0), none);
        input.cards[1] = _cardRoute(share, address(earnVault), none);
        input.cards[2] = _cardRoute(share, address(earnVault), pool);
    }

    function _earnRoute(Route memory r, IPropAMMVenue venue)
        private
        view
        returns (DeployEndpointsScript.EarnRoute memory)
    {
        return DeployEndpointsScript.EarnRoute(r, IEarnVault(address(earnVault)), venue, 0);
    }

    function _cardRoute(address input, address vault, IPropAMMVenue venue)
        private
        view
        returns (DeployEndpointsScript.CardRoute memory)
    {
        return DeployEndpointsScript.CardRoute(
            _route(first, input, input), SPENDER_ID, settlement, IEarnVault(vault), venue, 0
        );
    }
}
